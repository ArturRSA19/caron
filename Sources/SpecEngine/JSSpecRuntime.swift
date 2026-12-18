import Foundation
@preconcurrency import JavaScriptCore
import Parser

public struct SpecEvaluationOutput: Sendable {
    public let suggestions: [Suggestion]
    public let fileSystemQueries: [FileSystemQueryOptions]
    public let specFound: Bool
    public let isCommandArg: Bool

    public init(
        suggestions: [Suggestion],
        fileSystemQueries: [FileSystemQueryOptions],
        specFound: Bool,
        isCommandArg: Bool = false
    ) {
        self.suggestions = suggestions
        self.fileSystemQueries = fileSystemQueries
        self.specFound = specFound
        self.isCommandArg = isCommandArg
    }
}

/// Evaluates compiled `withfig/autocomplete` JavaScript specs inside Apple JavaScriptCore.
///
/// Supports the full withfig spec pack (`caron-specs.pack` + loose overrides), dynamic `loadSpec`,
/// versioned specs (`createVersionedSpec`), `generateSpec`, `filepaths`/`keyValue`/`valueList`
/// generators, `script` + `postProcess`/`splitOn`, and `async custom` generators — 100% locally.
public final class JSSpecRuntime: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.caron.specengine.jsc", qos: .userInteractive)
    private let generatorRunner: GeneratorRunner
    public let packReader: SpecPackReader

    // Accessed exclusively on `queue`.
    private var context: JSContext?
    private var loadedSpecs: [String: JSValue] = [:]
    private var specLRUOrder: [String] = []
    private var evictionsSinceGC: Int = 0
    private var availableSpecNamesCache: Set<String>?
    private static let maxLoadedSpecs = 24
    private static let pinnedCoreSpecs: Set<String> = ["git", "npm", "cd", "ls"]

    public init(
        generatorRunner: GeneratorRunner = GeneratorRunner(),
        extraSpecDirectories: [URL] = [],
        packReader: SpecPackReader? = nil
    ) {
        self.generatorRunner = generatorRunner
        self.packReader = packReader ?? SpecPackReader(extraSpecDirectories: extraSpecDirectories)
    }

    public func availableSpecNames() -> Set<String> {
        queue.sync {
            if let cached = availableSpecNamesCache {
                return cached
            }
            let names = packReader.availableSpecNames()
            availableSpecNamesCache = names
            return names
        }
    }

    public func allCommandEntries() -> [SpecCommandEntry] {
        packReader.allCommandEntries()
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
            autoreleasepool {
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
                let isCommandArg = (dict["isCommandArg"] as? Bool) ?? false

                // JavaScriptCore drains Promise.resolve microtasks when returning to Swift;
                // collect any results produced by `async` custom generators or `generateSpec`.
                if (dict["hasPendingAsync"] as? Bool) == true,
                   let drainFn = ctx.objectForKeyedSubscript("__caronDrainAsyncResults"),
                   let asyncVal = drainFn.call(withArguments: []),
                   let asyncItems = asyncVal.toArray() as? [[String: Any]]
                {
                    rawSuggestions.append(contentsOf: asyncItems)
                }

                let suggestions = rawSuggestions.compactMap {
                    Self.parseSuggestion($0, command: specName, cwd: cwd)
                }
                let fsQueries = rawFS.map { Self.parseFSQuery($0) }

                return SpecEvaluationOutput(
                    suggestions: suggestions,
                    fileSystemQueries: fsQueries,
                    specFound: true,
                    isCommandArg: isCommandArg
                )
            }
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
            let ttlMs: Double?

            if requestVal.isString, let rawCmd = requestVal.toString() {
                command = "/bin/bash"
                args = ["-c", rawCmd]
                timeoutMs = nil
                ttlMs = nil
            } else if requestVal.isArray, let arr = requestVal.toArray() as? [String], let first = arr.first {
                command = first
                args = Array(arr.dropFirst())
                timeoutMs = nil
                ttlMs = nil
            } else if let dict = requestVal.toDictionary() as? [String: Any] {
                if let cmdStr = dict["command"] as? String {
                    command = cmdStr
                    args = (dict["args"] as? [String]) ?? []
                } else {
                    return ["stdout": "", "stderr": "invalid command request", "status": 1]
                }
                timeoutMs = dict["timeout"] as? Double
                ttlMs = dict["ttl"] as? Double
            } else {
                return ["stdout": "", "stderr": "invalid command request", "status": 1]
            }

            let effectiveCwd = (requestVal.toDictionary()?["cwd"] as? String) ?? cwd
            let timeoutSec = timeoutMs.map { max(0.05, min($0 / 1000.0, 0.5)) }
            let ttlSec = ttlMs.map { max(0.5, min($0 / 1000.0, 60.0)) }
            let result = runner.run(
                command: command,
                args: args,
                cwd: effectiveCwd,
                timeoutSeconds: timeoutSec,
                ttlSeconds: ttlSec
            )
            return [
                "stdout": result.stdout,
                "stderr": result.stderr,
                "status": Int(result.status),
            ]
        }

        // Dynamic `loadSpec` bridge: loads sub-specs (e.g. `aws/s3`, `dotnet/dotnet-new`, `docker`) on demand.
        let loadSpecBlock: @convention(block) (JSValue) -> JSValue = { [weak self, weak ctx] nameVal in
            guard let self, let ctx else {
                return JSValue(nullIn: JSContext.current())
            }
            guard nameVal.isString, let specID = nameVal.toString(), !specID.isEmpty else {
                return JSValue(nullIn: ctx)
            }
            return self.loadSpec(named: specID) ?? JSValue(nullIn: ctx)
        }

        ctx.setObject(execBlock, forKeyedSubscript: "__caronExecSync" as NSString)
        ctx.setObject(loadSpecBlock, forKeyedSubscript: "__caronLoadSpec" as NSString)
        ctx.evaluateScript(Self.runtimeBootstrapJS)

        self.context = ctx
        return ctx
    }

    private func loadSpec(named specName: String) -> JSValue? {
        if let cached = loadedSpecs[specName] {
            touchLRU(specName)
            return cached
        }
        guard let ctx = ensureContext(),
              let loaded = packReader.loadSource(for: specName)
        else {
            return nil
        }

        let sourceURL = URL(fileURLWithPath: "/caron-specs/\(loaded.filename)")
        let evaluated = ctx.evaluateScript(loaded.source, withSourceURL: sourceURL)
        guard let evaluated, !evaluated.isUndefined, !evaluated.isNull else {
            return nil
        }

        // Resolve function specs `() => Spec` and versioned specs created via `createVersionedSpec`.
        var resolved: JSValue = evaluated
        if let resolver = ctx.objectForKeyedSubscript("__caronResolveLoadedSpec"),
           let unwrapped = resolver.call(withArguments: [evaluated]),
           !unwrapped.isUndefined,
           !unwrapped.isNull
        {
            resolved = unwrapped
        }

        // Bounded LRU cache keeps JSC heap & RSS bounded across long multi-tool sessions.
        loadedSpecs[specName] = resolved
        touchLRU(specName)
        evictIfNeeded(in: ctx)
        return resolved
    }

    private func touchLRU(_ specName: String) {
        if let idx = specLRUOrder.firstIndex(of: specName) {
            specLRUOrder.remove(at: idx)
        }
        specLRUOrder.append(specName)
    }

    private func evictIfNeeded(in ctx: JSContext) {
        while loadedSpecs.count > Self.maxLoadedSpecs {
            guard let victimIdx = specLRUOrder.firstIndex(where: { !Self.pinnedCoreSpecs.contains($0) }) else {
                break
            }
            let victim = specLRUOrder.remove(at: victimIdx)
            loadedSpecs.removeValue(forKey: victim)
            evictionsSinceGC += 1
        }
        if evictionsSinceGC >= 6 {
            evictionsSinceGC = 0
            JSGarbageCollect(ctx.jsGlobalContextRef)
        }
    }

    private static func parseSuggestion(_ dict: [String: Any], command: String, cwd: String) -> Suggestion? {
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

        // When a spec generator emits a local file/folder path (e.g., `git add`, `git diff`),
        // resolve its URL & Finder tags if it exists in `cwd` so Finder icons and folder colors show up.
        var fileURL: URL? = nil
        var finderTags: [FinderTag] = []
        if (kind == .file || kind == .folder), !cwd.isEmpty {
            let trimmedPath = name.hasSuffix("/") ? String(name.dropLast()) : name
            if !trimmedPath.isEmpty {
                let candidateURL = trimmedPath.hasPrefix("/")
                    ? URL(fileURLWithPath: trimmedPath)
                    : URL(fileURLWithPath: cwd).appendingPathComponent(trimmedPath)
                if FileManager.default.fileExists(atPath: candidateURL.path) {
                    fileURL = candidateURL
                    finderTags = FileSystemSuggester.readFinderTags(at: candidateURL)
                }
            }
        }

        let insertValue: String
        let isRawInsert: Bool
        let appendSpace: Bool
        let keepOpen: Bool

        if let rawInsert, !rawInsert.isEmpty {
            let cleaned = rawInsert.replacingOccurrences(of: "{cursor}", with: "")
            insertValue = cleaned
            isRawInsert = cleaned.hasSuffix("=") || cleaned.contains(" ") || cleaned.hasSuffix(",")
            appendSpace = !cleaned.hasSuffix("=") && !cleaned.hasSuffix("/") && !cleaned.hasSuffix(" ") && !cleaned.hasSuffix(",")
            keepOpen = cleaned.hasSuffix("=") || cleaned.hasSuffix("/") || cleaned.hasSuffix(",")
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
            fileURL: fileURL,
            finderTags: finderTags,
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
        if lowerIcon.contains("type=npm") || lowerIcon.contains("type=yarn") || lowerIcon.contains("type=pnpm")
            || ((command == "npm" || command == "yarn" || command == "pnpm" || command == "bun") && rawKind == "generator")
        {
            if iconHint == "📦" || lowerDesc.contains("dependency") || lowerDesc.contains("package") {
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
        if iconHint == "📦" || lowerIcon.contains("type=package") {
            return .package
        }
        if lowerDesc.contains("script") || lowerDesc.contains("target") || lowerDesc.contains("task") {
            return .script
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

      function normalizeStringList(items) {
        if (!Array.isArray(items)) return [];
        return items.map(function (item) {
          if (typeof item === "string") return { name: item };
          return item;
        }).filter(function (x) { return x && x.name; });
      }

      globalThis.__caronGenerators = {
        filepaths: function (options) {
          return { __caronBuiltin: "filepaths", options: options || {} };
        },
        keyValue: function (options) {
          var opts = options || {};
          var sep = typeof opts.separator === "string" ? opts.separator : "=";
          return {
            custom: function (tokens) {
              var cur = tokens.length > 0 ? tokens[tokens.length - 1] : "";
              var idx = cur.indexOf(sep);
              if (idx === -1) {
                var keys = normalizeStringList(typeof opts.keys === "function" ? [] : opts.keys);
                return keys.map(function (k) {
                  return {
                    name: k.name,
                    displayName: k.displayName || k.name,
                    insertValue: k.insertValue || (k.name + sep),
                    description: k.description
                  };
                });
              }
              var keyPart = cur.slice(0, idx);
              var vals = normalizeStringList(typeof opts.values === "function" ? [] : opts.values);
              return vals.map(function (v) {
                return {
                  name: keyPart + sep + v.name,
                  displayName: v.displayName || v.name,
                  insertValue: keyPart + sep + (v.insertValue || v.name),
                  description: v.description
                };
              });
            }
          };
        },
        keyValueList: function (options) {
          var opts = options || {};
          var delimiter = typeof opts.delimiter === "string" ? opts.delimiter : ",";
          var sep = typeof opts.separator === "string" ? opts.separator : "=";
          return {
            custom: function (tokens) {
              var cur = tokens.length > 0 ? tokens[tokens.length - 1] : "";
              var lastDel = cur.lastIndexOf(delimiter);
              var prefix = lastDel >= 0 ? cur.slice(0, lastDel + delimiter.length) : "";
              var part = lastDel >= 0 ? cur.slice(lastDel + delimiter.length) : cur;
              var eq = part.indexOf(sep);
              if (eq === -1) {
                var keys = normalizeStringList(opts.keys);
                return keys.map(function (k) {
                  return {
                    name: prefix + k.name,
                    displayName: k.displayName || k.name,
                    insertValue: prefix + k.name + sep,
                    description: k.description
                  };
                });
              }
              var kPart = part.slice(0, eq);
              var vals = normalizeStringList(opts.values);
              return vals.map(function (v) {
                return {
                  name: prefix + kPart + sep + v.name,
                  displayName: v.displayName || v.name,
                  insertValue: prefix + kPart + sep + v.name,
                  description: v.description
                };
              });
            }
          };
        },
        valueList: function (options) {
          var opts = options || {};
          var delimiter = typeof opts.delimiter === "string" ? opts.delimiter : ",";
          return {
            custom: function (tokens) {
              var cur = tokens.length > 0 ? tokens[tokens.length - 1] : "";
              var lastDel = cur.lastIndexOf(delimiter);
              var prefix = lastDel >= 0 ? cur.slice(0, lastDel + delimiter.length) : "";
              var vals = normalizeStringList(opts.values);
              return vals.map(function (v) {
                return {
                  name: prefix + v.name,
                  displayName: v.displayName || v.name,
                  insertValue: prefix + (v.insertValue || v.name),
                  description: v.description
                };
              });
            }
          };
        },
        ai: function () {
          return { __caronBuiltin: "disabled" };
        }
      };

      globalThis.__caronHelpers = {
        createVersionedSpec: function (specName, versionFiles) {
          return {
            __caronVersionedSpec: true,
            name: specName,
            versions: Array.isArray(versionFiles) ? versionFiles : []
          };
        }
      };

      globalThis.__caronResolveLoadedSpec = function (loaded) {
        if (!loaded) return null;
        var resolved = loaded;
        if (typeof resolved === "function") {
          try {
            resolved = resolved();
          } catch (e) {
            return null;
          }
        }
        if (resolved && resolved.__caronVersionedSpec && Array.isArray(resolved.versions) && resolved.versions.length > 0) {
          // Pick the newest bundled versioned spec (e.g. `az/2.53.0`).
          var latest = resolved.versions[resolved.versions.length - 1];
          var sub = __caronLoadSpec(resolved.name + "/" + latest);
          if (sub) return sub;
        }
        return resolved;
      };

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

      function resolveDynamicNode(node, allTokens, cwd) {
        if (!node || typeof node !== "object") return node;
        if (node.loadSpec == null) return node;

        var loaded = null;
        try {
          if (typeof node.loadSpec === "string") {
            loaded = __caronLoadSpec(node.loadSpec);
          } else if (typeof node.loadSpec === "object" && typeof node.loadSpec.name === "string") {
            loaded = __caronLoadSpec(node.loadSpec.name);
          } else if (typeof node.loadSpec === "function") {
            var res = node.loadSpec(allTokens, makeExecuteCommand(cwd));
            if (typeof res === "string") {
              loaded = __caronLoadSpec(res);
            } else if (res && typeof res === "object" && typeof res.then !== "function") {
              loaded = res.name && !res.subcommands && !res.options && !res.args
                ? __caronLoadSpec(res.name)
                : res;
            }
          }
        } catch (e) {}

        if (!loaded || typeof loaded !== "object") return node;
        return Object.assign({}, loaded, {
          name: node.name || loaded.name,
          description: node.description || loaded.description,
          subcommands: toArray(node.subcommands).concat(toArray(loaded.subcommands)),
          options: toArray(node.options).concat(toArray(loaded.options)),
          args: node.args || loaded.args
        });
      }

      function makeExecuteCommand(cwd) {
        return function (req) {
          var payload = req;
          if (payload && typeof payload === "object" && !Array.isArray(payload) && !payload.cwd) {
            payload = Object.assign({ cwd: cwd }, payload);
          }
          var res = __caronExecSync(payload);
          return Promise.resolve(res);
        };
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
          var executeShellCommand = makeExecuteCommand(cwd);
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
          var scriptInput = null;
          try {
            scriptInput = typeof gen.script === "function" ? gen.script(allTokens) : gen.script;
          } catch (e) {
            return;
          }
          if (!scriptInput) return;

          var reqPayload = scriptInput;
          if (gen.cache && typeof gen.cache.ttl === "number") {
            if (Array.isArray(scriptInput) && scriptInput.length > 0) {
              reqPayload = { command: scriptInput[0], args: scriptInput.slice(1), ttl: gen.cache.ttl };
            }
          }

          var execRes = __caronExecSync(reqPayload);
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
        if (!argSpec || typeof argSpec !== "object") return false;

        if (argSpec.loadSpec != null) {
          var loadedArg = resolveDynamicNode(argSpec, allTokens, cwd);
          if (loadedArg !== argSpec) {
            var loadedSubs = toArray(loadedArg.subcommands);
            for (var ls = 0; ls < loadedSubs.length; ls++) {
              var lsc = loadedSubs[ls];
              if (!lsc || lsc.hidden) continue;
              pushSuggestionItem(outSuggestions, lsc, "subcommand", formatExpectedArgs(lsc.args));
            }
          }
        }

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

        return Boolean(argSpec.isCommand);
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
        var rootNode = resolveDynamicNode(spec, allTokens, cwd);
        var nodeChain = [rootNode];
        var currentNode = rootNode;
        var usedOptions = Object.create(null);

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

          if (pendingOptionArgIndex < pendingOptionArgs.length) {
            var expectedOptArg = pendingOptionArgs[pendingOptionArgIndex];
            if (!expectedOptArg.isVariadic) {
              pendingOptionArgIndex++;
            } else if (!seenDoubleDash && tok.charAt(0) === "-") {
              pendingOptionArgs = [];
              pendingOptionArgIndex = 0;
            } else {
              continue;
            }
            if (pendingOptionArgIndex <= pendingOptionArgs.length) {
              continue;
            }
          }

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
                if (optArgs.length > 0 && !matchedOpt.requiresSeparator) {
                  pendingOptionArgs = optArgs;
                  pendingOptionArgIndex = 0;
                }
              }
            }
            continue;
          }

          if (positionalCount === 0) {
            var sub = findSubcommand(currentNode, tok);
            if (sub) {
              sub = resolveDynamicNode(sub, allTokens, cwd);
              currentNode = sub;
              nodeChain.push(sub);
              positionalCount = 0;
              pendingOptionArgs = [];
              pendingOptionArgIndex = 0;
              continue;
            }
          }

          positionalCount++;
        }

        // Run dynamic `generateSpec` on the resolved node if defined (e.g. make/npm/cargo/just).
        if (currentNode && typeof currentNode.generateSpec === "function") {
          try {
            var genPromise = currentNode.generateSpec(allTokens, makeExecuteCommand(cwd));
            if (genPromise && typeof genPromise.then === "function") {
              globalThis.__caronPendingPromises.push(genPromise);
              genPromise.then(
                function (dynamicSub) {
                  if (!dynamicSub || typeof dynamicSub !== "object") return;
                  var dSubs = toArray(dynamicSub.subcommands);
                  for (var ds = 0; ds < dSubs.length; ds++) {
                    if (dSubs[ds] && !dSubs[ds].hidden) {
                      globalThis.__caronResolvedAsyncItems.push(Object.assign({}, dSubs[ds], { __caronKind: "subcommand" }));
                    }
                  }
                },
                function () {}
              );
            }
          } catch (e) {}
        }

        var suggestions = [];
        var fsQueries = [];
        var isCommandArg = false;
        var currentOptions = collectOptions(nodeChain);

        // Case A: Completing `--option=value`.
        if (activeOptionName && !hasDoubleDash) {
          var inlineOpt = findOption(currentOptions, activeOptionName);
          if (inlineOpt && inlineOpt.args) {
            var inlineArgs = toArray(inlineOpt.args);
            if (inlineArgs.length > 0) {
              if (evaluateArg(inlineArgs[0], allTokens, cwd, suggestions, fsQueries)) {
                isCommandArg = true;
              }
            }
          }
          return finalizeResult(suggestions, fsQueries, isCommandArg);
        }

        var typingFlag = !hasDoubleDash && currentWord.charAt(0) === "-";

        // Case B: Pending argument of the immediately preceding option.
        if (!typingFlag && pendingOptionArgIndex < pendingOptionArgs.length) {
          var optArg = pendingOptionArgs[pendingOptionArgIndex];
          if (evaluateArg(optArg, allTokens, cwd, suggestions, fsQueries)) {
            isCommandArg = true;
          }
          if (!optArg.isOptional) {
            return finalizeResult(suggestions, fsQueries, isCommandArg);
          }
        }

        // Subcommands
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
            if (evaluateArg(activeArg, allTokens, cwd, suggestions, fsQueries)) {
              isCommandArg = true;
            }
          }
        }

        // Additional suggestions on the node itself.
        if (!typingFlag && positionalCount === 0 && currentNode && currentNode.additionalSuggestions) {
          var extras = toArray(currentNode.additionalSuggestions);
          for (var e = 0; e < extras.length; e++) {
            pushSuggestionItem(suggestions, extras[e], "subcommand", "");
          }
        }

        return finalizeResult(suggestions, fsQueries, isCommandArg);
      };

      function finalizeResult(suggestions, fsQueries, isCommandArg) {
        return {
          suggestions: suggestions,
          fileSystemQueries: fsQueries,
          isCommandArg: Boolean(isCommandArg),
          hasPendingAsync: globalThis.__caronPendingPromises.length > 0
        };
      }

      globalThis.__caronDrainAsyncResults = function () {
        var out = [];
        var list = globalThis.__caronResolvedAsyncItems;
        for (var i = 0; i < list.length; i++) {
          var item = list[i];
          var k = (item && item.__caronKind) ? item.__caronKind : "generator";
          pushSuggestionItem(out, item, k, "");
        }
        globalThis.__caronResolvedAsyncItems = [];
        return out;
      };
    })();
    """#
}
