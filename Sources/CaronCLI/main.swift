import ApplicationServices
import Foundation
import IPC
import ShellIntegration

@main
struct CaronCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printUsage()
            exit(0)
        }

        switch command {
        case "install":
            let autoYes = args.contains("--yes") || args.contains("-y")
            runInstall(autoYes: autoYes)
        case "uninstall":
            runUninstall()
        case "status", "doctor":
            runStatus()
        case "init-path":
            runInitPath()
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
          caron install [--yes]   Back up ~/.zshrc, show the line to add, confirm, and install Zsh hook
          caron uninstall         Remove Caron from ~/.zshrc (with backup) and delete ~/.config/caron/init.zsh
          caron status            Check app connection, socket path, Accessibility permission, and Zsh hook
          caron init-path         Print path to init.zsh for manual sourcing
        """)
    }

    private static func runInstall(autoYes: Bool) {
        let plan = ShellIntegrationManager.makeZshInstallPlan()

        print("Caron Zsh Integration Installer")
        print("-------------------------------")
        print("Target shell config : \(plan.zshrcURL.path)")
        print("Init script path    : \(plan.installedScriptURL.path)")
        print("")
        if plan.alreadyInstalled {
            print("Caron is already configured in \(plan.zshrcURL.path).")
            print("Proceeding will back up ~/.zshrc and update the managed Caron block and init.zsh script:")
        } else {
            print("The following block will be appended to the end of \(plan.zshrcURL.path)")
            print("(preserving all existing completions such as ng completion, compinit, fzf, etc.):")
        }
        print("")
        print(plan.snippetToAdd)
        print("")

        if !autoYes {
            print("A timestamped backup of ~/.zshrc will be created first.")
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
            let result = try ShellIntegrationManager.installZsh(plan: plan)
            if let backup = result.backupURL {
                print("Backup created : \(backup.path)")
            }
            print("Installed hook : \(result.installedScriptURL.path)")
            print("Updated config : \(plan.zshrcURL.path)")
            print("")
            print("Restart your terminal or run:")
            print("  source ~/.zshrc")
            print("")
            print("To undo everything later, run:")
            print("  caron uninstall")
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func runUninstall() {
        do {
            let result = try ShellIntegrationManager.uninstallZsh()
            if let backup = result.backupURL {
                print("Backup created : \(backup.path)")
            }
            if result.removedBlockFromZshrc {
                print("Removed Caron block from ~/.zshrc")
            } else {
                print("No Caron block found in ~/.zshrc")
            }
            if result.removedScriptFile {
                print("Removed ~/.config/caron/init.zsh")
            }
            print("Caron shell integration uninstalled. Open a new terminal tab to complete cleanup.")
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func runStatus() {
        let socketPath = SocketPath.resolve()
        let zshInstalled = ShellIntegrationManager.isInstalled()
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
        print("Zsh integration  : \(zshInstalled ? "Installed in ~/.zshrc" : "Not installed (run `caron install`)")")
        print("Accessibility    : \(axTrusted ? "Granted (for this binary)" : "Check Caron.app in System Settings -> Privacy & Security -> Accessibility")")
    }

    private static func runInitPath() {
        let installed = ShellIntegrationManager.defaultInstalledZshScriptURL()
        if FileManager.default.fileExists(atPath: installed.path) {
            print(installed.path)
        } else if let bundled = ShellIntegrationManager.bundledZshInitURL() {
            print(bundled.path)
        } else {
            fputs("Could not locate init.zsh\n", stderr)
            exit(1)
        }
    }
}
