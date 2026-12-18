import Foundation
import Parser

/// Result of computing completions for a shell buffer state.
public struct CompletionResult: Sendable {
    public let parsed: ParsedCommand
    public let suggestions: [Suggestion]
    public let elapsedMs: Double

    public init(parsed: ParsedCommand, suggestions: [Suggestion], elapsedMs: Double) {
        self.parsed = parsed
        self.suggestions = suggestions
        self.elapsedMs = elapsedMs
    }
}

/// Formatted buffer patch ready to send back to the shell (text insertion only — never executes).
public struct InsertionPatch: Sendable, Equatable {
    public let replaceStart: Int
    public let replaceEnd: Int
    public let insertText: String
    public let newCursor: Int
    public let keepOpen: Bool

    public init(
        replaceStart: Int,
        replaceEnd: Int,
        insertText: String,
        newCursor: Int,
        keepOpen: Bool
    ) {
        self.replaceStart = replaceStart
        self.replaceEnd = replaceEnd
        self.insertText = insertText
        self.newCursor = newCursor
        self.keepOpen = keepOpen
    }
}

/// Top-level completion orchestrator combining CommandParser, JSSpecRuntime, FileSystemSuggester,
/// SuggestionRanker, and ZshEscaper.
public final class CompletionEngine: @unchecked Sendable {
    public let specRuntime: JSSpecRuntime
    public let generatorRunner: GeneratorRunner
    public let frecency: FrecencyStore

    private let commandCatalogLock = NSLock()
    private var cachedPathCommands: [Suggestion]?

    private static let featuredCommandDescriptions: [String: String] = [
        "cd": "Change the shell working directory",
        "ls": "List directory contents",
        "git": "Distributed version control system",
        "npm": "Node package manager",
    ]

    public init(
        generatorRunner: GeneratorRunner = GeneratorRunner(),
        specRuntime: JSSpecRuntime? = nil,
        frecency: FrecencyStore = FrecencyStore()
    ) {
        self.generatorRunner = generatorRunner
        self.specRuntime = specRuntime ?? JSSpecRuntime(generatorRunner: generatorRunner)
        self.frecency = frecency
    }

    /// Preloads Phase 1 specs in the background so the first keystroke is instantaneous.
    public func warmUp(specs: [String] = ["git", "npm", "cd", "ls"]) {
        for name in specs {
            specRuntime.preload(specName: name)
        }
    }

    /// Computes ranked completions for `(buffer, cursor, cwd)`.
    ///
    /// Guarantees:
    /// - Returns empty suggestions when the buffer is empty or whitespace-only.
    /// - Runs 100% locally without network calls.
    public func complete(buffer: String, cursor: Int, cwd: String) -> CompletionResult {
        let start = CFAbsoluteTimeGetCurrent()
        let parsed = CommandParser.parse(buffer: buffer, cursor: cursor)

        // Never open the popup on an empty/whitespace buffer (preserves shell history ↑/↓).
        if parsed.isBufferEmpty || parsed.isActiveSegmentEmpty {
            return CompletionResult(parsed: parsed, suggestions: [], elapsedMs: elapsed(since: start))
        }

        // Case 1: Completing the command name itself (e.g. `gi` -> `git`).
        if parsed.isCompletingCommandName {
            let word = parsed.currentWord
            guard !word.isEmpty else {
                return CompletionResult(parsed: parsed, suggestions: [], elapsedMs: elapsed(since: start))
            }

            if word.contains("/") || word.hasPrefix(".") || word.hasPrefix("~") {
                let fs = FileSystemSuggester.suggest(prefix: word, cwd: cwd, options: .filesAndFolders)
                let ranked = SuggestionRanker.rank(suggestions: fs, query: word, command: "__path__", frecency: frecency)
                return CompletionResult(parsed: parsed, suggestions: ranked, elapsedMs: elapsed(since: start))
            }

            // Command names match by prefix only: fuzzy matching here surfaced noise such as
            // `clean-diff` or `mount_cd9660` for `cd`.
            let lowerWord = word.lowercased()
            let candidates = loadCommandCatalog().filter { $0.displayName.lowercased().hasPrefix(lowerWord) }
            let ranked = SuggestionRanker.rank(
                suggestions: candidates,
                query: word,
                command: "__cmd__",
                frecency: frecency,
                limit: 30
            )
            return CompletionResult(parsed: parsed, suggestions: ranked, elapsedMs: elapsed(since: start))
        }

        // Case 2: Completing subcommands, flags, or arguments of a command.
        guard let command = parsed.command else {
            return CompletionResult(parsed: parsed, suggestions: [], elapsedMs: elapsed(since: start))
        }

        let eval = specRuntime.evaluate(parsed: parsed, cwd: cwd)
        var collected = eval.suggestions

        let queryTerm: String
        if let optVal = parsed.activeOptionValue {
            queryTerm = optVal.valuePrefix
        } else {
            queryTerm = parsed.currentWord
        }

        // Run filesystem queries requested by the spec (`template: filepaths/folders` or `filepaths()`).
        if !eval.fileSystemQueries.isEmpty {
            let merged = mergeFSQueries(eval.fileSystemQueries)
            let fsSuggestions = FileSystemSuggester.suggest(prefix: queryTerm, cwd: cwd, options: merged)
            collected.append(contentsOf: fsSuggestions)
        } else if eval.isCommandArg {
            // Specs like `xargs`, `watch`, `time` accept another command as an argument.
            let lowerQ = queryTerm.lowercased()
            let cmdCandidates = lowerQ.isEmpty
                ? loadCommandCatalog()
                : loadCommandCatalog().filter { $0.displayName.lowercased().hasPrefix(lowerQ) }
            collected.append(contentsOf: cmdCandidates)
        } else if !eval.specFound && (queryTerm.contains("/") || queryTerm.hasPrefix(".") || queryTerm.hasPrefix("~")) {
            // Helpful local path completion fallback when typing a path for a command without a spec yet.
            let fsSuggestions = FileSystemSuggester.suggest(prefix: queryTerm, cwd: cwd, options: .filesAndFolders)
            collected.append(contentsOf: fsSuggestions)
        }

        let ranked = SuggestionRanker.rank(
            suggestions: collected,
            query: queryTerm,
            command: command,
            frecency: frecency,
            limit: 60
        )

        return CompletionResult(parsed: parsed, suggestions: ranked, elapsedMs: elapsed(since: start))
    }

    /// Formats a safe, properly shell-escaped insertion patch for accepting `suggestion`.
    public func makeInsertionPatch(
        for suggestion: Suggestion,
        parsed: ParsedCommand,
        shell: ShellKind = .zsh
    ) -> InsertionPatch {
        let replaceStart: Int
        let replaceEnd: Int
        let quoteStyle: QuoteStyle

        if let optVal = parsed.activeOptionValue {
            replaceStart = optVal.valueStart
            replaceEnd = parsed.replacementRange.upperBound
            quoteStyle = .none
        } else {
            replaceStart = parsed.replacementRange.lowerBound
            replaceEnd = parsed.replacementRange.upperBound
            quoteStyle = parsed.currentQuoteStyle
        }

        let insertText: String
        if suggestion.isRawInsertValue {
            // Composite values like `--flag=` or `-- file.txt`: escape only the path/value portion if needed.
            if suggestion.insertValue.hasPrefix("-- ") {
                let rest = String(suggestion.insertValue.dropFirst(3))
                let escapedRest = ShellEscaper.escape(rest, shell: shell, quoteStyle: .none)
                insertText = "-- \(escapedRest)\(suggestion.appendSpace ? " " : "")"
            } else {
                insertText = suggestion.insertValue
            }
        } else {
            insertText = ShellEscaper.formatInsertion(
                value: suggestion.insertValue,
                shell: shell,
                quoteStyle: quoteStyle,
                appendSpace: suggestion.appendSpace,
                preserveLeadingTilde: suggestion.preserveLeadingTilde
            )
        }

        let newCursor = replaceStart + insertText.unicodeScalars.count
        return InsertionPatch(
            replaceStart: replaceStart,
            replaceEnd: replaceEnd,
            insertText: insertText,
            newCursor: newCursor,
            keepOpen: suggestion.keepMenuOpenAfterInsert
        )
    }

    /// Enter (without ↑/↓ navigation) completes only a partially typed word that the suggestion
    /// really extends (`doc` -> `Documents/`). An empty or already complete word means the line
    /// runs exactly as typed, so Enter never silently picks e.g. a branch for `git push origin `.
    public static func enterShouldComplete(word: String, with suggestion: Suggestion) -> Bool {
        let typed = word.lowercased()
        guard !typed.isEmpty else { return false }
        // `cd Documents/` + Enter means "go to Documents", never "pick the first folder inside it".
        guard !typed.hasSuffix("/") else { return false }
        let candidate = suggestion.insertValue.lowercased()
        guard candidate.hasPrefix(typed) else { return false }
        let edges = CharacterSet(charactersIn: "/ ")
        return candidate.trimmingCharacters(in: edges) != typed.trimmingCharacters(in: edges)
    }

    public func recordAcceptance(command: String?, suggestion: Suggestion) {
        guard let command, !command.isEmpty else { return }
        frecency.record(command: command, suggestion: suggestion)
    }

    // MARK: - Helpers

    private func mergeFSQueries(_ queries: [FileSystemQueryOptions]) -> FileSystemQueryOptions {
        var includeFiles = false
        var includeFolders = false
        var showHidden = false
        var mergedExts: Set<String>? = nil

        for q in queries {
            includeFiles = includeFiles || q.includeFiles
            includeFolders = includeFolders || q.includeFolders
            showHidden = showHidden || q.showHiddenByDefault
            if let exts = q.extensions {
                if mergedExts == nil {
                    mergedExts = exts
                } else {
                    mergedExts?.formUnion(exts)
                }
            }
        }
        return FileSystemQueryOptions(
            includeFiles: includeFiles,
            includeFolders: includeFolders,
            showHiddenByDefault: showHidden,
            extensions: mergedExts
        )
    }

    private func loadCommandCatalog() -> [Suggestion] {
        commandCatalogLock.lock()
        if let cached = cachedPathCommands {
            commandCatalogLock.unlock()
            return cached
        }
        commandCatalogLock.unlock()

        var byName: [String: Suggestion] = [:]

        // First register specs bundled with Caron with real descriptions from manifest.json.
        for entry in specRuntime.allCommandEntries() {
            let desc = entry.description.isEmpty
                ? (Self.featuredCommandDescriptions[entry.name] ?? "Shell command")
                : entry.description
            let isCore = Self.featuredCommandDescriptions[entry.name] != nil
            byName[entry.name] = Suggestion(
                displayName: entry.name,
                insertValue: entry.name,
                description: desc,
                kind: .command,
                basePriority: isCore ? 85 : 62,
                appendSpace: true
            )
            for alias in entry.aliases where byName[alias] == nil {
                byName[alias] = Suggestion(
                    displayName: alias,
                    insertValue: alias,
                    description: desc,
                    kind: .command,
                    basePriority: 60,
                    appendSpace: true
                )
            }
        }

        // Also index common executables on PATH so typing command prefixes feels cohesive.
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        let fm = FileManager.default
        for dir in pathEnv.split(separator: ":").map(String.init) {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in items where !name.hasPrefix(".") && byName[name] == nil {
                let full = (dir as NSString).appendingPathComponent(name)
                if fm.isExecutableFile(atPath: full) {
                    byName[name] = Suggestion(
                        displayName: name,
                        insertValue: name,
                        description: "Executable in \(dir)",
                        kind: .command,
                        basePriority: 45,
                        appendSpace: true
                    )
                }
            }
        }

        let catalog = Array(byName.values)
        commandCatalogLock.lock()
        cachedPathCommands = catalog
        commandCatalogLock.unlock()
        return catalog
    }

    private func elapsed(since start: CFAbsoluteTime) -> Double {
        (CFAbsoluteTimeGetCurrent() - start) * 1000.0
    }
}
