import Foundation
import IPC

public struct ShellInstallPlan: Sendable, Equatable {
    public let zshrcURL: URL
    public let installedScriptURL: URL
    public let snippetToAdd: String
    public let alreadyInstalled: Bool

    public init(
        zshrcURL: URL,
        installedScriptURL: URL,
        snippetToAdd: String,
        alreadyInstalled: Bool
    ) {
        self.zshrcURL = zshrcURL
        self.installedScriptURL = installedScriptURL
        self.snippetToAdd = snippetToAdd
        self.alreadyInstalled = alreadyInstalled
    }
}

public struct ShellInstallResult: Sendable, Equatable {
    public let backupURL: URL?
    public let installedScriptURL: URL
    public let modifiedZshrc: Bool

    public init(backupURL: URL?, installedScriptURL: URL, modifiedZshrc: Bool) {
        self.backupURL = backupURL
        self.installedScriptURL = installedScriptURL
        self.modifiedZshrc = modifiedZshrc
    }
}

public struct ShellUninstallResult: Sendable, Equatable {
    public let backupURL: URL?
    public let removedBlockFromZshrc: Bool
    public let removedScriptFile: Bool

    public init(backupURL: URL?, removedBlockFromZshrc: Bool, removedScriptFile: Bool) {
        self.backupURL = backupURL
        self.removedBlockFromZshrc = removedBlockFromZshrc
        self.removedScriptFile = removedScriptFile
    }
}

public enum ShellIntegrationError: Error, LocalizedError, Sendable {
    case bundledScriptNotFound
    case cancelledByUser

    public var errorDescription: String? {
        switch self {
        case .bundledScriptNotFound:
            return "Bundled init.zsh script was not found inside Caron resources."
        case .cancelledByUser:
            return "Installation cancelled by user."
        }
    }
}

/// Manages safe, reversible Zsh integration (`~/.zshrc` backup, preview, confirmation, and uninstall).
public enum ShellIntegrationManager {
    public static let beginMarker = "# >>> caron initialize >>>"
    public static let endMarker = "# <<< caron initialize <<<"

    public static func bundledZshInitURL() -> URL? {
        Bundle.module.url(forResource: "init", withExtension: "zsh", subdirectory: "Shell/zsh")
    }

    public static func defaultConfigDirectory(homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeURL.appendingPathComponent(".config/caron", isDirectory: true)
    }

    public static func defaultInstalledZshScriptURL(homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        defaultConfigDirectory(homeURL: homeURL).appendingPathComponent("init.zsh")
    }

    public static func defaultZshrcURL(homeURL: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeURL.appendingPathComponent(".zshrc")
    }

    public static func snippet(forScriptURL scriptURL: URL) -> String {
        let escapedPath = scriptURL.path.replacingOccurrences(of: "\"", with: "\\\"")
        return """
        \(beginMarker)
        [[ -f "\(escapedPath)" ]] && source "\(escapedPath)"
        \(endMarker)
        """
    }

    public static func isInstalled(zshrcURL: URL = defaultZshrcURL()) -> Bool {
        guard let content = try? String(contentsOf: zshrcURL, encoding: .utf8) else { return false }
        return content.contains(beginMarker) && content.contains(endMarker)
    }

    /// Prepares the exact installation plan so callers can display the line to be added and ask for confirmation.
    public static func makeZshInstallPlan(
        zshrcURL: URL = defaultZshrcURL(),
        targetScriptURL: URL = defaultInstalledZshScriptURL()
    ) -> ShellInstallPlan {
        let block = snippet(forScriptURL: targetScriptURL)
        return ShellInstallPlan(
            zshrcURL: zshrcURL,
            installedScriptURL: targetScriptURL,
            snippetToAdd: block,
            alreadyInstalled: isInstalled(zshrcURL: zshrcURL)
        )
    }

    /// Copies the bundled `init.zsh`, creates a timestamped backup of `~/.zshrc`, and appends the Caron block
    /// at the end of `~/.zshrc` (after existing completions such as `ng completion`, `compinit`, etc.).
    public static func installZsh(
        plan: ShellInstallPlan,
        sourceScriptURL: URL? = bundledZshInitURL()
    ) throws -> ShellInstallResult {
        guard let sourceScriptURL, FileManager.default.fileExists(atPath: sourceScriptURL.path) else {
            throw ShellIntegrationError.bundledScriptNotFound
        }

        let fm = FileManager.default
        let scriptDir = plan.installedScriptURL.deletingLastPathComponent()
        try fm.createDirectory(at: scriptDir, withIntermediateDirectories: true)

        let scriptData = try Data(contentsOf: sourceScriptURL)
        try scriptData.write(to: plan.installedScriptURL, options: .atomic)

        var backupURL: URL? = nil
        var existingContent = ""
        if fm.fileExists(atPath: plan.zshrcURL.path) {
            existingContent = try String(contentsOf: plan.zshrcURL, encoding: .utf8)
            backupURL = try createBackup(of: plan.zshrcURL)
        }

        if existingContent.contains(beginMarker) && existingContent.contains(endMarker) {
            // Update the block in place cleanly without duplicating.
            let updated = replaceManagedBlock(in: existingContent, with: plan.snippetToAdd)
            try updated.write(to: plan.zshrcURL, atomically: true, encoding: .utf8)
            return ShellInstallResult(
                backupURL: backupURL,
                installedScriptURL: plan.installedScriptURL,
                modifiedZshrc: updated != existingContent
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

        try newContent.write(to: plan.zshrcURL, atomically: true, encoding: .utf8)
        return ShellInstallResult(
            backupURL: backupURL,
            installedScriptURL: plan.installedScriptURL,
            modifiedZshrc: true
        )
    }

    /// Reversibly uninstalls Caron from `~/.zshrc` (with backup) and removes the installed `init.zsh`.
    public static func uninstallZsh(
        zshrcURL: URL = defaultZshrcURL(),
        installedScriptURL: URL = defaultInstalledZshScriptURL()
    ) throws -> ShellUninstallResult {
        let fm = FileManager.default
        var backupURL: URL? = nil
        var removedBlock = false

        if fm.fileExists(atPath: zshrcURL.path) {
            let content = try String(contentsOf: zshrcURL, encoding: .utf8)
            if content.contains(beginMarker) && content.contains(endMarker) {
                backupURL = try createBackup(of: zshrcURL)
                let cleaned = removeManagedBlock(from: content)
                try cleaned.write(to: zshrcURL, atomically: true, encoding: .utf8)
                removedBlock = true
            }
        }

        var removedScript = false
        if fm.fileExists(atPath: installedScriptURL.path) {
            try fm.removeItem(at: installedScriptURL)
            removedScript = true
            // Remove ~/.config/caron if empty.
            let dir = installedScriptURL.deletingLastPathComponent()
            if let remaining = try? fm.contentsOfDirectory(atPath: dir.path), remaining.isEmpty {
                try? fm.removeItem(at: dir)
            }
        }

        return ShellUninstallResult(
            backupURL: backupURL,
            removedBlockFromZshrc: removedBlock,
            removedScriptFile: removedScript
        )
    }

    // MARK: - Helpers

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

        // Clean up at most one trailing newline and leading blank line added by Caron.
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
