import Foundation

/// Parses a Zsh command line buffer and cursor into a structured completion context.
public enum CommandParser {
    private static let commandWrappers: Set<String> = [
        "sudo", "env", "command", "noglob", "nocorrect", "exec", "time", "builtin"
    ]

    public static func parse(buffer: String, cursor: Int) -> ParsedCommand {
        let scalars = Array(buffer.unicodeScalars)
        let clampedCursor = max(0, min(cursor, scalars.count))
        let isBufferEmpty = scalars.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\n" }

        let segment = CommandLexer.lexActiveSegment(buffer: buffer, cursor: clampedCursor)
        let tokens = segment.tokens

        if tokens.isEmpty {
            return ParsedCommand(
                rawBuffer: buffer,
                cursor: clampedCursor,
                isBufferEmpty: isBufferEmpty,
                isActiveSegmentEmpty: true,
                command: nil,
                commandTokenIndex: nil,
                tokens: [],
                activeTokenIndex: 0,
                currentWord: "",
                currentRawPrefix: "",
                currentQuoteStyle: .none,
                isCurrentQuoteClosed: true,
                replacementRange: clampedCursor..<clampedCursor,
                isCompletingCommandName: true,
                hasDoubleDashSeparator: false,
                tokensBeforeCursor: [],
                activeOptionValue: nil
            )
        }

        // Determine which token the cursor is currently inside or adjacent to.
        var activeIndex = tokens.count
        for (idx, tok) in tokens.enumerated() {
            if clampedCursor >= tok.range.lowerBound && clampedCursor <= tok.range.upperBound {
                activeIndex = idx
                break
            }
            if clampedCursor < tok.range.lowerBound {
                activeIndex = idx
                break
            }
        }

        // Determine if the cursor is strictly inside/touching an existing token vs in whitespace.
        let activeToken: CommandToken?
        if activeIndex < tokens.count {
            let candidate = tokens[activeIndex]
            if clampedCursor >= candidate.range.lowerBound && clampedCursor <= candidate.range.upperBound {
                activeToken = candidate
            } else {
                activeToken = nil
            }
        } else {
            activeToken = nil
        }

        // Identify the primary command token (skip leading `KEY=VALUE` env assignments and wrappers).
        let commandTokenIndex = findCommandTokenIndex(tokens: tokens)
        let commandName = commandTokenIndex.map { tokens[$0].value }

        let isCompletingCommandName: Bool
        if let cmdIdx = commandTokenIndex {
            isCompletingCommandName = (activeToken != nil && activeIndex == cmdIdx)
        } else {
            isCompletingCommandName = true
        }

        // Compute current prefix up to the cursor and replacement range.
        let currentWord: String
        let currentRawPrefix: String
        let currentQuoteStyle: QuoteStyle
        let isCurrentQuoteClosed: Bool
        let replacementRange: Range<Int>

        if let tok = activeToken {
            let prefixLen = max(0, clampedCursor - tok.range.lowerBound)
            let rawPrefixScalars = Array(tok.raw.unicodeScalars.prefix(prefixLen))
            currentRawPrefix = String(String.UnicodeScalarView(rawPrefixScalars))
            let (unescapedPrefix, quoteAtCursor, closedAtCursor) = unquotePrefix(rawPrefixScalars)
            currentWord = unescapedPrefix
            currentQuoteStyle = quoteAtCursor != .none ? quoteAtCursor : tok.quoteStyle
            isCurrentQuoteClosed = closedAtCursor && tok.isClosed
            replacementRange = tok.range
        } else {
            currentWord = ""
            currentRawPrefix = ""
            currentQuoteStyle = .none
            isCurrentQuoteClosed = true
            replacementRange = clampedCursor..<clampedCursor
        }

        // Tokens starting from the command up to (excluding) the active token.
        let startIdx = commandTokenIndex ?? 0
        var beforeCursor: [String] = []
        var hasDoubleDash = false
        for idx in startIdx..<tokens.count {
            let tok = tokens[idx]
            if activeToken != nil && idx == activeIndex {
                break
            }
            if tok.range.lowerBound >= clampedCursor {
                break
            }
            if tok.value == "--" && tok.quoteStyle == .none {
                hasDoubleDash = true
            }
            beforeCursor.append(tok.value)
        }

        // Detect `--option=value` syntax when not past `--` and not completing the command name.
        var optionValueCtx: OptionValueContext? = nil
        if !isCompletingCommandName, !hasDoubleDash, let tok = activeToken {
            if currentWord.hasPrefix("-"), let eqIdx = currentWord.firstIndex(of: "=") {
                let optPart = String(currentWord[..<eqIdx])
                let valPart = String(currentWord[currentWord.index(after: eqIdx)...])
                if !optPart.isEmpty, let rawEqOffset = tok.raw.unicodeScalars.firstIndex(of: "=") {
                    let dist = tok.raw.unicodeScalars.distance(from: tok.raw.unicodeScalars.startIndex, to: rawEqOffset)
                    let valStart = tok.range.lowerBound + dist + 1
                    optionValueCtx = OptionValueContext(
                        option: optPart,
                        valuePrefix: valPart,
                        valueStart: valStart
                    )
                }
            }
        }

        return ParsedCommand(
            rawBuffer: buffer,
            cursor: clampedCursor,
            isBufferEmpty: isBufferEmpty,
            isActiveSegmentEmpty: false,
            command: commandName,
            commandTokenIndex: commandTokenIndex,
            tokens: tokens,
            activeTokenIndex: activeIndex,
            currentWord: currentWord,
            currentRawPrefix: currentRawPrefix,
            currentQuoteStyle: currentQuoteStyle,
            isCurrentQuoteClosed: isCurrentQuoteClosed,
            replacementRange: replacementRange,
            isCompletingCommandName: isCompletingCommandName,
            hasDoubleDashSeparator: hasDoubleDash,
            tokensBeforeCursor: beforeCursor,
            activeOptionValue: optionValueCtx
        )
    }

    private static func findCommandTokenIndex(tokens: [CommandToken]) -> Int? {
        var idx = 0
        while idx < tokens.count {
            let tok = tokens[idx]
            // Skip leading env assignments like `FOO=bar`
            if tok.quoteStyle == .none && isEnvAssignment(tok.value) {
                idx += 1
                continue
            }
            // Skip known wrappers if followed by another token (e.g., `sudo git ...`, `env -i git ...`)
            if tok.quoteStyle == .none && commandWrappers.contains(tok.value) && idx + 1 < tokens.count {
                idx += 1
                // Skip flags belonging to the wrapper (e.g., `sudo -u root git ...` or `env -i`)
                while idx < tokens.count && tokens[idx].value.hasPrefix("-") && idx + 1 < tokens.count {
                    idx += 1
                }
                continue
            }
            return idx
        }
        return nil
    }

    private static func isEnvAssignment(_ text: String) -> Bool {
        guard let eq = text.firstIndex(of: "="), eq != text.startIndex else { return false }
        let key = text[..<eq]
        guard let first = key.first, first.isLetter || first == "_" else { return false }
        return key.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func unquotePrefix(_ scalars: [UnicodeScalar]) -> (String, QuoteStyle, Bool) {
        var out: [UnicodeScalar] = []
        var i = 0
        var activeQuote: QuoteStyle = .none
        var sawQuote: QuoteStyle = .none

        while i < scalars.count {
            let ch = scalars[i]
            if activeQuote == .none {
                if ch == "\\" && i + 1 < scalars.count {
                    let next = scalars[i + 1]
                    if next != "\n" { out.append(next) }
                    i += 2
                    continue
                }
                if ch == "'" {
                    activeQuote = .single
                    if sawQuote == .none { sawQuote = .single }
                    i += 1
                    continue
                }
                if ch == "\"" {
                    activeQuote = .double
                    if sawQuote == .none { sawQuote = .double }
                    i += 1
                    continue
                }
                out.append(ch)
                i += 1
            } else if activeQuote == .single {
                if ch == "'" {
                    activeQuote = .none
                } else {
                    out.append(ch)
                }
                i += 1
            } else {
                if ch == "\\" && i + 1 < scalars.count {
                    let next = scalars[i + 1]
                    if next == "\"" || next == "\\" || next == "$" || next == "`" {
                        out.append(next)
                    } else if next != "\n" {
                        out.append(ch)
                        out.append(next)
                    }
                    i += 2
                    continue
                }
                if ch == "\"" {
                    activeQuote = .none
                } else {
                    out.append(ch)
                }
                i += 1
            }
        }

        return (String(String.UnicodeScalarView(out)), activeQuote != .none ? activeQuote : sawQuote, activeQuote == .none)
    }
}
