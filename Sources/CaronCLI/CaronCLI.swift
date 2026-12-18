import ApplicationServices
import Foundation
import IPC
import Parser
import ShellIntegration

@main
struct CaronCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            exit(0)
        }

        // Fast-path non-GUI helpers (avoid touching Accessibility / GUI APIs).
        switch command {
        case "ipc":
            exit(CLIIPCHelpers.runOneShotIPC(args: Array(args.dropFirst())))
        case "bridge":
            exit(CLIIPCHelpers.runBridge(args: Array(args.dropFirst())))
        case "dsr":
            exit(CLIIPCHelpers.runDSR(args: Array(args.dropFirst())))
        case "install":
            runInstall(args: Array(args.dropFirst()))
        case "uninstall":
            runUninstall(args: Array(args.dropFirst()))
        case "doctor":
            runDoctor(args: Array(args.dropFirst()))
        case "status":
            runStatus()
        case "init-path":
            runInitPath(args: Array(args.dropFirst()))
        case "-v", "--version", "version":
            print("caron \(CaronBuildInfo.version)")
        case "-h", "--help", "help":
            printUsage()
        default:
            fputs("Unknown command: \(command)\n\n", stderr)
            printUsage()
            exit(1)
        }
    }

    private static func printUsage() {
        print("""
        Caron CLI — Native macOS terminal autocomplete (MIT License, 100% local)

        Usage:
          caron install [--shell zsh|bash|fish] [--rc-file PATH] [--yes]
              Back up shell config, preview the exact lines to add, confirm, and install hook.
          caron uninstall [--shell zsh|bash|fish|all]
              Remove Caron from shell config(s) (with backup) and delete ~/.config/caron/init.*.
          caron doctor [--json]
              Run privacy-scrubbed diagnostics (app, signature, Accessibility, socket, shells, terminal, VS Code).
          caron status
              Quick summary of app connection, socket path, and installed shell hooks.
          caron init-path [--shell zsh|bash|fish]
              Print path to init.<shell> for manual sourcing.
          caron --version
              Print CLI version.

        Internal shell helpers (invoked automatically by init scripts):
          caron ipc [--socket PATH] [--send-only | --wait] [--timeout-ms N] [--seq N] [--payload JSON]
          caron bridge --in FIFO_IN --out FIFO_OUT [--socket PATH] [--timeout-ms N] [--parent PID] [--unlink]
          caron dsr [--timeout-ms N]
        """)
    }

    // MARK: - Argument Parsing

    private static func parseShellArg(from args: [String], defaultFromEnv: Bool = true) -> ShellKind? {
        for i in 0..<args.count {
            if args[i] == "--shell" || args[i] == "-s", i + 1 < args.count {
                let raw = args[i + 1].lowercased()
                if raw == "all" { return nil }
                guard let kind = ShellKind(rawValue: raw) else {
                    fputs("Unsupported shell '\(raw)'. Expected one of: zsh, bash, fish.\n", stderr)
                    exit(1)
                }
                return kind
            }
        }
        guard defaultFromEnv else { return nil }
        let envShell = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
            .lastPathComponent
            .lowercased()
        return ShellKind(rawValue: envShell) ?? .zsh
    }

    private static func parseOption(_ flag: String, from args: [String]) -> String? {
        for i in 0..<args.count where args[i] == flag && i + 1 < args.count {
            return args[i + 1]
        }
        return nil
    }

    private static func resolvedCurrentCLIPath() -> String? {
        let arg0 = CommandLine.arguments.first ?? ""
        if arg0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: arg0) {
            return arg0
        }
        let cwd = FileManager.default.currentDirectoryPath
        let abs = URL(fileURLWithPath: arg0, relativeTo: URL(fileURLWithPath: cwd)).standardizedFileURL.path
        return FileManager.default.isExecutableFile(atPath: abs) ? abs : nil
    }

    private static func expandUserPath(_ path: String) -> URL {
        if path == "~" {
            return ShellIntegrationManager.resolveHomeDirectory()
        }
        if path.hasPrefix("~/") {
            return ShellIntegrationManager.resolveHomeDirectory().appendingPathComponent(String(path.dropFirst(2)))
        }
        return URL(fileURLWithPath: path)
    }

    // MARK: - Install / Uninstall / Status

    private static func runInstall(args: [String]) {
        let autoYes = args.contains("--yes") || args.contains("-y")
        let shell = parseShellArg(from: args, defaultFromEnv: true) ?? .zsh
        let customRC = parseOption("--rc-file", from: args).map { expandUserPath($0) }

        let detected = ShellIntegrationManager.detectShellInfo(for: shell)
        let cliPath = (shell == .zsh) ? nil : resolvedCurrentCLIPath()
        let plan = ShellIntegrationManager.makeInstallPlan(
            for: shell,
            configFileURL: customRC,
            cliBinaryPath: cliPath
        )

        print("Caron \(shell.rawValue.capitalized) Integration Installer")
        print(String(repeating: "-", count: 32))
        print("Target shell config : \(plan.configFileURL.path)")
        print("Init script path    : \(plan.installedScriptURL.path)")
        if let ver = detected.version, let bin = detected.binaryPath {
            print("Detected \(shell.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)): \(ver) (\(bin))")
        }
        if let note = detected.note {
            print("Note                : \(note)")
        }
        if shell == .bash && !detected.isSupported {
            print("")
            print("WARNING: Caron requires Bash >= 4.3 (macOS /bin/bash 3.2 is not supported).")
            print("Install Bash 5 via Homebrew: `brew install bash`")
        }
        if shell == .bash && plan.configFileURL.lastPathComponent == ".bashrc" {
            let bashProfile = ShellIntegrationManager.resolveHomeDirectory().appendingPathComponent(".bash_profile")
            if let profileContent = try? String(contentsOf: bashProfile, encoding: .utf8),
               !profileContent.contains(".bashrc")
            {
                print("Note                : macOS login shells read ~/.bash_profile. Ensure it sources ~/.bashrc (or pass --rc-file ~/.bash_profile).")
            }
        }
        print("")

        if plan.alreadyInstalled {
            print("Caron is already configured in \(plan.configFileURL.path).")
            print("Proceeding will back up the config file and update the managed Caron block and init.\(shell.rawValue):")
        } else {
            print("The following block will be appended to the end of \(plan.configFileURL.path)")
            print("(preserving existing completions, starship, bash-preexec, fzf, ~/.inputrc, etc.):")
        }
        print("")
        print(plan.snippetToAdd)
        print("")

        if !autoYes {
            print("A timestamped backup of \(plan.configFileURL.lastPathComponent) will be created first.")
            print("Proceed with installation? [y/N]: ", terminator: "")
            fflush(stdout)
            guard let answer = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  answer == "y" || answer == "yes"
            else {
                print("Installation cancelled. No files were modified.")
                exit(0)
            }
        }

        do {
            let result = try ShellIntegrationManager.install(plan: plan)
            if let backup = result.backupURL {
                print("Backup created : \(backup.path)")
            }
            print("Installed hook : \(result.installedScriptURL.path)")
            print("Updated config : \(plan.configFileURL.path)")
            print("")
            print("Restart your terminal or run:")
            print("  source \(plan.configFileURL.path)")
            print("")
            print("To undo everything later, run:")
            print("  caron uninstall --shell \(shell.rawValue)")
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func runUninstall(args: [String]) {
        let requestedShell = parseShellArg(from: args, defaultFromEnv: false)
        let customRC = parseOption("--rc-file", from: args).map { expandUserPath($0) }
        let shellsToRemove: [ShellKind] = requestedShell.map { [$0] } ?? ShellKind.allCases

        var anyRemoved = false
        for shell in shellsToRemove {
            do {
                let result = try ShellIntegrationManager.uninstall(
                    shell: shell,
                    configFileURL: requestedShell != nil ? customRC : nil
                )
                if let backup = result.backupURL {
                    print("[\(shell.rawValue)] Backup created : \(backup.path)")
                }
                if result.removedBlockFromConfig {
                    print("[\(shell.rawValue)] Removed Caron block from shell config")
                    anyRemoved = true
                }
                if result.removedScriptFile {
                    print("[\(shell.rawValue)] Removed ~/.config/caron/init.\(shell.rawValue)")
                    anyRemoved = true
                }
            } catch {
                fputs("[\(shell.rawValue)] Error: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        if anyRemoved {
            print("Caron shell integration uninstalled. Open a new terminal tab to complete cleanup.")
        } else {
            print("No Caron shell integration blocks were found.")
        }
    }

    private static func runDoctor(args: [String]) {
        let jsonOutput = args.contains("--json")
        let isInteractiveTTY = (isatty(STDIN_FILENO) != 0 && isatty(STDOUT_FILENO) != 0)
        let probe: (@Sendable () -> Bool?)?
        if isInteractiveTTY {
            probe = {
                let res = CLIIPCHelpers.probeDSR(timeoutMs: 120)
                if res.status == 2 { return nil }
                return res.parsed != nil
            }
        } else {
            probe = nil
        }

        let options = DoctorOptions(
            currentCLIPath: resolvedCurrentCLIPath(),
            probeDSR: probe
        )
        let report = CaronDoctor.collect(options: options)
        if jsonOutput {
            do {
                print(try report.formattedJSON())
            } catch {
                fputs("Failed to encode diagnostics JSON: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        } else {
            print(report.formattedText())
        }
    }

    private static func runStatus() {
        let socketPath = SocketPath.resolve()
        let axTrusted = AXIsProcessTrusted()

        var appStatus = "Not running"
        if FileManager.default.fileExists(atPath: socketPath) {
            let client = IPCClient()
            do {
                try client.connect(to: socketPath, timeoutMs: 150)
                let hello = HelloMessage(
                    sessionId: "cli-status-\(getpid())",
                    shell: "cli",
                    shellVersion: "1",
                    pid: getpid(),
                    tty: "/dev/null"
                )
                try client.send(.hello(hello), timeoutMs: 150)
                if case .helloAck(let ack) = try client.receive(timeoutMs: 250) {
                    appStatus = "Running (v\(ack.appVersion))"
                }
                client.close()
            } catch {
                appStatus = "Socket present but unreachable"
            }
        }

        print("Caron Status")
        print("------------")
        print("App daemon       : \(appStatus)")
        print("IPC socket       : \(socketPath) (\(socketPath.utf8.count)/104 bytes)")
        print("Accessibility    : \(axTrusted ? "Granted (for this binary)" : "Check Caron.app in System Settings -> Privacy & Security -> Accessibility")")
        for shell in ShellKind.allCases {
            let installed = ShellIntegrationManager.isInstalled(shell: shell)
            let info = ShellIntegrationManager.detectShellInfo(for: shell)
            let verPart = info.version.map { " (\($0))" } ?? ""
            let label = shell.rawValue.capitalized.padding(toLength: 16, withPad: " ", startingAt: 0)
            let state = installed
                ? "Installed"
                : "Not installed (`caron install --shell \(shell.rawValue)`)"
            print("\(label) : \(state)\(verPart)")
        }
    }

    private static func runInitPath(args: [String]) {
        let shell = parseShellArg(from: args, defaultFromEnv: true) ?? .zsh
        let installed = ShellIntegrationManager.defaultInstalledScriptURL(for: shell)
        if FileManager.default.fileExists(atPath: installed.path) {
            print(installed.path)
        } else if let bundled = ShellIntegrationManager.bundledInitURL(for: shell) {
            print(bundled.path)
        } else {
            fputs("Could not locate init.\(shell.rawValue)\n", stderr)
            exit(1)
        }
    }
}
