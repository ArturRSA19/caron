import Foundation
@preconcurrency import JavaScriptCore
import Parser

public struct SpecEvaluationOutput: Sendable {
    public let suggestions: [Suggestion]
    public let fileSystemQueries: [FileSystemQueryOptions]
    public let specFound: Bool

    public init(
        suggestions: [Suggestion],
        fileSystemQueries: [FileSystemQueryOptions],
        specFound: Bool
    ) {
        self.suggestions = suggestions
        self.fileSystemQueries = fileSystemQueries
        self.specFound = specFound
    }
}

/// Evaluates compiled `withfig/autocomplete` JavaScript specs inside Apple JavaScriptCore.
///
/// All JS execution is strictly local (no network access) and serialized on a dedicated queue
/// for Swift 6 thread safety.
public final class JSSpecRuntime: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.caron.specengine.jsc", qos: .userInteractive)
    private let generatorRunner: GeneratorRunner
    private let specsDirectoryURLs: [URL]

    // Accessed exclusively on `queue`.
    private var context: JSContext?
    private var loadedSpecs: [String: JSValue] = [:]
    private var availableSpecNamesCache: Set<String>?

    public init(
        generatorRunner: GeneratorRunner = GeneratorRunner(),
        extraSpecDirectories: [URL] = []
    ) {
        self.generatorRunner = generatorRunner
        var dirs = extraSpecDirectories
        if let bundleSpecs = Bundle.module.url(forResource: "Specs", withExtension: nil) {
            dirs.append(bundleSpecs)
        }
        self.specsDirectoryURLs = dirs
    }

    public func availableSpecNames() -> Set<String> {
        queue.sync {
            if let cached = availableSpecNamesCache {
                return cached
            }
            var names: Set<String> = []
            let fm = FileManager.default
            for dir in specsDirectoryURLs {
                if let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                    for url in entries where url.pathExtension == "js" {
                        names.insert(url.deletingPathExtension().lastPathComponent)
                    }
                }
            }
            availableSpecNamesCache = names
            return names
        }
    }

    /// Pre-warms a spec in the JSContext so subsequent interactive completions stay ultra-fast.
    public func preload(specName: String) {
        queue.sync {
            _ = loadSpec(named: specName)
        }
    }

    /// Evaluates the spec matching `parsed.command` in `cwd`.
    public func evaluate(parsed: ParsedCommand, cwd: String) -> SpecEvaluationOutput {
        guard let command = parsed.command, !command.isEmpty else {
            return SpecEvaluationOutput(suggestions: [], fileSystemQueries: [], specFound: false)
        }

        // Normalize command basename (e.g., `/usr/bin/git` -> `git`).
        let specName = URL(fileURLWithPath: command).lastPathComponent

        return queue.sync {
            guard let specValue = loadSpec(named: specName),
                  let ctx = ensureContext()
            else {
                return SpecEvaluationOutput(suggestions: [], fileSystemQueries: [], specFound: false)
            }

            // Bind current `cwd` for `__caronExecSync` callbacks during this evaluation.
            ctx.setObject(cwd, forKeyedSubscript: "__caronActiveCwd" as NSString)
            defer {
                ctx.setObject("", forKeyedSubscript: "__caronActiveCwd" as NSString)
            }

            guard let evalFn = ctx.objectForKeyedSubscript("__caronEvaluateSpec") else {
                return SpecEvaluationOutput(suggestions: [], fileSystemQueries: [], specFound: true)
            }

            var input: [String: Any] = [
                "tokensBeforeCursor": parsed.tokensBeforeCursor,
                "currentWord": parsed.currentWord,
                "hasDoubleDash": parsed.hasDoubleDashSeparator,
                "cwd": cwd,
            ]
            if let optVal = parsed.activeOptionValue {
                input["activeOptionName"] = optVal.option
                input["activeOptionValuePrefix"] = optVal.valuePrefix
            }

            guard let resultVal = evalFn.call(withArguments: [specValue, input]),
                  !resultVal.isUndefined,
                  !resultVal.isNull,
                  let dict = resultVal.toDictionary() as? [String: Any]
            else {
                return SpecEvaluationOutput(suggestions: [], fileSystemQueries: [], specFound: true)
            }

            var rawSuggestions = (dict["suggestions"] as? [[String: Any]]) ?? []
            let rawFS = (dict["fileSystemQueries"] as? [[String: Any]]) ?? []

            // JavaScriptCore drains Promise.resolve microtasks when returning to Swift;
            // collect any results produced by `async` custom generators.
            if (dict["hasPendingAsync"] as? Bool) == true,
               let drainFn = ctx.objectForKeyedSubscript("__caronDrainAsyncResults"),
               let asyncVal = drainFn.call(withArguments: []),
               let asyncItems = asyncVal.toArray() as? [[String: Any]]
            {
                rawSuggestions.append(contentsOf: asyncItems)
            }

            let suggestions = rawSuggestions.compactMap { Self.parseSuggestion($0, command: specName) }
            let fsQueries = rawFS.map { Self.parseFSQuery($0) }

            return SpecEvaluationOutput(
                suggestions: suggestions,
                fileSystemQueries: fsQueries,
                specFound: true
            )
        }
    }

    // MARK: - Private (runs on `queue`)

    private func ensureContext() -> JSContext? {
        if let existing = context {
            return existing
        }
        guard let ctx = JSContext() else { return nil }
        ctx.exceptionHandler = { _, _ in
            // Keep runtime resilient to individual spec exceptions without logging user buffers.
        }

        // Silent console shim inside JSC.
        let consoleShim = """
        var console = { log: function(){}, warn: function(){}, error: function(){}, info: function(){} };
        """
        ctx.evaluateScript(consoleShim)

        // Native synchronous bridge called by JS `executeShellCommand` and `script` generators.
        let runner = self.generatorRunner
        let execBlock: @convention(block) (JSValue) -> [String: Any] = { [weak ctx] requestVal in
            let cwd = ctx?.objectForKeyedSubscript("__caronActiveCwd")?.toString() ?? FileManager.default.currentDirectoryPath
            let command: String
            let args: [String]
            let timeoutMs: Double?

            if requestVal.isString, let rawCmd = requestVal.toString() {
                command = "/bin/bash"
                args = ["-c", rawCmd]
                timeoutMs = nil
            } else if requestVal.isArray, let arr = requestVal.toArray() as? [String], let first = arr.first {
                command = first
                args = Array(arr.dropFirst())
                timeoutMs = nil
            } else if let dict = requestVal.toDictionary() as? [String: Any] {
                if let cmdStr = dict["command"] as? String {
                    command = cmdStr
                    args = (dict["args"] as? [String]) ?? []
                } else {
                    return ["stdout": "", "stderr": "invalid command request", "status": 1]
                }
                timeoutMs = dict["timeout"] as? Double
            } else {
                return ["stdout": "", "stderr": "invalid command request", "status": 1]
            }

            let effectiveCwd = (requestVal.toDictionary()?["cwd"] as? String) ?? cwd
            let timeoutSec = timeoutMs.map { max(0.05, min($0 / 1000.0, 0.5)) }
            let result = runner.run(
                command: command,
                args: args,
                cwd: effectiveCwd,
                timeoutSeconds: timeoutSec
            )
            return [
                "stdout": result.stdout,
                "stderr": result.stderr,
                "status": Int(result.status),
            ]
        }

        ctx.setObject(execBlock, forKeyedSubscript: "__caronExecSync" as NSString)
        ctx.evaluateScript(Self.runtimeBootstrapJS)

        self.context = ctx
        return ctx
    }

    private func loadSpec(named specName: String) -> JSValue? {
        if let cached = loadedSpecs[specName] {
            return cached
        }
        guard let ctx = ensureContext() else { return nil }

        for dir in specsDirectoryURLs {
            let fileURL = dir.appendingPathComponent("\(specName).js")
            guard FileManager.default.fileExists(atPath: fileURL.path),
                  let source = try? String(contentsOf: fileURL, encoding: .utf8)
            else {
                continue
            }

            let evaluated = ctx.evaluateScript(source, withSourceURL: fileURL)
            guard let evaluated, !evaluated.isUndefined, !evaluated.isNull else {
                return nil
            }

            // Support both object specs and function specs `() => Spec`.
            let resolved: JSValue
            if evaluated.isObject && ctx.evaluateScript("(function(x){ return typeof x === 'function'; })")?
                .call(withArguments: [evaluated])?.toBool() == true
            {
                resolved = evaluated.call(withArguments: []) ?? evaluated
            } else {
                resolved = evaluated
            }

            loadedSpecs[specName] = resolved
            return resolved
        }

        return nil
    }

    private static func parseSuggestion(_ dict: [String: Any], command: String) -> Suggestion? {
        guard let name = dict["name"] as? String, !name.isEmpty else { return nil }

        let displayName = (dict["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name
        let rawInsert = dict["insertValue"] as? String
        let description = (dict["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedArgs = (dict["expectedArgs"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let priority = (dict["priority"] as? NSNumber)?.doubleValue ?? 50.0
        let isHidden = (dict["hidden"] as? Bool) ?? false
        let iconHint = (dict["icon"] as? String) ?? ""
        let rawKind = (dict["kind"] as? String) ?? "argument"

        let kind = classifyKind(
            rawKind: rawKind,
            iconHint: iconHint,
            description: description ?? "",
            name: name,
            command: command
        )

        let insertValue: String
        let isRawInsert: Bool
        let appendSpace: Bool
        let keepOpen: Bool

        if let rawInsert, !rawInsert.isEmpty {
            // Strip `{cursor}` placeholders used by some Fig specs cleanly.
            let cleaned = rawInsert.replacingOccurrences(of: "{cursor}", with: "")
            insertValue = cleaned
            isRawInsert = cleaned.hasSuffix("=") || cleaned.contains(" ")
            appendSpace = !cleaned.hasSuffix("=") && !cleaned.hasSuffix("/") && !cleaned.hasSuffix(" ")
            keepOpen = cleaned.hasSuffix("=") || cleaned.hasSuffix("/")
        } else {
            insertValue = name
            isRawInsert = false
            appendSpace = !name.hasSuffix("=") && !name.hasSuffix("/")
            keepOpen = name.hasSuffix("=") || name.hasSuffix("/")
        }

        return Suggestion(
            displayName: displayName,
            insertValue: insertValue,
            expectedArgs: expectedArgs,
            description: description?.isEmpty == true ? nil : description,
            kind: kind,
            fileURL: nil,
            finderTags: [],
            basePriority: priority,
            appendSpace: appendSpace,
            keepMenuOpenAfterInsert: keepOpen,
            isHidden: isHidden,
            preserveLeadingTilde: false,
            isRawInsertValue: isRawInsert
        )
    }

    private static func classifyKind(
        rawKind: String,
        iconHint: String,
        description: String,
        name: String,
        command: String
    ) -> SuggestionKind {
        switch rawKind {
        case "subcommand": return .subcommand
        case "option": return .option
        case "folder": return .folder
        case "file": return .file
        case "command": return .command
        default: break
        }

        let lowerIcon = iconHint.lowercased()
        let lowerDesc = description.lowercased()

        if lowerDesc.contains("branch") || lowerIcon.contains("type=git") || iconHint == "⭐️" {
            if lowerDesc.contains("commit") { return .commit }
            if lowerDesc.contains("tag") { return .tag }
            if lowerDesc.contains("remote") && !lowerDesc.contains("branch") { return .remote }
            return .branch
        }
        if lowerDesc.contains("remote") || lowerIcon.contains("github") || lowerIcon.contains("gitlab") || lowerIcon.contains("box") {
            return .remote
        }
        if lowerIcon.contains("type=npm") || lowerIcon.contains("type=yarn") || (command == "npm" && rawKind == "generator") {
            if iconHint == "📦" || lowerDesc.contains("dependency") {
                return .package
            }
            return .script
        }
        if lowerIcon.contains("type=folder") || name.hasSuffix("/") {
            return .folder
        }
        if lowerIcon.contains("type=file") || lowerDesc.contains("file") {
            return .file
        }
        if lowerIcon.contains("type=node") || lowerDesc.contains("commit") {
            return .commit
        }
        if iconHint == "📦" {
            return .package
        }
        return .argument
    }

    private static func parseFSQuery(_ dict: [String: Any]) -> FileSystemQueryOptions {
        let includeFiles = (dict["includeFiles"] as? Bool) ?? true
        let includeFolders = (dict["includeFolders"] as? Bool) ?? true
        let showHidden = (dict["showHidden"] as? Bool) ?? false
        let exts = (dict["extensions"] as? [String]).map { Set($0.map { $0.lowercased() }) }
        return FileSystemQueryOptions(
            includeFiles: includeFiles,
            includeFolders: includeFolders,
            showHiddenByDefault: showHidden,
            extensions: exts
        )
    }

    // MARK: - Embedded JavaScriptCore Runtime for withfig/autocomplete Specs

    private static let runtimeBootstrapJS = #"""
    (function () {
      "use strict";

      globalThis.__caronGenerators = {
        filepaths: function (options) {
          return { __caronBuiltin: "filepaths", options: options || {} };
        },
        ai: function () {
          return { __caronBuiltin: "disabled" };
        },
        keyValue: function () {
          return { __caronBuiltin: "disabled" };
        },
        keyValueList: function () {
          return { __caronBuiltin: "disabled" };
        },
        valueList: function () {
          return { __caronBuiltin: "disabled" };
        }
      };

      globalThis.__caronHelpers = {};

      function toArray(value) {
        if (value == null) return [];
        return Array.isArray(value) ? value : [value];
      }

      function normalizeNames(nameField) {
        if (typeof nameField === "string") return [nameField];
        if (Array.isArray(nameField)) return nameField.filter(function (x) { return typeof x === "string"; });
        return [];
      }

      function formatExpectedArgs(argsField) {
        var list = toArray(argsField);
        if (list.length === 0) return "";
        var parts = [];
        for (var i = 0; i < list.length; i++) {
          var a = list[i];
          if (!a || typeof a !== "object") continue;
          var label = a.name || (a.template ? (Array.isArray(a.template) ? a.template[0] : a.template) : "arg");
          if (label === "filepaths") label = "file";
          if (label === "folders") label = "folder";
          var suffix = a.isVariadic ? "..." : "";
          if (a.isOptional) {
            parts.push("[" + label + suffix + "]");
          } else {
            parts.push("<" + label + suffix + ">");
          }
        }
        return parts.join(" ");
      }

      function findSubcommand(node, token) {
        var subs = toArray(node && node.subcommands);
        for (var i = 0; i < subs.length; i++) {
          var sub = subs[i];
          if (!sub) continue;
          var names = normalizeNames(sub.name);
          for (var j = 0; j < names.length; j++) {
            if (names[j] === token) return sub;
          }
        }
        return null;
      }

      function collectOptions(nodeChain) {
        var all = [];
        for (var c = 0; c < nodeChain.length; c++) {
          var node = nodeChain[c];
          var opts = toArray(node && node.options);
          var isCurrent = (c === nodeChain.length - 1);
          for (var i = 0; i < opts.length; i++) {
            var opt = opts[i];
            if (!opt) continue;
            if (isCurrent || opt.isPersistent) {
              all.push(opt);
            }
          }
        }
        return all;
      }

      function findOption(options, token) {
        for (var i = 0; i < options.length; i++) {
          var opt = options[i];
          var names = normalizeNames(opt.name);
          for (var j = 0; j < names.length; j++) {
            if (names[j] === token) return opt;
          }
        }
        return null;
      }

      function pushSuggestionItem(out, raw, defaultKind, fallbackArgs) {
        if (raw == null) return;
        if (typeof raw === "string") {
          if (raw.length > 0) {
            out.push({
              name: raw,
              displayName: raw,
              kind: defaultKind,
              priority: 50
            });
          }
          return;
        }
        if (typeof raw !== "object") return;
        var names = normalizeNames(raw.name);
        for (var i = 0; i < names.length; i++) {
          var n = names[i];
          if (!n) continue;
          out.push({
            name: n,
            displayName: (typeof raw.displayName === "string" && raw.displayName.length > 0) ? raw.displayName : n,
            insertValue: typeof raw.insertValue === "string" ? raw.insertValue : undefined,
            description: typeof raw.description === "string" ? raw.description : undefined,
            expectedArgs: fallbackArgs || undefined,
            icon: typeof raw.icon === "string" ? raw.icon : undefined,
            priority: typeof raw.priority === "number" ? raw.priority : 50,
            hidden: Boolean(raw.hidden),
            kind: defaultKind
          });
        }
      }

      function applyTemplates(templateField, fsQueries) {
        var templates = toArray(templateField);
        if (templates.length === 0) return;
        var wantFiles = false;
        var wantFolders = false;
        for (var i = 0; i < templates.length; i++) {
          if (templates[i] === "filepaths") {
            wantFiles = true;
            wantFolders = true;
          } else if (templates[i] === "folders") {
            wantFolders = true;
          }
        }
        if (wantFiles || wantFolders) {
          fsQueries.push({
            includeFiles: wantFiles,
            includeFolders: wantFolders,
            showHidden: false
          });
        }
      }

      function runGenerator(gen, allTokens, cwd, outSuggestions, fsQueries) {
        if (!gen || typeof gen !== "object") return;

        if (gen.__caronBuiltin === "disabled") return;
        if (gen.__caronBuiltin === "filepaths") {
          var opts = gen.options || {};
          var foldersOnly = opts.showFolders === "only";
          var noFolders = opts.showFolders === "never";
          var exts = Array.isArray(opts.extensions) ? opts.extensions : undefined;
          fsQueries.push({
            includeFiles: !foldersOnly,
            includeFolders: !noFolders,
            showHidden: false,
            extensions: exts
          });
          return;
        }

        if (gen.template) {
          applyTemplates(gen.template, fsQueries);
        }

        if (typeof gen.custom === "function") {
          var executeShellCommand = function (req) {
            var res = __caronExecSync(req);
            return Promise.resolve(res);
          };
          var shellContext = {
            currentWorkingDirectory: cwd,
            currentProcess: "zsh",
            sshPrefix: "",
            environmentVariables: {}
          };

          var resolved = null;
          try {
            var maybePromise = gen.custom(allTokens, executeShellCommand, shellContext);
            if (maybePromise && typeof maybePromise.then === "function") {
              globalThis.__caronPendingPromises.push(maybePromise);
              maybePromise.then(
                function (items) {
                  if (Array.isArray(items)) {
                    for (var k = 0; k < items.length; k++) {
                      globalThis.__caronResolvedAsyncItems.push(items[k]);
                    }
                  }
                },
                function () {}
              );
            } else if (Array.isArray(maybePromise)) {
              resolved = maybePromise;
            }
          } catch (e) {
            resolved = [];
          }

          if (Array.isArray(resolved)) {
            for (var i = 0; i < resolved.length; i++) {
              pushSuggestionItem(outSuggestions, resolved[i], "generator", "");
            }
          }
          return;
        }

        if (gen.script != null) {
          var scriptInput = typeof gen.script === "function" ? gen.script(allTokens) : gen.script;
          if (!scriptInput) return;
          var execRes = __caronExecSync(scriptInput);
          var rawStdout = (execRes && typeof execRes.stdout === "string") ? execRes.stdout : "";
          // Fig's runtime trims trailing newlines before passing stdout to postProcess/splitOn.
          var stdout = rawStdout.replace(/\r?\n+$/, "");

          if (typeof gen.postProcess === "function") {
            try {
              var processed = gen.postProcess(stdout, allTokens);
              if (Array.isArray(processed)) {
                for (var p = 0; p < processed.length; p++) {
                  pushSuggestionItem(outSuggestions, processed[p], "generator", "");
                }
              }
            } catch (e) {}
          } else if (typeof gen.splitOn === "string") {
            var parts = stdout.split(gen.splitOn);
            for (var s = 0; s < parts.length; s++) {
              var trimmed = parts[s].trim();
              if (trimmed.length > 0) {
                pushSuggestionItem(outSuggestions, { name: trimmed }, "generator", "");
              }
            }
          }
        }
      }

      function evaluateArg(argSpec, allTokens, cwd, outSuggestions, fsQueries) {
        if (!argSpec || typeof argSpec !== "object") return;

        // Static suggestions on the arg
        var staticSugs = toArray(argSpec.suggestions);
        for (var i = 0; i < staticSugs.length; i++) {
          pushSuggestionItem(outSuggestions, staticSugs[i], "argument", "");
        }

        // Templates
        if (argSpec.template) {
          applyTemplates(argSpec.template, fsQueries);
        }

        // Generators
        var gens = toArray(argSpec.generators);
        for (var g = 0; g < gens.length; g++) {
          runGenerator(gens[g], allTokens, cwd, outSuggestions, fsQueries);
        }
      }

      globalThis.__caronPendingPromises = [];
      globalThis.__caronResolvedAsyncItems = [];

      globalThis.__caronEvaluateSpec = function (spec, input) {
        globalThis.__caronPendingPromises = [];
        globalThis.__caronResolvedAsyncItems = [];

        var tokensBefore = Array.isArray(input.tokensBeforeCursor) ? input.tokensBeforeCursor : [];
        var currentWord = typeof input.currentWord === "string" ? input.currentWord : "";
        var hasDoubleDash = Boolean(input.hasDoubleDash);
        var cwd = typeof input.cwd === "string" ? input.cwd : "/";
        var activeOptionName = input.activeOptionName || null;

        var allTokens = tokensBefore.concat([currentWord]);
        var nodeChain = [spec];
        var currentNode = spec;
        var usedOptions = Object.create(null);

        // Walk completed tokens after the root command (index 0 is command name).
        var positionalCount = 0;
        var pendingOptionArgs = [];
        var pendingOptionArgIndex = 0;
        var seenDoubleDash = false;

        for (var i = 1; i < tokensBefore.length; i++) {
          var tok = tokensBefore[i];

          if (!seenDoubleDash && tok === "--") {
            seenDoubleDash = true;
            pendingOptionArgs = [];
            pendingOptionArgIndex = 0;
            continue;
          }

          // If previous option requires an argument, consume it first.
          if (pendingOptionArgIndex < pendingOptionArgs.length) {
            var expectedOptArg = pendingOptionArgs[pendingOptionArgIndex];
            if (!expectedOptArg.isVariadic) {
              pendingOptionArgIndex++;
            } else if (!seenDoubleDash && tok.charAt(0) === "-") {
              pendingOptionArgs = [];
              pendingOptionArgIndex = 0;
              // Fall through to handle this flag token.
            } else {
              continue;
            }
            if (pendingOptionArgIndex <= pendingOptionArgs.length) {
              continue;
            }
          }

          // Handle flags/options before `--`.
          if (!seenDoubleDash && tok.charAt(0) === "-" && tok.length > 1) {
            var availableOpts = collectOptions(nodeChain);
            var eqIdx = tok.indexOf("=");
            var optKey = eqIdx !== -1 ? tok.slice(0, eqIdx) : tok;
            var matchedOpt = findOption(availableOpts, optKey);
            if (matchedOpt) {
              var optNames = normalizeNames(matchedOpt.name);
              for (var k = 0; k < optNames.length; k++) usedOptions[optNames[k]] = true;
              if (eqIdx === -1 && matchedOpt.args) {
                var optArgs = toArray(matchedOpt.args);
                // Only expect next token as option arg if first arg is not optional or doesn't require `=` separator.
                if (optArgs.length > 0 && !matchedOpt.requiresSeparator) {
                  pendingOptionArgs = optArgs;
                  pendingOptionArgIndex = 0;
                }
              }
            }
            continue;
          }

          // Match subcommand if no positional args have been consumed yet.
          if (positionalCount === 0) {
            var sub = findSubcommand(currentNode, tok);
            if (sub) {
              currentNode = sub;
              nodeChain.push(sub);
              positionalCount = 0;
              pendingOptionArgs = [];
              pendingOptionArgIndex = 0;
              continue;
            }
          }

          // Otherwise treat token as positional argument for `currentNode`.
          positionalCount++;
        }

        var suggestions = [];
        var fsQueries = [];
        var currentOptions = collectOptions(nodeChain);

        // Case A: User is completing `--option=value`.
        if (activeOptionName && !hasDoubleDash) {
          var inlineOpt = findOption(currentOptions, activeOptionName);
          if (inlineOpt && inlineOpt.args) {
            var inlineArgs = toArray(inlineOpt.args);
            if (inlineArgs.length > 0) {
              evaluateArg(inlineArgs[0], allTokens, cwd, suggestions, fsQueries);
            }
          }
          return finalizeResult(suggestions, fsQueries);
        }

        // Case B: User is typing a flag (`-` or `--...`) before `--`.
        var typingFlag = !hasDoubleDash && currentWord.charAt(0) === "-";

        // Case C: Pending argument of the immediately preceding option.
        if (!typingFlag && pendingOptionArgIndex < pendingOptionArgs.length) {
          var optArg = pendingOptionArgs[pendingOptionArgIndex];
          evaluateArg(optArg, allTokens, cwd, suggestions, fsQueries);
          if (!optArg.isOptional) {
            return finalizeResult(suggestions, fsQueries);
          }
        }

        // Subcommands (when no positional arg has been passed yet and not typing a flag).
        var subcommands = toArray(currentNode && currentNode.subcommands);
        if (!typingFlag && positionalCount === 0 && subcommands.length > 0) {
          for (var s = 0; s < subcommands.length; s++) {
            var sc = subcommands[s];
            if (!sc || sc.hidden) continue;
            var expArgs = formatExpectedArgs(sc.args);
            pushSuggestionItem(suggestions, sc, "subcommand", expArgs);
          }
        }

        // Options: prioritized when typing `-`, lower priority when positional args are available.
        var hasPositionalArgs = Boolean(currentNode && currentNode.args);
        var shouldIncludeOptions = typingFlag || (!hasDoubleDash && currentWord.length === 0 && positionalCount === 0 && subcommands.length === 0);
        if (shouldIncludeOptions && !hasDoubleDash) {
          for (var o = 0; o < currentOptions.length; o++) {
            var opt = currentOptions[o];
            if (!opt || opt.hidden) continue;
            var oNames = normalizeNames(opt.name);
            var alreadyUsed = false;
            if (!opt.isRepeatable) {
              for (var u = 0; u < oNames.length; u++) {
                if (usedOptions[oNames[u]]) { alreadyUsed = true; break; }
              }
            }
            if (alreadyUsed) continue;

            var optExpArgs = formatExpectedArgs(opt.args);
            for (var nIdx = 0; nIdx < oNames.length; nIdx++) {
              var optName = oNames[nIdx];
              var insertVal = (opt.requiresSeparator === true) ? (optName + "=") : optName;
              var defaultOptPriority = typingFlag
                ? (optName.indexOf("--") === 0 ? 52 : 48)
                : (hasPositionalArgs ? 30 : 45);
              suggestions.push({
                name: optName,
                displayName: optName,
                insertValue: insertVal,
                description: typeof opt.description === "string" ? opt.description : undefined,
                expectedArgs: optExpArgs || undefined,
                priority: typeof opt.priority === "number" ? opt.priority : defaultOptPriority,
                hidden: false,
                kind: "option"
              });
            }
          }
        }

        // Positional arguments for `currentNode`.
        if (!typingFlag && currentNode && currentNode.args) {
          var nodeArgs = toArray(currentNode.args);
          var activeArg = null;
          if (positionalCount < nodeArgs.length) {
            activeArg = nodeArgs[positionalCount];
          } else if (nodeArgs.length > 0 && nodeArgs[nodeArgs.length - 1] && nodeArgs[nodeArgs.length - 1].isVariadic) {
            activeArg = nodeArgs[nodeArgs.length - 1];
          }
          if (activeArg) {
            evaluateArg(activeArg, allTokens, cwd, suggestions, fsQueries);
          }
        }

        // Additional suggestions on the node itself (e.g. aliases generator in git).
        if (!typingFlag && positionalCount === 0 && currentNode && currentNode.additionalSuggestions) {
          var extras = toArray(currentNode.additionalSuggestions);
          for (var e = 0; e < extras.length; e++) {
            pushSuggestionItem(suggestions, extras[e], "subcommand", "");
          }
        }

        return finalizeResult(suggestions, fsQueries);
      };

      function finalizeResult(suggestions, fsQueries) {
        return {
          suggestions: suggestions,
          fileSystemQueries: fsQueries,
          hasPendingAsync: globalThis.__caronPendingPromises.length > 0
        };
      }

      globalThis.__caronDrainAsyncResults = function () {
        var out = [];
        var list = globalThis.__caronResolvedAsyncItems;
        for (var i = 0; i < list.length; i++) {
          pushSuggestionItem(out, list[i], "generator", "");
        }
        globalThis.__caronResolvedAsyncItems = [];
        return out;
      };
    })();
    """#
}
