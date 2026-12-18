import AppKit
import IPC
import Overlay
import Parser
import Preferences
import ShellIntegration
import SwiftUI
import Themes

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var coordinator: AppCoordinator?
    private let launchAtLogin = LaunchAtLoginManager()
    private let liveTestMonitor = SetupLiveTestMonitor()
    private var setupAssistantWindow: NSWindow?
    private var preferencesWindow: NSWindow?
    private var statusTitleItem: NSMenuItem?
    private var toggleEnabledItem: NSMenuItem?
    private var themeSubmenu: NSMenu?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Run as a menu bar utility (no Dock icon).
        NSApp.setActivationPolicy(.accessory)

        let coordinator = AppCoordinator()
        coordinator.onLiveSuggestionPresented = { [weak self] shell, command, count in
            self?.liveTestMonitor.recordSuggestionShown(shell: shell, command: command, suggestionCount: count)
        }
        self.coordinator = coordinator

        setupStatusItem()

        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            ShellIntegrationManager.linkHelperCLI(executableDirectory: exeDir)
        }
        syncManagedShellScriptsOnLaunch()

        do {
            try coordinator.start()
        } catch IPCProtocolError.serverAlreadyRunning {
            let alert = NSAlert()
            alert.messageText = "Caron is already running"
            alert.informativeText = "Another Caron instance is already listening on the local socket."
            alert.runModal()
            NSApp.terminate(nil)
            return
        } catch {
            let alert = NSAlert()
            alert.messageText = "Caron failed to start"
            alert.informativeText = "Could not open local IPC socket: \(error.localizedDescription)"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        let isTrusted = CursorLocator.isAccessibilityTrusted()
        if isTrusted, let cdHash = CodeSignatureInspector.inspectCurrentBundle().cdHashHex,
           coordinator.preferencesStore.preferences.lastTrustedSignatureHash != cdHash
        {
            coordinator.preferencesStore.preferences.lastTrustedSignatureHash = cdHash
        }

        let anyShellInstalled = ShellKind.allCases.contains { ShellIntegrationManager.isInstalled(shell: $0) }
        let needsFirstRunSetup = !isTrusted
            || (!coordinator.preferencesStore.preferences.hasCompletedSetupAssistant && !anyShellInstalled)
        if needsFirstRunSetup {
            showSetupAssistantWindow()
        } else if UpdateConsentPolicy.shouldShowOneTimeUpgradePrompt(
            preferences: coordinator.preferencesStore.preferences,
            isUpdaterConfigured: coordinator.updateController.availabilityInfo.isConfigured,
            didOpenSetupAssistant: false
        ) {
            DispatchQueue.main.async { [weak self] in
                self?.promptOneTimeUpdateConsent()
            }
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
    }

    private func syncManagedShellScriptsOnLaunch() {
        let outcomes = (try? ShellIntegrationManager.syncInstalledScripts()) ?? []
        let modified: [(shell: ShellKind, url: URL, installedVer: String?, bundledVer: String?)] = outcomes.compactMap {
            if case .userModified(let shell, let url, let iv, let bv) = $0 {
                return (shell, url, iv, bv)
            }
            return nil
        }
        guard !modified.isEmpty else { return }

        let home = ShellIntegrationManager.resolveHomeDirectory().path
        let fileList = modified.map { item -> String in
            let prettyPath = item.url.path.hasPrefix(home)
                ? "~" + item.url.path.dropFirst(home.count)
                : item.url.path
            return "• \(prettyPath) (bundled: \(item.bundledVer ?? AppCoordinator.appVersion))"
        }.joined(separator: "\n")

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Manual Edits Detected in Caron Shell Script"
        alert.informativeText = """
        Caron has a newer shell integration script available, but local changes were detected in:

        \(fileList)

        Caron did not overwrite your changes. You can keep your edited file or back it up and update to the bundled version.
        """
        alert.addButton(withTitle: "Keep My Edited Script")
        alert.addButton(withTitle: "Back Up & Update")

        if alert.runModal() == .alertSecondButtonReturn {
            _ = try? ShellIntegrationManager.syncInstalledScripts(
                shells: modified.map(\.shell),
                forceOverwriteModified: true
            )
        }
    }

    private func promptOneTimeUpdateConsent() {
        guard let coordinator else { return }
        guard UpdateConsentPolicy.shouldShowOneTimeUpgradePrompt(
            preferences: coordinator.preferencesStore.preferences,
            isUpdaterConfigured: coordinator.updateController.availabilityInfo.isConfigured,
            didOpenSetupAssistant: setupAssistantWindow != nil
        ) else {
            return
        }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Check for updates automatically?"
        alert.informativeText = """
        Caron can periodically check GitHub for new signed releases. Only the request for the release list (appcast.xml) is sent — no data about your Mac, terminal, or commands is ever shared.

        You can always check manually from the menu bar ("Check for Updates…") or change this setting in Preferences → General.
        """
        let enableButton = alert.addButton(withTitle: "Check Automatically")
        let keepOffButton = alert.addButton(withTitle: "Keep Off")
        // Clear keyEquivalent on both buttons so neither choice is pre-selected.
        enableButton.keyEquivalent = ""
        keepOffButton.keyEquivalent = ""

        let response = alert.runModal()
        coordinator.preferencesStore.preferences.hasAnsweredUpdateConsent = true
        coordinator.preferencesStore.preferences.automaticallyChecksForUpdates = (response == .alertFirstButtonReturn)
        coordinator.applyPreferencesToManagers()
    }

    // MARK: - Menu Bar UI

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = Self.makeMenuBarIcon()
            button.toolTip = "Caron — Terminal Autocomplete"
        }

        let menu = NSMenu()

        let statusLine = NSMenuItem(title: statusSummaryText(), action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        self.statusTitleItem = statusLine

        menu.addItem(.separator())

        let toggle = NSMenuItem(title: "Enabled", action: #selector(toggleEnabled), keyEquivalent: "")
        toggle.target = self
        toggle.state = (coordinator?.preferencesStore.preferences.isEnabled ?? true) ? .on : .off
        menu.addItem(toggle)
        self.toggleEnabledItem = toggle

        // Theme submenu (repopulated on open so user-created custom themes appear immediately)
        let themeItem = NSMenuItem(title: "Theme", action: nil, keyEquivalent: "")
        let themeMenu = NSMenu()
        themeMenu.delegate = self
        themeItem.submenu = themeMenu
        self.themeSubmenu = themeMenu
        rebuildThemeSubmenu()
        menu.addItem(themeItem)

        let preferencesItem = NSMenuItem(title: "Preferences…", action: #selector(openPreferences), keyEquivalent: ",")
        preferencesItem.target = self
        menu.addItem(preferencesItem)

        let checkUpdatesItem = NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
        checkUpdatesItem.target = self
        menu.addItem(checkUpdatesItem)

        menu.addItem(.separator())

        let setupAssistant = NSMenuItem(title: "Setup Assistant…", action: #selector(openSetupAssistant), keyEquivalent: "")
        setupAssistant.target = self
        menu.addItem(setupAssistant)

        let clearCache = NSMenuItem(title: "Clear Generator & Icon Cache", action: #selector(clearGeneratorCache), keyEquivalent: "")
        clearCache.target = self
        menu.addItem(clearCache)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "Quit Caron", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        menu.delegate = self
        item.menu = menu
        self.statusItem = item
    }

    private func statusSummaryText() -> String {
        guard let coordinator else { return "Caron" }
        if !coordinator.preferencesStore.preferences.isEnabled {
            return "Caron — Paused"
        }
        if !CursorLocator.isAccessibilityTrusted() {
            return "Caron — Accessibility Needed"
        }
        if coordinator.preferencesStore.preferences.automaticallyChecksForUpdates &&
           coordinator.updateController.availabilityInfo.isConfigured
        {
            return "Caron — Active (Auto-Updates On)"
        }
        return "Caron — Active (Local Only)"
    }

    @objc private func toggleEnabled() {
        guard let coordinator else { return }
        coordinator.preferencesStore.preferences.isEnabled.toggle()
        coordinator.applyPreferencesToManagers()
        toggleEnabledItem?.state = coordinator.preferencesStore.preferences.isEnabled ? .on : .off
        statusTitleItem?.title = statusSummaryText()
    }

    @objc private func selectAutoTheme() {
        guard let coordinator else { return }
        coordinator.preferencesStore.preferences.themeMode = .automatic
        coordinator.applyPreferencesToManagers()
    }

    @objc private func selectManualTheme(_ sender: NSMenuItem) {
        guard let coordinator, let themeID = sender.representedObject as? String else { return }
        coordinator.preferencesStore.preferences.themeMode = .manual
        coordinator.preferencesStore.preferences.manualThemeID = themeID
        coordinator.applyPreferencesToManagers()
    }

    @objc private func openPreferences() {
        showPreferencesWindow()
    }

    @objc private func checkForUpdates() {
        coordinator?.updateController.checkForUpdates()
    }

    @objc private func openSetupAssistant() {
        showSetupAssistantWindow()
    }

    @objc private func clearGeneratorCache() {
        coordinator?.completionEngine.generatorRunner.clearCache()
        FileIconCache.shared.clear()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func rebuildThemeSubmenu() {
        guard let themeMenu = themeSubmenu else { return }
        themeMenu.removeAllItems()

        let autoItem = NSMenuItem(title: "Automatic (macOS)", action: #selector(selectAutoTheme), keyEquivalent: "")
        autoItem.target = self
        themeMenu.addItem(autoItem)
        themeMenu.addItem(.separator())

        for theme in coordinator?.themeManager.availableThemes ?? [] {
            let entry = NSMenuItem(title: theme.name, action: #selector(selectManualTheme(_:)), keyEquivalent: "")
            entry.target = self
            entry.representedObject = theme.id
            themeMenu.addItem(entry)
        }
    }

    private func showPreferencesWindow() {
        if let existing = preferencesWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard let coordinator else { return }

        let commands = coordinator.completionEngine.specRuntime.allCommandEntries()
        let view = PreferencesWindowView(
            preferencesStore: coordinator.preferencesStore,
            themeManager: coordinator.themeManager,
            availableCommands: commands,
            updateInfo: coordinator.updateController.availabilityInfo,
            launchAtLogin: launchAtLogin,
            onPreferencesChanged: { [weak coordinator] in
                coordinator?.applyPreferencesToManagers()
            },
            onClearCache: { [weak coordinator] in
                coordinator?.completionEngine.generatorRunner.clearCache()
                FileIconCache.shared.clear()
            },
            onResetFrecency: { [weak coordinator] in
                coordinator?.completionEngine.frecency.clear()
            },
            onOpenOnboarding: { [weak self] in
                self?.showSetupAssistantWindow()
            },
            onCheckForUpdates: { [weak coordinator] in
                coordinator?.updateController.checkForUpdates()
            }
        )

        // Open at the preferred size, shrunk to the screen if needed but never below the size where
        // the content fits (the window can still be moved or scrolled on very small screens).
        let minSize = PreferencesWindowView.minimumContentSize
        let preferred = PreferencesWindowView.preferredContentSize
        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.size
            ?? CGSize(width: preferred.width, height: preferred.height)
        let width = max(minSize.width, min(preferred.width, visible.width - 40))
        let height = max(minSize.height, min(preferred.height, visible.height - 60))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Caron Preferences"
        window.contentMinSize = NSSize(width: minSize.width, height: minSize.height)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.preferencesWindow = window
    }

    private func showSetupAssistantWindow() {
        if let existing = setupAssistantWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        guard let coordinator else { return }

        liveTestMonitor.reset()

        let view = SetupAssistantView(
            preferencesStore: coordinator.preferencesStore,
            launchAtLogin: launchAtLogin,
            liveTestMonitor: liveTestMonitor,
            onPreferencesChanged: { [weak coordinator] in
                coordinator?.applyPreferencesToManagers()
            },
            onAccessibilityGranted: { [weak coordinator] in
                coordinator?.focusMonitor.refreshObserverForFrontmostApp()
            },
            onOpenPreferences: { [weak self] in
                self?.showPreferencesWindow()
            },
            onFinish: { [weak self] in
                self?.setupAssistantWindow?.close()
                self?.setupAssistantWindow = nil
                self?.coordinator?.focusMonitor.refreshObserverForFrontmostApp()
            }
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 570),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Caron Setup Assistant"
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.setupAssistantWindow = window
    }

    /// Draws the original Caron menu bar template icon (`ˇ` diacritic above suggestion lines).
    private static func makeMenuBarIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: true) { rect in
            NSColor.labelColor.setStroke()
            NSColor.labelColor.setFill()

            // Caron chevron (ˇ)
            let chevron = NSBezierPath()
            chevron.move(to: NSPoint(x: 3.5, y: 3.5))
            chevron.line(to: NSPoint(x: 9.0, y: 8.5))
            chevron.line(to: NSPoint(x: 14.5, y: 3.5))
            chevron.lineWidth = 2.0
            chevron.lineCapStyle = .round
            chevron.lineJoinStyle = .round
            chevron.stroke()

            // Suggestion bars below
            let bar1 = NSBezierPath(roundedRect: NSRect(x: 3.2, y: 11.2, width: 11.6, height: 2.0), xRadius: 1.0, yRadius: 1.0)
            bar1.fill()

            let bar2 = NSBezierPath(roundedRect: NSRect(x: 5.0, y: 14.6, width: 8.0, height: 1.8), xRadius: 0.9, yRadius: 0.9)
            NSColor.labelColor.withAlphaComponent(0.7).setFill()
            bar2.fill()

            return true
        }
        image.isTemplate = true
        return image
    }
}

extension AppDelegate: NSMenuDelegate {
    public func menuWillOpen(_ menu: NSMenu) {
        statusTitleItem?.title = statusSummaryText()
        if menu === themeSubmenu {
            rebuildThemeSubmenu()
        }
        if let prefs = coordinator?.preferencesStore.preferences {
            toggleEnabledItem?.state = prefs.isEnabled ? .on : .off
            for item in menu.items {
                if item.action == #selector(selectAutoTheme) {
                    item.state = (prefs.themeMode == .automatic) ? .on : .off
                } else if item.action == #selector(selectManualTheme(_:)),
                          let id = item.representedObject as? String
                {
                    item.state = (prefs.themeMode == .manual && prefs.manualThemeID == id) ? .on : .off
                }
            }
        }
    }
}
