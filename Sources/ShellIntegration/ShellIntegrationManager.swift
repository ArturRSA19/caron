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
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeURL.appendingPathComponent(".config/caron", isDirectory: true)
    }

    /// Stable path the shell scripts check for the `caron` helper CLI, wherever Caron.app lives.
    public static func stableCLILinkURL(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        defaultConfigDirectory(homeURL: homeURL).appendingPathComponent("bin/caron")
    }

    /// Points `~/.config/caron/bin/caron` at the helper CLI inside the running bundle, so the
    /// shell scripts find it even when Caron.app is not in /Applications (needed for DSR in
    /// VS Code, Ghostty and WezTerm). Only touches a symlink; never replaces a regular file.
    @discardableResult
    public static func linkHelperCLI(
        executableDirectory: URL,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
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
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        defaultConfigDirectory(homeURL: homeURL).appendingPathComponent("init.\(shell.rawValue)")
    }

    public static func defaultInstalledZshScriptURL(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        defaultInstalledScriptURL(for: .zsh, homeURL: homeURL)
    }

    public static func defaultZshrcURL(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeURL.appendingPathComponent(".zshrc")
    }

    public static func defaultBashrcURL(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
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
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeURL.appendingPathComponent(".config/fish/config.fish")
    }

    public static func defaultConfigFileURL(
        for shell: ShellKind,
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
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
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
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
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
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
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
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
