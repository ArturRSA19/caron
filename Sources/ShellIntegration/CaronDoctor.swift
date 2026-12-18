import ApplicationServices
import Foundation
import IPC
import Parser

public enum CaronBuildInfo {
    public static let version = "1.0.0"
}

// MARK: - Diagnostic Report Models (Sanitized, Zero PII)

public enum DoctorCheckStatus: String, Codable, Sendable, Equatable {
    case pass
    case warn
    case fail
    case info

    public var symbol: String {
        switch self {
        case .pass: return "✓"
        case .warn: return "!"
        case .fail: return "✗"
        case .info: return "·"
        }
    }
}

public struct DoctorCheckItem: Codable, Sendable, Equatable {
    public let id: String
    public let category: String
    public let label: String
    public let status: DoctorCheckStatus
    public let detail: String
    public let fixHint: String?

    public init(
        id: String,
        category: String,
        label: String,
        status: DoctorCheckStatus,
        detail: String,
        fixHint: String? = nil
    ) {
        self.id = id
        self.category = category
        self.label = label
        self.status = status
        self.detail = detail
        self.fixHint = fixHint
    }
}

public struct DoctorShellReport: Codable, Sendable, Equatable {
    public let shell: String
    public let detectedVersion: String?
    public let supported: Bool
    public let scriptInstalled: Bool
    public let scriptVersion: String?
    public let bundledVersion: String?
    public let scriptUserModified: Bool
    public let configBlockPresent: Bool
    public let configFile: String
    public let loadedInCurrentShell: Bool
}

public struct DoctorTerminalReport: Codable, Sendable, Equatable {
    public let termProgram: String?
    public let bundleID: String?
    public let recognized: Bool
    public let enabledInPreferences: Bool?
    public let usesDSR: Bool
    public let dsrWorked: Bool?
}

public struct DoctorVSCodeReport: Codable, Sendable, Equatable {
    public let installed: Bool
    public let enabledInPreferences: Bool
    public let settingsFileExists: Bool
    public let hasSuggestConflict: Bool
}

public struct DoctorUpdatesReport: Codable, Sendable, Equatable {
    public let configured: Bool
    public let automaticChecksEnabled: Bool
    /// Only the HTTPS appcast feed URL (never exposes any public/private key or unrelated URLs).
    public let feedURL: String?
    /// ISO-8601 UTC timestamp of Sparkle's last check (`SULastCheckTime`), or nil if never checked.
    public let lastCheckDate: String?
}

public struct DoctorReport: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let macosVersion: String
    public let architecture: String
    public let appVersion: String?
    public let cliVersion: String
    public let appPath: String?
    public let signature: CodeSignatureReport?
    public let accessibilityTrusted: Bool?
    public let daemonRunning: Bool
    public let socketPath: String
    public let socketPingMs: Double?
    public let helperLinkPath: String
    public let helperLinkTarget: String?
    public let helperLinkValid: Bool
    public let shells: [DoctorShellReport]
    public let currentTerminal: DoctorTerminalReport
    public let vscode: DoctorVSCodeReport
    public let updates: DoctorUpdatesReport
    public let checks: [DoctorCheckItem]

    public var hasFailures: Bool {
        checks.contains { $0.status == .fail }
    }

    public func formattedText() -> String {
        var lines: [String] = []
        lines.append("Caron Doctor (CLI v\(cliVersion), macOS \(macosVersion), \(architecture))")
        lines.append(String(repeating: "=", count: 58))

        let categories = orderedUniqueCategories()
        for category in categories {
            lines.append("")
            lines.append("[\(category)]")
            for item in checks where item.category == category {
                lines.append("  \(item.status.symbol) \(item.label): \(item.detail)")
                if let fix = item.fixHint, !fix.isEmpty, item.status == .fail || item.status == .warn {
                    lines.append("      Fix: \(fix)")
                }
            }
        }

        lines.append("")
        let failCount = checks.filter { $0.status == .fail }.count
        let warnCount = checks.filter { $0.status == .warn }.count
        if failCount == 0 && warnCount == 0 {
            lines.append("Summary: All checks passed.")
        } else {
            lines.append("Summary: \(failCount) issue(s), \(warnCount) warning(s).")
        }
        return lines.joined(separator: "\n")
    }

    public func formattedJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    private func orderedUniqueCategories() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in checks where seen.insert(item.category).inserted {
            result.append(item.category)
        }
        return result
    }
}

// MARK: - Diagnostic Collector

public struct DoctorOptions: Sendable {
    public let homeURL: URL
    public let environment: [String: String]
    public let socketPath: String
    public let cliVersion: String
    /// When running inside `CaronApp` (e.g. Preferences -> Copy Diagnostics), pass the app's own path and AX state.
    public let runningAppBundleURL: URL?
    public let runningAppVersion: String?
    public let runningAppAccessibilityTrusted: Bool?
    public let lastUpdateCheckDate: Date?
    /// Optional CLI binary path to help locate the enclosing `Caron.app`.
    public let currentCLIPath: String?
    /// Optional DSR probe closure (only invoked by CLI when running in a TTY on a DSR-based experimental terminal).
    public let probeDSR: (@Sendable () -> Bool?)?

    public init(
        homeURL: URL = ShellIntegrationManager.resolveHomeDirectory(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        socketPath: String = SocketPath.resolve(),
        cliVersion: String = CaronBuildInfo.version,
        runningAppBundleURL: URL? = nil,
        runningAppVersion: String? = nil,
        runningAppAccessibilityTrusted: Bool? = nil,
        lastUpdateCheckDate: Date? = nil,
        currentCLIPath: String? = nil,
        probeDSR: (@Sendable () -> Bool?)? = nil
    ) {
        self.homeURL = homeURL
        self.environment = environment
        self.socketPath = socketPath
        self.cliVersion = cliVersion
        self.runningAppBundleURL = runningAppBundleURL
        self.runningAppVersion = runningAppVersion
        self.runningAppAccessibilityTrusted = runningAppAccessibilityTrusted
        self.lastUpdateCheckDate = lastUpdateCheckDate
        self.currentCLIPath = currentCLIPath
        self.probeDSR = probeDSR
    }
}

/// Runs privacy-scrubbed local diagnostics shared by `caron doctor` and Preferences -> Copy Diagnostics.
///
/// Privacy invariants:
/// - Replaces home directory and any `/Users/<name>` segments with `~`.
/// - Never reads or prints command buffers, history, working directories, or certificate emails.
/// - Makes zero network requests.
public enum CaronDoctor {
    private static let dsrTerminalBundleIDs: Set<String> = [
        "com.mitchellh.ghostty",
        "com.github.wez.wezterm",
        "com.microsoft.VSCode",
    ]

    private struct MinimalPreferences: Decodable {
        let isEnabled: Bool?
        let enabledTerminals: [String]?
        let automaticallyChecksForUpdates: Bool?
    }

    public static func collect(options: DoctorOptions = DoctorOptions()) -> DoctorReport {
        let fm = FileManager.default
        let home = options.homeURL
        let env = options.environment
        var checks: [DoctorCheckItem] = []

        // 1. Ping running Caron daemon over local Unix socket (short timeout, never hangs)
        let ping = pingDaemon(socketPath: options.socketPath, timeoutMs: 250)

        // 2. Locate Caron.app bundle path & version
        let resolvedAppURL = locateAppBundle(
            runningAppBundleURL: options.runningAppBundleURL,
            ackBundlePath: ping.appBundlePath,
            cliPath: options.currentCLIPath,
            homeURL: home
        )
        let bundlePlistVersion = resolvedAppURL.flatMap { readBundleShortVersion(appURL: $0) }
        let appVersion = options.runningAppVersion ?? ping.appVersion ?? bundlePlistVersion
        let sanitizedAppPath = resolvedAppURL.map { sanitizePath($0.path, homeURL: home) }

        // App & CLI version check
        if let appVersion {
            let versionMatch = (appVersion == options.cliVersion)
            checks.append(DoctorCheckItem(
                id: "version",
                category: "App & Signature",
                label: "Versions",
                status: versionMatch ? .pass : .warn,
                detail: "App v\(appVersion), CLI v\(options.cliVersion)",
                fixHint: versionMatch ? nil : "App and CLI versions differ. Reinstall Caron or update ~/.config/caron/bin/caron by relaunching Caron.app."
            ))
        } else {
            checks.append(DoctorCheckItem(
                id: "version",
                category: "App & Signature",
                label: "Versions",
                status: .warn,
                detail: "App not found, CLI v\(options.cliVersion)",
                fixHint: "Install Caron.app into /Applications and launch it."
            ))
        }

        // App path check
        if let sanitizedAppPath {
            checks.append(DoctorCheckItem(
                id: "app_path",
                category: "App & Signature",
                label: "App Bundle",
                status: .pass,
                detail: sanitizedAppPath
            ))
        } else {
            checks.append(DoctorCheckItem(
                id: "app_path",
                category: "App & Signature",
                label: "App Bundle",
                status: .fail,
                detail: "Caron.app not found",
                fixHint: "Move Caron.app to /Applications and open it once."
            ))
        }

        // Code signature check
        let signature = resolvedAppURL.map { CodeSignatureInspector.inspect(url: $0) }
        if let sig = signature {
            let status: DoctorCheckStatus
            let fixHint: String?
            if !sig.isValid {
                status = .fail
                fixHint = "Re-download a verified release or re-sign locally with Scripts/bundle-app.sh."
            } else if sig.kind == .adhoc {
                status = .warn
                fixHint = "Ad-hoc builds reset macOS Accessibility trust after rebuilds. Sign with an Apple Development or Developer ID certificate."
            } else {
                status = .pass
                fixHint = nil
            }
            checks.append(DoctorCheckItem(
                id: "signature",
                category: "App & Signature",
                label: "Code Signature",
                status: status,
                detail: sig.summary,
                fixHint: fixHint
            ))
        } else {
            checks.append(DoctorCheckItem(
                id: "signature",
                category: "App & Signature",
                label: "Code Signature",
                status: .fail,
                detail: "Unavailable (Caron.app not located)",
                fixHint: "Install Caron.app into /Applications."
            ))
        }

        // 3. Daemon & Socket ping
        let sanitizedSocket = sanitizePath(options.socketPath, homeURL: home)
        if ping.responded {
            let msStr = ping.latencyMs.map { String(format: "%.1f ms", $0) } ?? "ok"
            checks.append(DoctorCheckItem(
                id: "daemon_socket",
                category: "Runtime & Accessibility",
                label: "App & Local Socket",
                status: .pass,
                detail: "Running, socket responding in \(msStr) (\(sanitizedSocket))"
            ))
        } else {
            checks.append(DoctorCheckItem(
                id: "daemon_socket",
                category: "Runtime & Accessibility",
                label: "App & Local Socket",
                status: .fail,
                detail: "Not responding at \(sanitizedSocket)",
                fixHint: "Launch Caron.app (`open /Applications/Caron.app`)."
            ))
        }

        // Accessibility permission
        let axTrusted: Bool? = options.runningAppAccessibilityTrusted ?? ping.accessibilityTrusted
        if let axTrusted {
            if axTrusted {
                checks.append(DoctorCheckItem(
                    id: "accessibility",
                    category: "Runtime & Accessibility",
                    label: "Accessibility Permission",
                    status: .pass,
                    detail: "Granted to Caron.app"
                ))
            } else {
                checks.append(DoctorCheckItem(
                    id: "accessibility",
                    category: "Runtime & Accessibility",
                    label: "Accessibility Permission",
                    status: .fail,
                    detail: "Not granted to Caron.app",
                    fixHint: "Open System Settings → Privacy & Security → Accessibility and enable Caron. If Caron is already toggled ON from an older build, remove it with (−) and re-add it with (+)."
                ))
            }
        } else if ping.responded {
            checks.append(DoctorCheckItem(
                id: "accessibility",
                category: "Runtime & Accessibility",
                label: "Accessibility Permission",
                status: .warn,
                detail: "Running Caron (v\(ping.appVersion ?? "older")) did not report Accessibility status",
                fixHint: "Restart Caron.app (v0.5.0+) and re-run `caron doctor`."
            ))
        } else {
            checks.append(DoctorCheckItem(
                id: "accessibility",
                category: "Runtime & Accessibility",
                label: "Accessibility Permission",
                status: .warn,
                detail: "Cannot verify while Caron.app is not running",
                fixHint: "Open Caron.app and re-run `caron doctor`."
            ))
        }

        // 4. Helper CLI symlink (`~/.config/caron/bin/caron`)
        let linkURL = ShellIntegrationManager.stableCLILinkURL(homeURL: home)
        let sanitizedLinkPath = sanitizePath(linkURL.path, homeURL: home)
        let rawLinkTarget = try? fm.destinationOfSymbolicLink(atPath: linkURL.path)
        let expectedCLI = resolvedAppURL?.appendingPathComponent("Contents/MacOS/caron").path
        var helperValid = false
        if let rawLinkTarget {
            let targetExists = fm.isExecutableFile(atPath: rawLinkTarget)
            let matchesApp = expectedCLI.map {
                URL(fileURLWithPath: rawLinkTarget).standardizedFileURL.path == URL(fileURLWithPath: $0).standardizedFileURL.path
            } ?? targetExists
            helperValid = targetExists && matchesApp
            let sanitizedTarget = sanitizePath(rawLinkTarget, homeURL: home)
            if helperValid {
                checks.append(DoctorCheckItem(
                    id: "helper_cli_link",
                    category: "Helper CLI",
                    label: sanitizedLinkPath,
                    status: .pass,
                    detail: "Points to \(sanitizedTarget)"
                ))
            } else {
                checks.append(DoctorCheckItem(
                    id: "helper_cli_link",
                    category: "Helper CLI",
                    label: sanitizedLinkPath,
                    status: .fail,
                    detail: targetExists
                        ? "Points to \(sanitizedTarget) (expected \(sanitizePath(expectedCLI ?? "", homeURL: home)))"
                        : "Broken symlink -> \(sanitizedTarget)",
                    fixHint: "Relaunch Caron.app to refresh ~/.config/caron/bin/caron automatically."
                ))
            }
        } else if fm.isExecutableFile(atPath: linkURL.path) {
            helperValid = true
            checks.append(DoctorCheckItem(
                id: "helper_cli_link",
                category: "Helper CLI",
                label: sanitizedLinkPath,
                status: .warn,
                detail: "Regular executable file (not a symlink to Caron.app)",
                fixHint: "Remove ~/.config/caron/bin/caron and relaunch Caron.app if you want automatic symlink updates."
            ))
        } else {
            checks.append(DoctorCheckItem(
                id: "helper_cli_link",
                category: "Helper CLI",
                label: sanitizedLinkPath,
                status: .fail,
                detail: "Missing",
                fixHint: "Launch Caron.app once so it creates ~/.config/caron/bin/caron."
            ))
        }

        // 5. Preferences (lightweight read-only parse)
        let prefsURL = home.appendingPathComponent("Library/Application Support/Caron/preferences.json")
        let prefsData = try? Data(contentsOf: prefsURL)
        let prefs = prefsData.flatMap { try? JSONDecoder().decode(MinimalPreferences.self, from: $0) }
        let enabledTerminals = Set(prefs?.enabledTerminals ?? ["com.apple.Terminal", "com.googlecode.iterm2"])
        if prefs?.isEnabled == false {
            checks.append(DoctorCheckItem(
                id: "caron_enabled",
                category: "Runtime & Accessibility",
                label: "Autocomplete State",
                status: .warn,
                detail: "Paused in Preferences",
                fixHint: "Click the Caron menu bar icon and turn Enabled back ON."
            ))
        }

        // 6. Shells (zsh, bash, fish)
        let configDir = ShellIntegrationManager.defaultConfigDirectory(homeURL: home)
        let manifest = ShellIntegrationManager.loadManagedScriptsManifest(inDirectory: configDir)
        let loadedShellEnv = env["CARON_SHELL_LOADED"]?.lowercased()
        let currentShellName = env["SHELL"].map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() }

        var shellReports: [DoctorShellReport] = []
        var anyShellInstalled = false
        for shell in ShellKind.allCases {
            let detected = ShellIntegrationManager.detectShellInfo(for: shell)
            let scriptURL = ShellIntegrationManager.defaultInstalledScriptURL(for: shell, homeURL: home)
            let scriptExists = fm.fileExists(atPath: scriptURL.path)
            let installedData = scriptExists ? (try? Data(contentsOf: scriptURL)) : nil
            let installedVer = installedData.flatMap { ShellIntegrationManager.scriptVersion(in: $0) }
            let bundledURL = ShellIntegrationManager.bundledInitURL(for: shell)
            let bundledData = bundledURL.flatMap { try? Data(contentsOf: $0) }
            let bundledVer = bundledData.flatMap { ShellIntegrationManager.scriptVersion(in: $0) }

            var isUserModified = false
            if let installedData, let bundledData {
                let installedHash = ShellIntegrationManager.sha256Hex(of: installedData)
                let bundledHash = ShellIntegrationManager.sha256Hex(of: bundledData)
                if installedHash != bundledHash {
                    let recorded = manifest[shell.rawValue]?.sha256
                    let unmodified = (recorded != nil && recorded == installedHash)
                        || (recorded == nil && ShellIntegrationManager.knownLegacyScriptHashes.contains(installedHash))
                    isUserModified = !unmodified
                }
            }

            let configURL = ShellIntegrationManager.defaultConfigFileURL(for: shell, homeURL: home)
            let blockPresent = ShellIntegrationManager.isInstalled(shell: shell, homeURL: home)
            let isLoadedNow = (loadedShellEnv == shell.rawValue)
                || (shell == .zsh && env["CARON_ZSH_LOADED"] == "1")
                || (shell == .bash && env["CARON_BASH_LOADED"] == "1")
                || (shell == .fish && env["CARON_FISH_LOADED"] == "1")

            if scriptExists && blockPresent { anyShellInstalled = true }

            let report = DoctorShellReport(
                shell: shell.rawValue,
                detectedVersion: detected.version,
                supported: detected.isSupported,
                scriptInstalled: scriptExists,
                scriptVersion: installedVer,
                bundledVersion: bundledVer,
                scriptUserModified: isUserModified,
                configBlockPresent: blockPresent,
                configFile: sanitizePath(configURL.path, homeURL: home),
                loadedInCurrentShell: isLoadedNow
            )
            shellReports.append(report)

            let isActiveOrConfigured = blockPresent || scriptExists || currentShellName == shell.rawValue
            if isActiveOrConfigured {
                let verDesc = installedVer.map { "v\($0)" } ?? (scriptExists ? "pre-0.5.0" : "missing")
                let loadedNote = isLoadedNow ? ", loaded in current shell" : ""
                let modNote = isUserModified ? ", user-modified" : ""
                if !detected.isSupported {
                    checks.append(DoctorCheckItem(
                        id: "shell_\(shell.rawValue)",
                        category: "Shells",
                        label: shell.rawValue.capitalized,
                        status: .fail,
                        detail: detected.note ?? "Unsupported version",
                        fixHint: shell == .bash ? "Install Bash 5 with `brew install bash`." : "Upgrade \(shell.rawValue)."
                    ))
                } else if scriptExists && blockPresent {
                    let versionOutdated = (bundledVer != nil && installedVer != bundledVer)
                    let needsReload = (currentShellName == shell.rawValue && options.runningAppBundleURL == nil && !isLoadedNow)
                    let status: DoctorCheckStatus = (versionOutdated || isUserModified || needsReload) ? .warn : .pass
                    var fix: String? = nil
                    if isUserModified {
                        fix = "Local edits detected in ~/.config/caron/init.\(shell.rawValue). Relaunch Caron.app to back up & update, or keep your edits."
                    } else if versionOutdated {
                        fix = "Relaunch Caron.app (or run `caron install --shell \(shell.rawValue)`) to update init.\(shell.rawValue) to v\(bundledVer ?? options.cliVersion)."
                    } else if needsReload {
                        fix = "Open a new terminal tab or run `source \(sanitizePath(configURL.path, homeURL: home))`."
                    }
                    checks.append(DoctorCheckItem(
                        id: "shell_\(shell.rawValue)",
                        category: "Shells",
                        label: "\(shell.rawValue.capitalized) (\(detected.version ?? "installed"))",
                        status: status,
                        detail: "script \(verDesc), config block present in \(sanitizePath(configURL.path, homeURL: home))\(loadedNote)\(modNote)",
                        fixHint: fix
                    ))
                } else if blockPresent && !scriptExists {
                    checks.append(DoctorCheckItem(
                        id: "shell_\(shell.rawValue)",
                        category: "Shells",
                        label: "\(shell.rawValue.capitalized) (\(detected.version ?? "installed"))",
                        status: .fail,
                        detail: "Config block present, but ~/.config/caron/init.\(shell.rawValue) is missing",
                        fixHint: "Run `caron install --shell \(shell.rawValue)` (or use Setup Assistant)."
                    ))
                } else {
                    checks.append(DoctorCheckItem(
                        id: "shell_\(shell.rawValue)",
                        category: "Shells",
                        label: "\(shell.rawValue.capitalized) (\(detected.version ?? "installed"))",
                        status: .fail,
                        detail: "Not configured in \(sanitizePath(configURL.path, homeURL: home))",
                        fixHint: "Run `caron install --shell \(shell.rawValue)` or open Caron → Setup Assistant."
                    ))
                }
            } else {
                let infoText = detected.binaryPath == nil
                    ? "Not installed"
                    : "Detected \(detected.version ?? "") (not configured)"
                checks.append(DoctorCheckItem(
                    id: "shell_\(shell.rawValue)",
                    category: "Shells",
                    label: shell.rawValue.capitalized,
                    status: .info,
                    detail: infoText
                ))
            }
        }
        if !anyShellInstalled {
            checks.append(DoctorCheckItem(
                id: "shells_any",
                category: "Shells",
                label: "Active Shell Hooks",
                status: .fail,
                detail: "No shell hooks installed",
                fixHint: "Open Caron → Setup Assistant or run `caron install`."
            ))
        }

        // 7. Current Terminal (`TERM_PROGRAM`) & DSR check
        let termProgram = env["TERM_PROGRAM"]
        let mappedBundleID = mapTermProgramToBundleID(termProgram: termProgram, environment: env)
        let usesDSR = mappedBundleID.map { dsrTerminalBundleIDs.contains($0) } ?? false
        let termEnabled = mappedBundleID.map { enabledTerminals.contains($0) }
        var dsrWorked: Bool? = nil

        if let mappedBundleID {
            let enabled = enabledTerminals.contains(mappedBundleID)
            let display = termProgram ?? mappedBundleID
            checks.append(DoctorCheckItem(
                id: "current_terminal",
                category: "Current Terminal",
                label: "Terminal (\(display))",
                status: enabled ? .pass : .fail,
                detail: enabled ? "Enabled in Preferences (\(mappedBundleID))" : "Disabled in Preferences (\(mappedBundleID))",
                fixHint: enabled ? nil : "Open Caron → Preferences → Terminals and enable \(display)."
            ))

            if usesDSR {
                if let probe = options.probeDSR {
                    dsrWorked = probe()
                    if dsrWorked == true {
                        checks.append(DoctorCheckItem(
                            id: "terminal_dsr",
                            category: "Current Terminal",
                            label: "Cursor DSR (\\e[6n])",
                            status: .pass,
                            detail: "Terminal responded cleanly"
                        ))
                    } else if dsrWorked == false {
                        checks.append(DoctorCheckItem(
                            id: "terminal_dsr",
                            category: "Current Terminal",
                            label: "Cursor DSR (\\e[6n])",
                            status: .warn,
                            detail: "No DSR reply within timeout",
                            fixHint: "Run `caron doctor` directly inside an interactive terminal tab (not redirected/piped)."
                        ))
                    }
                } else {
                    checks.append(DoctorCheckItem(
                        id: "terminal_dsr",
                        category: "Current Terminal",
                        label: "Cursor DSR (\\e[6n])",
                        status: .info,
                        detail: "Skipped outside interactive TTY (run `caron doctor` in terminal to probe)"
                    ))
                }
            }
        } else if let termProgram, !termProgram.isEmpty {
            checks.append(DoctorCheckItem(
                id: "current_terminal",
                category: "Current Terminal",
                label: "Terminal (\(termProgram))",
                status: .warn,
                detail: "Unrecognized terminal — Caron supports Terminal.app, iTerm2, and experimental Ghostty/WezTerm/VS Code",
                fixHint: "Try Terminal.app or iTerm2, or open a Terminal Support Request on GitHub."
            ))
        } else {
            checks.append(DoctorCheckItem(
                id: "current_terminal",
                category: "Current Terminal",
                label: "Terminal",
                status: .info,
                detail: "TERM_PROGRAM not set (run `caron doctor` inside your terminal for terminal & DSR checks)"
            ))
        }

        let terminalReport = DoctorTerminalReport(
            termProgram: termProgram,
            bundleID: mappedBundleID,
            recognized: mappedBundleID != nil,
            enabledInPreferences: termEnabled,
            usesDSR: usesDSR,
            dsrWorked: dsrWorked
        )

        // 8. VS Code status & settings conflict
        let vscodeInstalled = fm.fileExists(atPath: "/Applications/Visual Studio Code.app")
            || fm.fileExists(atPath: home.appendingPathComponent("Applications/Visual Studio Code.app").path)
        let vscodeEnabled = enabledTerminals.contains("com.microsoft.VSCode")
        let vscodeSettings = VSCodeConfigInspector.inspect(
            settingsURL: VSCodeConfigInspector.defaultSettingsURL(homeURL: home)
        )
        let vscodeReport = DoctorVSCodeReport(
            installed: vscodeInstalled,
            enabledInPreferences: vscodeEnabled,
            settingsFileExists: vscodeSettings.settingsFileExists,
            hasSuggestConflict: vscodeSettings.hasDoublePopupConflict
        )

        if !vscodeInstalled {
            checks.append(DoctorCheckItem(
                id: "vscode",
                category: "VS Code",
                label: "Visual Studio Code",
                status: .info,
                detail: "Not installed"
            ))
        } else if !vscodeEnabled {
            checks.append(DoctorCheckItem(
                id: "vscode",
                category: "VS Code",
                label: "Visual Studio Code",
                status: .info,
                detail: "Installed, disabled in Preferences (opt-in experimental)"
            ))
        } else if vscodeSettings.hasDoublePopupConflict {
            checks.append(DoctorCheckItem(
                id: "vscode",
                category: "VS Code",
                label: "Visual Studio Code",
                status: .warn,
                detail: "Installed & enabled, but VS Code's built-in terminal.integrated.suggest.enabled is ON",
                fixHint: "Add `\"terminal.integrated.suggest.enabled\": false` to VS Code User Settings (JSON) to prevent duplicate popups."
            ))
        } else {
            checks.append(DoctorCheckItem(
                id: "vscode",
                category: "VS Code",
                label: "Visual Studio Code",
                status: .pass,
                detail: "Installed, enabled, and built-in terminal suggestions disabled"
            ))
        }

        // 9. Sparkle Auto-Updates status (never exposes public/private keys or unrelated URLs)
        let bundlePlist = resolvedAppURL.flatMap { readBundleInfoPlist(appURL: $0) }
        let updatesReport = inspectUpdatesStatus(
            bundlePlist: bundlePlist,
            automaticChecksEnabled: prefs?.automaticallyChecksForUpdates ?? false,
            overrideLastCheckDate: options.lastUpdateCheckDate,
            homeURL: home
        )
        let autoLabel = updatesReport.automaticChecksEnabled ? "on" : "off"
        let lastCheckLabel = updatesReport.lastCheckDate ?? "never"
        if updatesReport.configured {
            let feedSuffix = updatesReport.feedURL.map { ", feed: \($0)" } ?? ""
            checks.append(DoctorCheckItem(
                id: "updates",
                category: "Updates",
                label: "Updates",
                status: .pass,
                detail: "Configured (automatic checks: \(autoLabel), last check: \(lastCheckLabel)\(feedSuffix))"
            ))
        } else {
            checks.append(DoctorCheckItem(
                id: "updates",
                category: "Updates",
                label: "Updates",
                status: .warn,
                detail: "Not configured (automatic checks: \(autoLabel), last check: \(lastCheckLabel))",
                fixHint: "Official 1.0+ releases include a signed Sparkle update key. For local builds, set packaging/sparkle/public-ed-key.txt."
            ))
        }

        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let macosVer = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif

        return DoctorReport(
            schemaVersion: 1,
            macosVersion: macosVer,
            architecture: arch,
            appVersion: appVersion,
            cliVersion: options.cliVersion,
            appPath: sanitizedAppPath,
            signature: signature,
            accessibilityTrusted: axTrusted,
            daemonRunning: ping.responded,
            socketPath: sanitizedSocket,
            socketPingMs: ping.latencyMs,
            helperLinkPath: sanitizedLinkPath,
            helperLinkTarget: rawLinkTarget.map { sanitizePath($0, homeURL: home) },
            helperLinkValid: helperValid,
            shells: shellReports,
            currentTerminal: terminalReport,
            vscode: vscodeReport,
            updates: updatesReport,
            checks: checks
        )
    }

    // MARK: - Privacy Sanitizer

    /// Replaces the user's home directory, `/Users/<username>`, and private `$TMPDIR` prefixes
    /// so diagnostic output can be safely pasted into public GitHub issues.
    public static func sanitizePath(_ path: String, homeURL: URL = ShellIntegrationManager.resolveHomeDirectory()) -> String {
        var result = path
        let realHome = FileManager.default.homeDirectoryForCurrentUser.path
        let resolvedHome = homeURL.path

        for candidate in [resolvedHome, realHome] where !candidate.isEmpty && candidate != "/" {
            if result == candidate {
                result = "~"
            } else if result.hasPrefix(candidate + "/") {
                result = "~" + result.dropFirst(candidate.count)
            } else if result.contains(candidate + "/") {
                result = result.replacingOccurrences(of: candidate + "/", with: "~/")
            }
        }

        let tmpDir = NSTemporaryDirectory()
        if !tmpDir.isEmpty && result.hasPrefix(tmpDir) {
            result = "$TMPDIR/" + result.dropFirst(tmpDir.count)
        }

        // Scrub any remaining `/Users/<name>` segments (e.g. symlink targets from another user path).
        if let regex = try? NSRegularExpression(pattern: #"/Users/[^/\s"']+"#) {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "~")
        }

        return result
    }

    // MARK: - Helpers

    public static func mapTermProgramToBundleID(
        termProgram: String?,
        environment: [String: String] = [:]
    ) -> String? {
        if let tp = termProgram?.lowercased() {
            switch tp {
            case "apple_terminal": return "com.apple.Terminal"
            case "iterm.app": return "com.googlecode.iterm2"
            case "ghostty": return "com.mitchellh.ghostty"
            case "wezterm": return "com.github.wez.wezterm"
            case "vscode": return "com.microsoft.VSCode"
            default: break
            }
        }
        if environment["GHOSTTY_RESOURCES_DIR"] != nil { return "com.mitchellh.ghostty" }
        if environment["WEZTERM_PANE"] != nil { return "com.github.wez.wezterm" }
        if environment["VSCODE_INJECTION"] != nil { return "com.microsoft.VSCode" }
        return nil
    }

    private struct DaemonPingResult {
        let responded: Bool
        let latencyMs: Double?
        let appVersion: String?
        let accessibilityTrusted: Bool?
        let appBundlePath: String?
    }

    private static func pingDaemon(socketPath: String, timeoutMs: Int32) -> DaemonPingResult {
        guard FileManager.default.fileExists(atPath: socketPath) else {
            return DaemonPingResult(responded: false, latencyMs: nil, appVersion: nil, accessibilityTrusted: nil, appBundlePath: nil)
        }
        let client = IPCClient()
        defer { client.close() }
        let start = CFAbsoluteTimeGetCurrent()
        do {
            try client.connect(to: socketPath, timeoutMs: timeoutMs)
            let hello = HelloMessage(
                sessionId: "doctor-\(getpid())",
                shell: "doctor",
                shellVersion: CaronBuildInfo.version,
                pid: getpid(),
                tty: "/dev/null"
            )
            try client.send(.hello(hello), timeoutMs: timeoutMs)
            if case .helloAck(let ack) = try client.receive(timeoutMs: timeoutMs) {
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                return DaemonPingResult(
                    responded: true,
                    latencyMs: elapsedMs,
                    appVersion: ack.appVersion,
                    accessibilityTrusted: ack.accessibilityTrusted,
                    appBundlePath: ack.appBundlePath
                )
            }
        } catch {
            // Unreachable or timed out
        }
        return DaemonPingResult(responded: false, latencyMs: nil, appVersion: nil, accessibilityTrusted: nil, appBundlePath: nil)
    }

    private static func locateAppBundle(
        runningAppBundleURL: URL?,
        ackBundlePath: String?,
        cliPath: String?,
        homeURL: URL
    ) -> URL? {
        let fm = FileManager.default
        if let running = runningAppBundleURL, running.pathExtension == "app", fm.fileExists(atPath: running.path) {
            return running
        }
        if let ackPath = ackBundlePath, ackPath.hasSuffix(".app"), fm.fileExists(atPath: ackPath) {
            return URL(fileURLWithPath: ackPath)
        }
        // Check enclosing `.app` of current CLI binary (`/path/to/Caron.app/Contents/MacOS/caron`)
        if let cliPath {
            let resolved = URL(fileURLWithPath: cliPath).resolvingSymlinksInPath()
            let candidate = resolved
                .deletingLastPathComponent() // MacOS
                .deletingLastPathComponent() // Contents
                .deletingLastPathComponent() // Caron.app
            if candidate.pathExtension == "app" && fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        // Check symlink `~/.config/caron/bin/caron`
        let linkURL = ShellIntegrationManager.stableCLILinkURL(homeURL: homeURL)
        if let dest = try? fm.destinationOfSymbolicLink(atPath: linkURL.path) {
            let candidate = URL(fileURLWithPath: dest)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
            if candidate.pathExtension == "app" && fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        for fallback in [
            "/Applications/Caron.app",
            homeURL.appendingPathComponent("Applications/Caron.app").path,
        ] {
            if fm.fileExists(atPath: fallback) {
                return URL(fileURLWithPath: fallback)
            }
        }
        return nil
    }

    private static func readBundleInfoPlist(appURL: URL) -> [String: Any]? {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else {
            return nil
        }
        return dict
    }

    private static func readBundleShortVersion(appURL: URL) -> String? {
        readBundleInfoPlist(appURL: appURL)?["CFBundleShortVersionString"] as? String
    }

    private static func inspectUpdatesStatus(
        bundlePlist: [String: Any]?,
        automaticChecksEnabled: Bool,
        overrideLastCheckDate: Date?,
        homeURL: URL
    ) -> DoctorUpdatesReport {
        // Only expose a valid HTTPS appcast URL — never any test/local URL or key string.
        var feedURL: String? = nil
        if let rawFeed = (bundlePlist?["SUFeedURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = URL(string: rawFeed),
           parsed.scheme == "https"
        {
            feedURL = parsed.absoluteString
        }

        // Validate Ed25519 public key length (32 bytes) without ever storing or printing the key.
        var hasValidKey = false
        if let rawKey = (bundlePlist?["SUPublicEDKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let keyData = Data(base64Encoded: rawKey),
           keyData.count == 32
        {
            hasValidKey = true
        }

        let configured = (feedURL != nil && hasValidKey)

        // Read Sparkle's last check timestamp (`SULastCheckTime`) from override or user plist.
        let lastDate: Date?
        if let overrideLastCheckDate {
            lastDate = overrideLastCheckDate
        } else {
            let defaultsPlist = homeURL.appendingPathComponent("Library/Preferences/dev.caron.app.plist")
            if let data = try? Data(contentsOf: defaultsPlist),
               let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let stored = dict["SULastCheckTime"] as? Date
            {
                lastDate = stored
            } else {
                lastDate = nil
            }
        }

        let formattedDate: String?
        if let lastDate {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            formattedDate = iso.string(from: lastDate)
        } else {
            formattedDate = nil
        }

        return DoctorUpdatesReport(
            configured: configured,
            automaticChecksEnabled: automaticChecksEnabled,
            feedURL: feedURL,
            lastCheckDate: formattedDate
        )
    }
}
