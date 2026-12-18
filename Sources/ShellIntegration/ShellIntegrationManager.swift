import CryptoKit
import Foundation
import IPC
import Parser

public struct ShellInstallPlan: Sendable, Equatable {
    public let shell: ShellKind
    public let configFileURL: URL
    public let installedScriptURL: URL
    public let snippetToAdd: String
    public let alreadyInstalled: Bool

    /// Backward-compatible alias for Zsh callers.
    public var zshrcURL: URL { configFileURL }

    public init(
        shell: ShellKind = .zsh,
        configFileURL: URL,
        installedScriptURL: URL,
        snippetToAdd: String,
        alreadyInstalled: Bool
    ) {
        self.shell = shell
        self.configFileURL = configFileURL
        self.installedScriptURL = installedScriptURL
        self.snippetToAdd = snippetToAdd
        self.alreadyInstalled = alreadyInstalled
    }

    public init(
        zshrcURL: URL,
        installedScriptURL: URL,
        snippetToAdd: String,
        alreadyInstalled: Bool
    ) {
        self.init(
            shell: .zsh,
            configFileURL: zshrcURL,
            installedScriptURL: installedScriptURL,
            snippetToAdd: snippetToAdd,
            alreadyInstalled: alreadyInstalled
        )
    }
}

public struct ShellInstallResult: Sendable, Equatable {
    public let shell: ShellKind
    public let backupURL: URL?
    public let installedScriptURL: URL
    public let modifiedConfigFile: Bool

    /// Backward-compatible alias for Zsh callers.
    public var modifiedZshrc: Bool { modifiedConfigFile }

    public init(
        shell: ShellKind = .zsh,
        backupURL: URL?,
        installedScriptURL: URL,
        modifiedConfigFile: Bool
    ) {
        self.shell = shell
        self.backupURL = backupURL
        self.installedScriptURL = installedScriptURL
        self.modifiedConfigFile = modifiedConfigFile
    }

    public init(backupURL: URL?, installedScriptURL: URL, modifiedZshrc: Bool) {
        self.init(
            shell: .zsh,
            backupURL: backupURL,
            installedScriptURL: installedScriptURL,
            modifiedConfigFile: modifiedZshrc
        )
    }
}

public struct ShellUninstallResult: Sendable, Equatable {
    public let shell: ShellKind
    public let backupURL: URL?
    public let removedBlockFromConfig: Bool
    public let removedScriptFile: Bool

    /// Backward-compatible alias for Zsh callers.
    public var removedBlockFromZshrc: Bool { removedBlockFromConfig }

    public init(
        shell: ShellKind = .zsh,
        backupURL: URL?,
        removedBlockFromConfig: Bool,
        removedScriptFile: Bool
    ) {
        self.shell = shell
        self.backupURL = backupURL
        self.removedBlockFromConfig = removedBlockFromConfig
        self.removedScriptFile = removedScriptFile
    }

    public init(backupURL: URL?, removedBlockFromZshrc: Bool, removedScriptFile: Bool) {
        self.init(
            shell: .zsh,
            backupURL: backupURL,
            removedBlockFromConfig: removedBlockFromZshrc,
            removedScriptFile: removedScriptFile
        )
    }
}

public struct DetectedShellInfo: Sendable, Equatable {
    public let shell: ShellKind
    public let binaryPath: String?
    public let version: String?
    public let isSupported: Bool
    public let note: String?
}

public struct ManagedScriptRecord: Codable, Sendable, Equatable {
    public let version: String?
    public let sha256: String

    public init(version: String?, sha256: String) {
        self.version = version
        self.sha256 = sha256
    }
}

public enum ShellScriptSyncOutcome: Sendable, Equatable {
    case notInstalled(ShellKind)
    case upToDate(shell: ShellKind, version: String?)
    case updated(shell: ShellKind, fromVersion: String?, toVersion: String?, backupURL: URL?)
    case userModified(shell: ShellKind, installedURL: URL, installedVersion: String?, bundledVersion: String?)
}

public enum ShellIntegrationError: Error, LocalizedError, Sendable {
    case bundledScriptNotFound(ShellKind)
    case cancelledByUser

    public var errorDescription: String? {
        switch self {
        case .bundledScriptNotFound(let shell):
            return "Bundled init.\(shell.rawValue) script was not found inside Caron resources."
        case .cancelledByUser:
            return "Installation cancelled by user."
        }
    }
}

/// Manages safe, reversible Zsh, Bash, and Fish integrations (config backup, preview, confirmation, and uninstall).
public enum ShellIntegrationManager {
    public static let beginMarker = "# >>> caron initialize >>>"
    public static let endMarker = "# <<< caron initialize <<<"
    public static let scriptVersionHeaderPrefix = "# caron-script-version:"

    /// SHA-256 digests of unmodified pre-0.5.0 Caron init scripts so upgrading from 0.1.0–0.4.0
    /// (before `managed-scripts.json` existed) updates cleanly without clobbering manual edits.
    public static let knownLegacyScriptHashes: Set<String> = [
        // init.zsh (0.1.0 – 0.4.0)
        "cb6796c07598c1d49ac63e5143b41eadff256571ca22e1ccf89d4501f933cf2a",
        "a410744158100b000e3bffc62819ed14f2bcc2a23ffbb68fb334bfb21c11e6ad",
        "aef84d5b6bc057026702a338508317d40380c3328c02f58c664cfd953d2c9a11",
        "a0a82c10440f4560909317c7c860c9e830ea69335fe8b8ef3a615bcf969f8779",
        "766d64dea06bd36e5acd0df0b0a6ecc26612e566bc348ba7423a71a581090b3c",
        "b8b2e842852046034c3bd939cc859717d76f51a76d806cfd64cf852d1cd15d6e",
        "2b05b70304b26d264347139c2f8fc7962d4f2d7b2df007dfb8b5d0c3308796fd",
        "089b2c85ca702a784b72578024be1e9be1edff2048479161f8b30c96639b576b",
        // init.bash (0.3.0 – 0.4.0)
        "2c5b1ff25b6fb0da868e3037d6911d70c58527ee80d2bf590ccfd8800cadc13c",
        "b44cd678bf08d1f0cc49ce108636413e84f55696a6ad17354fc9988841c864ec",
        "5c7dba721a16ff8f10e468943a83049ad57d93a9cfe2f62214f2ce04b6bff160",
        "4101f481a5f61e302c4455905417c25ff09edb26b8980ce68c4e0b9abc93b053",
        // init.fish (0.3.0 – 0.4.0)
        "c11d5bdca897c5ec00ab31c8728ddef800c2d35b78bb5ad62891741eab2d3760",
        "cf47f9a2a9bd382e524edbf622f5c2daf2aa7b4265a151e0f34b05f3f08b6652",
        "2aebed95edebb9195e2054e85b622fc29095b331ecb25edfe3a3ee5922ce0b29",
        // 0.5.0 shipped init.{zsh,bash,fish}
        "530cad0e64e9c69fb12789094cb3e97edc4296f5f1f54b1850d19d1401fc9070",
        "d66522ab559d2fea5e09b29787b8702c4f69b1b18221e783a1f5ee911cc432b0",
        "858c0a35d4466c17104ad068ce42bb0c2428e3526229ce72a18d578d7ab5af6c",
    ]

    // MARK: - Resource & Path Resolution

    /// Resolves the effective user home directory, honoring explicit `CARON_HOME` or `$HOME`
    /// overrides before falling back to `FileManager.default.homeDirectoryForCurrentUser`.
    public static func resolveHomeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> URL {
        if let override = environment["CARON_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if let envHome = environment["HOME"], !envHome.isEmpty {
            return URL(fileURLWithPath: envHome, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    public static func bundledInitURL(for shell: ShellKind) -> URL? {
        switch shell {
        case .zsh:
            return Bundle.module.url(forResource: "init", withExtension: "zsh", subdirectory: "Shell/zsh")
        case .bash:
            return Bundle.module.url(forResource: "init", withExtension: "bash", subdirectory: "Shell/bash")
        case .fish:
            return Bundle.module.url(forResource: "init", withExtension: "fish", subdirectory: "Shell/fish")
        }
    }

    public static func bundledZshInitURL() -> URL? {
        bundledInitURL(for: .zsh)
    }

    public static func bundledBashInitURL() -> URL? {
        bundledInitURL(for: .bash)
    }

    public static func bundledFishInitURL() -> URL? {
        bundledInitURL(for: .fish)
    }

    public static func defaultConfigDirectory(
        homeURL: URL = resolveHomeDirectory()
    ) -> URL {
        homeURL.appendingPathComponent(".config/caron", isDirectory: true)
    }

    /// Stable path the shell scripts check for the `caron` helper CLI, wherever Caron.app lives.
    public static func stableCLILinkURL(
        homeURL: URL = resolveHomeDirectory()
    ) -> URL {
        defaultConfigDirectory(homeURL: homeURL).appendingPathComponent("bin/caron")
    }

    /// Points `~/.config/caron/bin/caron` at the helper CLI inside the running bundle, so the
    /// shell scripts find it even when Caron.app is not in /Applications (needed for DSR in
    /// VS Code, Ghostty and WezTerm). Only touches a symlink; never replaces a regular file.
    @discardableResult
    public static func linkHelperCLI(
        executableDirectory: URL,
        homeURL: URL = resolveHomeDirectory()
    ) -> Bool {
        let fm = FileManager.default
        let target = executableDirectory.appendingPathComponent("caron")
        guard fm.isExecutableFile(atPath: target.path) else { return false }
        let link = stableCLILinkURL(homeURL: homeURL)
        if let existing = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            if existing == target.path { return true }
            try? fm.removeItem(at: link)
        } else if fm.fileExists(atPath: link.path) {
            return false
        }
        do {
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
            return true
        } catch {
            return false
        }
    }

    public static func defaultInstalledScriptURL(
        for shell: ShellKind,
        homeURL: URL = resolveHomeDirectory()
    ) -> URL {
        defaultConfigDirectory(homeURL: homeURL).appendingPathComponent("init.\(shell.rawValue)")
    }

    public static func defaultInstalledZshScriptURL(
        homeURL: URL = resolveHomeDirectory()
    ) -> URL {
        defaultInstalledScriptURL(for: .zsh, homeURL: homeURL)
    }

    public static func defaultZshrcURL(
        homeURL: URL = resolveHomeDirectory()
    ) -> URL {
        homeURL.appendingPathComponent(".zshrc")
    }

    public static func defaultBashrcURL(
        homeURL: URL = resolveHomeDirectory()
    ) -> URL {
        let fm = FileManager.default
        let bashrc = homeURL.appendingPathComponent(".bashrc")
        let bashProfile = homeURL.appendingPathComponent(".bash_profile")
        if fm.fileExists(atPath: bashrc.path) {
            return bashrc
        }
        if fm.fileExists(atPath: bashProfile.path) {
            return bashProfile
        }
        return bashrc
    }

    public static func defaultFishConfigURL(
        homeURL: URL = resolveHomeDirectory()
    ) -> URL {
        homeURL.appendingPathComponent(".config/fish/config.fish")
    }

    public static func defaultConfigFileURL(
        for shell: ShellKind,
        homeURL: URL = resolveHomeDirectory()
    ) -> URL {
        switch shell {
        case .zsh: return defaultZshrcURL(homeURL: homeURL)
        case .bash: return defaultBashrcURL(homeURL: homeURL)
        case .fish: return defaultFishConfigURL(homeURL: homeURL)
        }
    }

    // MARK: - Snippets

    public static func snippet(
        for shell: ShellKind,
        scriptURL: URL,
        cliBinaryPath: String? = nil
    ) -> String {
        let escapedScript = scriptURL.path.replacingOccurrences(of: "\"", with: "\\\"")
        let escapedCLI = cliBinaryPath?.replacingOccurrences(of: "\"", with: "\\\"")

        switch shell {
        case .zsh:
            if let escapedCLI, !escapedCLI.isEmpty {
                return """
                \(beginMarker)
                [[ -z "${CARON_CLI:-}" && -x "\(escapedCLI)" ]] && export CARON_CLI="\(escapedCLI)"
                [[ -f "\(escapedScript)" ]] && source "\(escapedScript)"
                \(endMarker)
                """
            }
            return """
            \(beginMarker)
            [[ -f "\(escapedScript)" ]] && source "\(escapedScript)"
            \(endMarker)
            """

        case .bash:
            if let escapedCLI, !escapedCLI.isEmpty {
                return """
                \(beginMarker)
                [[ -z "${CARON_CLI:-}" && -x "\(escapedCLI)" ]] && export CARON_CLI="\(escapedCLI)"
                [[ -f "\(escapedScript)" ]] && source "\(escapedScript)"
                \(endMarker)
                """
            }
            return """
            \(beginMarker)
            [[ -f "\(escapedScript)" ]] && source "\(escapedScript)"
            \(endMarker)
            """

        case .fish:
            if let escapedCLI, !escapedCLI.isEmpty {
                return """
                \(beginMarker)
                if not set -q CARON_CLI; and test -x "\(escapedCLI)"
                    set -gx CARON_CLI "\(escapedCLI)"
                end
                test -f "\(escapedScript)"; and source "\(escapedScript)"
                \(endMarker)
                """
            }
            return """
            \(beginMarker)
            test -f "\(escapedScript)"; and source "\(escapedScript)"
            \(endMarker)
            """
        }
    }

    public static func snippet(forScriptURL scriptURL: URL) -> String {
        snippet(for: .zsh, scriptURL: scriptURL, cliBinaryPath: nil)
    }

    // MARK: - Status & Version Detection

    public static func isInstalled(
        shell: ShellKind,
        configFileURL: URL? = nil,
        homeURL: URL = resolveHomeDirectory()
    ) -> Bool {
        let target = configFileURL ?? defaultConfigFileURL(for: shell, homeURL: homeURL)
        if containsManagedBlock(in: target) {
            return true
        }
        // For Bash on macOS, check both ~/.bashrc and ~/.bash_profile if no explicit file was passed.
        if shell == .bash && configFileURL == nil {
            let bashProfile = homeURL.appendingPathComponent(".bash_profile")
            if containsManagedBlock(in: bashProfile) {
                return true
            }
        }
        return false
    }

    public static func isInstalled(zshrcURL: URL = defaultZshrcURL()) -> Bool {
        containsManagedBlock(in: zshrcURL)
    }

    /// Detects the best available binary and version for `shell` on this machine.
    public static func detectShellInfo(for shell: ShellKind) -> DetectedShellInfo {
        let candidates: [String]
        switch shell {
        case .zsh:
            candidates = ["/opt/homebrew/bin/zsh", "/usr/local/bin/zsh", "/bin/zsh"]
        case .bash:
            candidates = ["/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/bin/bash"]
        case .fish:
            candidates = ["/opt/homebrew/bin/fish", "/usr/local/bin/fish", "/usr/bin/fish"]
        }

        let fm = FileManager.default
        guard let binary = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) else {
            return DetectedShellInfo(
                shell: shell,
                binaryPath: nil,
                version: nil,
                isSupported: false,
                note: "\(shell.rawValue) is not installed on this Mac."
            )
        }

        let version = queryShellVersion(shell: shell, binaryPath: binary)
        let (major, minor) = parseMajorMinor(version)

        switch shell {
        case .zsh:
            return DetectedShellInfo(shell: .zsh, binaryPath: binary, version: version, isSupported: true, note: nil)
        case .bash:
            let ok = major > 4 || (major == 4 && minor >= 3)
            let note = ok
                ? (binary == "/bin/bash" ? nil : "Use \(binary) (macOS /bin/bash 3.2 is not supported).")
                : "Found Bash \(version ?? "3.2") at \(binary). Caron requires Bash >= 4.3 (`brew install bash`)."
            return DetectedShellInfo(shell: .bash, binaryPath: binary, version: version, isSupported: ok, note: note)
        case .fish:
            let ok = major > 3 || (major == 3 && minor >= 6)
            let note = ok
                ? nil
                : "Found Fish \(version ?? "unknown") at \(binary). Caron requires Fish >= 3.6 (`brew install fish`)."
            return DetectedShellInfo(shell: .fish, binaryPath: binary, version: version, isSupported: ok, note: note)
        }
    }

    // MARK: - Generic Multi-Shell Plan / Install / Uninstall

    public static func makeInstallPlan(
        for shell: ShellKind,
        configFileURL: URL? = nil,
        targetScriptURL: URL? = nil,
        cliBinaryPath: String? = nil,
        homeURL: URL = resolveHomeDirectory()
    ) -> ShellInstallPlan {
        let rcURL = configFileURL ?? defaultConfigFileURL(for: shell, homeURL: homeURL)
        let scriptURL = targetScriptURL ?? defaultInstalledScriptURL(for: shell, homeURL: homeURL)
        let block = snippet(for: shell, scriptURL: scriptURL, cliBinaryPath: cliBinaryPath)
        return ShellInstallPlan(
            shell: shell,
            configFileURL: rcURL,
            installedScriptURL: scriptURL,
            snippetToAdd: block,
            alreadyInstalled: containsManagedBlock(in: rcURL)
        )
    }

    public static func install(
        plan: ShellInstallPlan,
        sourceScriptURL: URL? = nil
    ) throws -> ShellInstallResult {
        let resolvedSource = sourceScriptURL ?? bundledInitURL(for: plan.shell)
        guard let resolvedSource, FileManager.default.fileExists(atPath: resolvedSource.path) else {
            throw ShellIntegrationError.bundledScriptNotFound(plan.shell)
        }

        let fm = FileManager.default
        let scriptDir = plan.installedScriptURL.deletingLastPathComponent()
        try fm.createDirectory(at: scriptDir, withIntermediateDirectories: true)

        let scriptData = try Data(contentsOf: resolvedSource)
        try scriptData.write(to: plan.installedScriptURL, options: .atomic)
        recordManagedScript(
            shell: plan.shell,
            data: scriptData,
            inDirectory: scriptDir
        )

        let configDir = plan.configFileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: configDir.path) {
            try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        }

        var backupURL: URL? = nil
        var existingContent = ""
        if fm.fileExists(atPath: plan.configFileURL.path) {
            existingContent = try String(contentsOf: plan.configFileURL, encoding: .utf8)
            backupURL = try createBackup(of: plan.configFileURL)
        }

        if existingContent.contains(beginMarker) && existingContent.contains(endMarker) {
            let updated = replaceManagedBlock(in: existingContent, with: plan.snippetToAdd)
            try updated.write(to: plan.configFileURL, atomically: true, encoding: .utf8)
            return ShellInstallResult(
                shell: plan.shell,
                backupURL: backupURL,
                installedScriptURL: plan.installedScriptURL,
                modifiedConfigFile: updated != existingContent
            )
        }

        var newContent = existingContent
        if !newContent.isEmpty && !newContent.hasSuffix("\n") {
            newContent.append("\n")
        }
        if !newContent.isEmpty {
            newContent.append("\n")
        }
        newContent.append(plan.snippetToAdd)
        newContent.append("\n")

        try newContent.write(to: plan.configFileURL, atomically: true, encoding: .utf8)
        return ShellInstallResult(
            shell: plan.shell,
            backupURL: backupURL,
            installedScriptURL: plan.installedScriptURL,
            modifiedConfigFile: true
        )
    }

    public static func uninstall(
        shell: ShellKind,
        configFileURL: URL? = nil,
        installedScriptURL: URL? = nil,
        homeURL: URL = resolveHomeDirectory()
    ) throws -> ShellUninstallResult {
        let fm = FileManager.default
        let targetConfig = configFileURL ?? defaultConfigFileURL(for: shell, homeURL: homeURL)
        let targetScript = installedScriptURL ?? defaultInstalledScriptURL(for: shell, homeURL: homeURL)

        var candidateConfigs: [URL] = [targetConfig]
        if shell == .bash && configFileURL == nil {
            let other = targetConfig.lastPathComponent == ".bashrc"
                ? homeURL.appendingPathComponent(".bash_profile")
                : homeURL.appendingPathComponent(".bashrc")
            if !candidateConfigs.contains(other) {
                candidateConfigs.append(other)
            }
        }

        var backupURL: URL? = nil
        var removedBlock = false

        for cfg in candidateConfigs {
            guard fm.fileExists(atPath: cfg.path) else { continue }
            let content = try String(contentsOf: cfg, encoding: .utf8)
            if content.contains(beginMarker) && content.contains(endMarker) {
                let bk = try createBackup(of: cfg)
                if backupURL == nil { backupURL = bk }
                let cleaned = removeManagedBlock(from: content)
                try cleaned.write(to: cfg, atomically: true, encoding: .utf8)
                removedBlock = true
            }
        }

        var removedScript = false
        if fm.fileExists(atPath: targetScript.path) {
            try fm.removeItem(at: targetScript)
            removedScript = true
            let dir = targetScript.deletingLastPathComponent()
            removeManagedScriptRecord(shell: shell, inDirectory: dir)
            if let remaining = try? fm.contentsOfDirectory(atPath: dir.path), remaining.isEmpty {
                try? fm.removeItem(at: dir)
            }
        }

        return ShellUninstallResult(
            shell: shell,
            backupURL: backupURL,
            removedBlockFromConfig: removedBlock,
            removedScriptFile: removedScript
        )
    }

    // MARK: - Managed Script Version & Safe Auto-Update (Phase 5 Part C)

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func scriptVersion(in data: Data) -> String? {
        guard let text = String(data: data.prefix(2048), encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n", maxSplits: 12, omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix(scriptVersionHeaderPrefix) {
                let value = trimmed
                    .dropFirst(scriptVersionHeaderPrefix.count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : value
            }
        }
        return nil
    }

    public static func scriptVersion(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return scriptVersion(in: data)
    }

    public static func managedScriptsManifestURL(inDirectory dir: URL) -> URL {
        dir.appendingPathComponent("managed-scripts.json")
    }

    public static func loadManagedScriptsManifest(inDirectory dir: URL) -> [String: ManagedScriptRecord] {
        let url = managedScriptsManifestURL(inDirectory: dir)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: ManagedScriptRecord].self, from: data)
        else {
            return [:]
        }
        return decoded
    }

    private static func saveManagedScriptsManifest(_ manifest: [String: ManagedScriptRecord], inDirectory dir: URL) {
        let url = managedScriptsManifestURL(inDirectory: dir)
        let fm = FileManager.default
        if manifest.isEmpty {
            try? fm.removeItem(at: url)
            return
        }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let encoded = try? encoder.encode(manifest) {
            try? encoded.write(to: url, options: .atomic)
        }
    }

    private static func recordManagedScript(shell: ShellKind, data: Data, inDirectory dir: URL) {
        var manifest = loadManagedScriptsManifest(inDirectory: dir)
        manifest[shell.rawValue] = ManagedScriptRecord(
            version: scriptVersion(in: data),
            sha256: sha256Hex(of: data)
        )
        saveManagedScriptsManifest(manifest, inDirectory: dir)
    }

    private static func removeManagedScriptRecord(shell: ShellKind, inDirectory dir: URL) {
        var manifest = loadManagedScriptsManifest(inDirectory: dir)
        guard manifest.removeValue(forKey: shell.rawValue) != nil else { return }
        saveManagedScriptsManifest(manifest, inDirectory: dir)
    }

    /// Compares installed `~/.config/caron/init.{zsh,bash,fish}` scripts against the app's bundled
    /// versions. Updates ONLY Caron-managed `init.*` files (never touching `.zshrc`/`.bashrc`/
    /// `config.fish`), and NEVER overwrites a script whose hash indicates manual user edits unless
    /// `forceOverwriteModified` is explicitly set after asking the user.
    @discardableResult
    /// Compares dotted numeric versions ("0.10.0" > "0.9.1"). Non-numeric parts count as 0.
    public static func isVersion(_ lhs: String, newerThan rhs: String) -> Bool {
        let l = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let r = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(l.count, r.count) {
            let a = i < l.count ? l[i] : 0
            let b = i < r.count ? r[i] : 0
            if a != b { return a > b }
        }
        return false
    }

    public static func syncInstalledScripts(
        shells: [ShellKind] = ShellKind.allCases,
        homeURL: URL = resolveHomeDirectory(),
        bundledSources: [ShellKind: URL]? = nil,
        forceOverwriteModified: Bool = false
    ) throws -> [ShellScriptSyncOutcome] {
        let fm = FileManager.default
        let configDir = defaultConfigDirectory(homeURL: homeURL)
        var manifest = loadManagedScriptsManifest(inDirectory: configDir)
        var manifestDirty = false
        var outcomes: [ShellScriptSyncOutcome] = []

        for shell in shells {
            let installedURL = defaultInstalledScriptURL(for: shell, homeURL: homeURL)
            guard fm.fileExists(atPath: installedURL.path) else {
                outcomes.append(.notInstalled(shell))
                continue
            }

            let sourceURL = bundledSources?[shell] ?? bundledInitURL(for: shell)
            guard let sourceURL, fm.fileExists(atPath: sourceURL.path) else {
                throw ShellIntegrationError.bundledScriptNotFound(shell)
            }

            let bundledData = try Data(contentsOf: sourceURL)
            let bundledHash = sha256Hex(of: bundledData)
            let bundledVersion = scriptVersion(in: bundledData)

            let installedData = try Data(contentsOf: installedURL)
            let installedHash = sha256Hex(of: installedData)
            let installedVersion = scriptVersion(in: installedData)

            if installedHash == bundledHash {
                if manifest[shell.rawValue]?.sha256 != bundledHash {
                    manifest[shell.rawValue] = ManagedScriptRecord(version: bundledVersion, sha256: bundledHash)
                    manifestDirty = true
                }
                outcomes.append(.upToDate(shell: shell, version: bundledVersion))
                continue
            }

            // Never downgrade: an older Caron.app (e.g. a stale copy in Downloads) must not replace
            // a script installed by a newer one.
            if let installedVersion, let bundledVersion,
               isVersion(installedVersion, newerThan: bundledVersion)
            {
                outcomes.append(.upToDate(shell: shell, version: installedVersion))
                continue
            }

            let recordedHash = manifest[shell.rawValue]?.sha256
            let isUnmodifiedByUser: Bool
            if let recordedHash {
                isUnmodifiedByUser = (installedHash == recordedHash)
            } else {
                isUnmodifiedByUser = knownLegacyScriptHashes.contains(installedHash)
            }

            if !isUnmodifiedByUser && !forceOverwriteModified {
                outcomes.append(.userModified(
                    shell: shell,
                    installedURL: installedURL,
                    installedVersion: installedVersion,
                    bundledVersion: bundledVersion
                ))
                continue
            }

            var backupURL: URL? = nil
            if !isUnmodifiedByUser && forceOverwriteModified {
                backupURL = try createBackup(of: installedURL)
            }

            try bundledData.write(to: installedURL, options: .atomic)
            manifest[shell.rawValue] = ManagedScriptRecord(version: bundledVersion, sha256: bundledHash)
            manifestDirty = true

            outcomes.append(.updated(
                shell: shell,
                fromVersion: installedVersion,
                toVersion: bundledVersion,
                backupURL: backupURL
            ))
        }

        if manifestDirty {
            saveManagedScriptsManifest(manifest, inDirectory: configDir)
        }

        return outcomes
    }

    // MARK: - Backward-Compatible Zsh Wrappers

    public static func makeZshInstallPlan(
        zshrcURL: URL = defaultZshrcURL(),
        targetScriptURL: URL = defaultInstalledZshScriptURL()
    ) -> ShellInstallPlan {
        makeInstallPlan(for: .zsh, configFileURL: zshrcURL, targetScriptURL: targetScriptURL)
    }

    public static func installZsh(
        plan: ShellInstallPlan,
        sourceScriptURL: URL? = bundledZshInitURL()
    ) throws -> ShellInstallResult {
        try install(plan: plan, sourceScriptURL: sourceScriptURL)
    }

    public static func uninstallZsh(
        zshrcURL: URL = defaultZshrcURL(),
        installedScriptURL: URL = defaultInstalledZshScriptURL()
    ) throws -> ShellUninstallResult {
        try uninstall(shell: .zsh, configFileURL: zshrcURL, installedScriptURL: installedScriptURL)
    }

    // MARK: - Helpers

    private static func containsManagedBlock(in url: URL) -> Bool {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return content.contains(beginMarker) && content.contains(endMarker)
    }

    private static func queryShellVersion(shell: ShellKind, binaryPath: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binaryPath)
        switch shell {
        case .zsh:
            proc.arguments = ["-f", "-c", "echo $ZSH_VERSION"]
        case .bash:
            proc.arguments = ["--noprofile", "--norc", "-c", "printf '%s' \"$BASH_VERSION\""]
        case .fish:
            proc.arguments = ["--no-config", "-c", "printf '%s' \"$FISH_VERSION\""]
            proc.environment = ["HOME": "/tmp", "PATH": "/usr/bin:/bin"]
        }
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let raw = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return raw?.isEmpty == false ? raw : nil
        } catch {
            return nil
        }
    }

    private static func parseMajorMinor(_ version: String?) -> (Int, Int) {
        guard let version else { return (0, 0) }
        let parts = version.split(separator: ".")
        let major = parts.first.flatMap { Int($0.prefix(while: \.isNumber)) } ?? 0
        let minor = parts.dropFirst().first.flatMap { Int($0.prefix(while: \.isNumber)) } ?? 0
        return (major, minor)
    }

    private static func createBackup(of fileURL: URL) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        let backupName = "\(fileURL.lastPathComponent).caron-backup.\(stamp)"
        var candidate = fileURL.deletingLastPathComponent().appendingPathComponent(backupName)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = fileURL.deletingLastPathComponent()
                .appendingPathComponent("\(backupName).\(counter)")
            counter += 1
        }
        try FileManager.default.copyItem(at: fileURL, to: candidate)
        return candidate
    }

    private static func replaceManagedBlock(in content: String, with replacement: String) -> String {
        guard let startRange = content.range(of: beginMarker),
              let endRange = content.range(of: endMarker, range: startRange.upperBound..<content.endIndex)
        else {
            return content
        }
        return content.replacingCharacters(in: startRange.lowerBound..<endRange.upperBound, with: replacement)
    }

    private static func removeManagedBlock(from content: String) -> String {
        guard let startRange = content.range(of: beginMarker),
              let endRange = content.range(of: endMarker, range: startRange.upperBound..<content.endIndex)
        else {
            return content
        }
        var lower = startRange.lowerBound
        var upper = endRange.upperBound

        if upper < content.endIndex && content[upper] == "\n" {
            upper = content.index(after: upper)
        }
        if lower > content.startIndex {
            let prev = content.index(before: lower)
            if content[prev] == "\n" {
                lower = prev
            }
        }

        var result = content
        result.removeSubrange(lower..<upper)
        return result
    }
}
