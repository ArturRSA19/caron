import Foundation
import Overlay
import Preferences
import ShellIntegration
import SwiftUI
import Testing
import Themes

@Suite("Themes & Preferences Tests")
struct PreferencesAndThemesTests {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("All 4 original JSON themes load with valid metadata and ordering")
    @MainActor
    func fourBuiltInThemesLoad() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("caron-empty-\(UUID().uuidString)")
        let manager = ThemeManager(userThemesDirectory: dir)
        let ids = manager.availableThemes.map(\.id)
        #expect(ids == ["caron-mist", "caron-slate", "caron-ink", "caron-aurora"])

        let mist = manager.theme(withID: "caron-mist")
        let slate = manager.theme(withID: "caron-slate")
        let ink = manager.theme(withID: "caron-ink")
        let aurora = manager.theme(withID: "caron-aurora")

        #expect(mist?.isDark == false)
        #expect(slate?.isDark == true)
        #expect(ink?.isDark == true)
        #expect(aurora?.isDark == true)
        #expect(manager.isBuiltIn(themeID: "caron-slate"))
    }

    @Test("Color hex conversion round-trips opaque and translucent sRGB colors")
    func colorHexRoundTrip() {
        let opaque = Color(hex: "#38BDF8")
        #expect(opaque.toHexString(includeAlpha: true) == "#38BDF8")

        let translucent = Color(hex: "#131926D9")
        #expect(translucent.toHexString(includeAlpha: true) == "#131926D9")
    }

    @Test("ThemeManager saves custom overrides, resets built-ins, duplicates, and deletes custom themes")
    @MainActor
    func themeManagerPersistenceLifecycle() throws {
        let userDir = try makeTempDir("caron-themes-test")
        defer { try? FileManager.default.removeItem(at: userDir) }

        let manager = ThemeManager(userThemesDirectory: userDir)
        var edited = try #require(manager.theme(withID: "caron-slate"))
        let originalAccent = edited.colors.accent
        edited.colors.accent = "#FF00AA"
        edited.metrics.cornerRadius = 14

        try manager.saveTheme(edited)
        #expect(manager.hasUserOverride(themeID: "caron-slate"))
        #expect(manager.theme(withID: "caron-slate")?.colors.accent == "#FF00AA")
        #expect(manager.theme(withID: "caron-slate")?.metrics.cornerRadius == 14)

        // Reload in a fresh manager to confirm JSON disk persistence.
        let reloaded = ThemeManager(userThemesDirectory: userDir)
        #expect(reloaded.theme(withID: "caron-slate")?.colors.accent == "#FF00AA")

        // Reset built-in restores factory defaults.
        try reloaded.resetBuiltInTheme(id: "caron-slate")
        #expect(!reloaded.hasUserOverride(themeID: "caron-slate"))
        #expect(reloaded.theme(withID: "caron-slate")?.colors.accent == originalAccent)

        // Duplicate creates a standalone custom JSON theme that can be deleted cleanly.
        let base = try #require(reloaded.theme(withID: "caron-aurora"))
        let custom = try reloaded.duplicateTheme(base, newName: "My Neon Theme")
        #expect(custom.id == "my-neon-theme")
        #expect(!reloaded.isBuiltIn(themeID: custom.id))
        #expect(reloaded.theme(withID: custom.id)?.name == "My Neon Theme")

        try reloaded.deleteCustomTheme(id: custom.id)
        #expect(reloaded.theme(withID: custom.id) == nil)
    }

    @Test("PreferencesStore persists Phase 2 fields and decodes Phase 1 JSON backward-compatibly")
    @MainActor
    func preferencesStorePersistenceAndBackwardCompatibility() throws {
        let dir = try makeTempDir("caron-prefs-test")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("preferences.json")

        // Write a minimal Phase 1 JSON without Phase 2 keys.
        let phase1JSON = """
        {
          "darkThemeID": "caron-aurora",
          "disabledCommands": ["rm"],
          "enabledTerminals": ["com.apple.Terminal"],
          "isEnabled": true,
          "lightThemeID": "caron-mist",
          "manualThemeID": "caron-ink",
          "themeMode": "manual"
        }
        """
        try phase1JSON.write(to: fileURL, atomically: true, encoding: .utf8)

        let store = PreferencesStore(fileURL: fileURL)
        #expect(store.preferences.themeMode == .manual)
        #expect(store.preferences.manualThemeID == "caron-ink")
        #expect(store.preferences.disabledCommands == ["rm"])
        #expect(store.preferences.enabledTerminals == ["com.apple.Terminal"])
        #expect(store.preferences.wrapAroundNavigation == true)
        #expect(store.preferences.escKeyTimeoutCs == 1)

        // Mutate Phase 2 settings and verify reload.
        store.preferences.wrapAroundNavigation = false
        store.preferences.escKeyTimeoutCs = 3
        store.preferences.disabledCommands.append("docker")

        let reloaded = PreferencesStore(fileURL: fileURL)
        #expect(reloaded.preferences.wrapAroundNavigation == false)
        #expect(reloaded.preferences.escKeyTimeoutCs == 3)
        #expect(reloaded.preferences.disabledCommands == ["rm", "docker"])
    }

    @Test("Experimental terminals default disabled (VS Code opt-in) and skip AXBoundsForRange")
    @MainActor
    func experimentalTerminalsSafetyAndDefaults() throws {
        let defaults = CaronPreferences()
        #expect(defaults.enabledTerminals.contains(CursorLocator.terminalAppBundleID))
        #expect(defaults.enabledTerminals.contains(CursorLocator.iTerm2BundleID))
        #expect(!defaults.enabledTerminals.contains(CursorLocator.vscodeBundleID))
        #expect(!defaults.enabledTerminals.contains(CursorLocator.ghosttyBundleID))
        #expect(!defaults.enabledTerminals.contains(CursorLocator.weztermBundleID))

        // Ghostty, WezTerm, VS Code MUST skip AXBoundsForRange (Ghostty Issue #9932 hang protection)
        #expect(!CursorLocator.shouldSkipAXCaretRange(for: CursorLocator.terminalAppBundleID))
        #expect(!CursorLocator.shouldSkipAXCaretRange(for: CursorLocator.iTerm2BundleID))
        #expect(CursorLocator.shouldSkipAXCaretRange(for: CursorLocator.ghosttyBundleID))
        #expect(CursorLocator.shouldSkipAXCaretRange(for: CursorLocator.weztermBundleID))
        #expect(CursorLocator.shouldSkipAXCaretRange(for: CursorLocator.vscodeBundleID))

        // WezTerm CLI JSON parsing & in-memory typing delta (no extra CLI spawns per keystroke)
        let wezJSON = """
        [
          {"pane_id":0,"cursor_x":5,"cursor_y":2,"is_active":false,"size":{"rows":24,"cols":80,"pixel_width":1280,"pixel_height":768,"dpi":144}},
          {"pane_id":7,"cursor_x":12,"cursor_y":10,"is_active":true,"size":{"rows":30,"cols":100,"pixel_width":1600,"pixel_height":960,"dpi":144}}
        ]
        """.data(using: .utf8)!
        let parsedPane = try #require(CursorLocator.parseWezTermPaneJSON(wezJSON, paneId: "7"))
        #expect(parsedPane.paneId == "7")
        #expect(parsedPane.cursorX == 12)
        #expect(parsedPane.cursorY == 10)
        #expect(parsedPane.cols == 100)
        #expect(parsedPane.rows == 30)

        let winFrame = CGRect(x: 100, y: 100, width: 816, height: 640)
        let rectAtPrompt = CursorLocator.computeWezTermCaretRect(windowFrame: winFrame, metrics: parsedPane, cursorDelta: 0)
        let rectAfter5Chars = CursorLocator.computeWezTermCaretRect(windowFrame: winFrame, metrics: parsedPane, cursorDelta: 5)
        #expect(rectAfter5Chars.minX > rectAtPrompt.minX)
        #expect(rectAfter5Chars.minY == rectAtPrompt.minY)

        // Ghostty / DSR cell geometry calculation
        let dsrHint = TerminalGeometryHint(columns: 80, lines: 24, cursorRow: 10, cursorCol: 15)
        let cellRect = CursorLocator.computeCellCaretRect(containerFrame: winFrame, hint: dsrHint, topInset: 6, leftInset: 8)
        #expect(cellRect.minX > winFrame.minX + 100)
        #expect(cellRect.minY > winFrame.minY + 100)

        // VS Code terminal focus detection rejects code editor elements and accepts terminal elements
        #expect(CursorLocator.matchesVSCodeTerminalAccessibilityMetadata(
            role: "AXTextArea",
            description: "Terminal 1, zsh",
            title: nil,
            domClasses: ["xterm-helper-textarea"]
        ))
        #expect(!CursorLocator.matchesVSCodeTerminalAccessibilityMetadata(
            role: "AXTextArea",
            description: "main.swift, editor",
            title: nil,
            domClasses: ["inputarea", "monaco-mouse-cursor-text"]
        ))
    }

    @Test("VS Code CursorLocator resolves live .xterm-helper-textarea caret across splits/zoom, falls back to 0-inset .xterm-screen, and rejects editor/find/palette")
    @MainActor
    func vscodeCaretResolutionAndRejection() throws {
        let screenRect = CGRect(x: 620, y: 520, width: 640, height: 320) // Right split in bottom panel
        let wrapperRect = CGRect(x: 610, y: 510, width: 660, height: 340)

        // 1. Live `.xterm-helper-textarea` positioned by xterm.js `_syncTextArea()` (e.g. zoomed 18x36 cell)
        let liveCaret = CGRect(x: 782, y: 664, width: 18, height: 36)
        let liveChain: [VSCodeAXNodeSnapshot] = [
            VSCodeAXNodeSnapshot(role: "AXTextArea", description: "Terminal 2, zsh", domClasses: ["xterm-helper-textarea"], frame: liveCaret),
            VSCodeAXNodeSnapshot(role: "AXGroup", domClasses: ["xterm-helpers"], frame: CGRect(x: 620, y: 520, width: 0, height: 0)),
            VSCodeAXNodeSnapshot(role: "AXGroup", domClasses: ["xterm-screen"], frame: screenRect),
            VSCodeAXNodeSnapshot(role: "AXGroup", domClasses: ["terminal", "xterm"], frame: screenRect),
            VSCodeAXNodeSnapshot(role: "AXGroup", domClasses: ["terminal-wrapper"], frame: wrapperRect),
        ]
        let directRes = try #require(CursorLocator.resolveVSCodeTerminalCaretRect(
            ancestorChain: liveChain,
            hint: TerminalGeometryHint(columns: 40, lines: 10, cursorRow: 1, cursorCol: 1)
        ))
        #expect(directRes.isDirectTextareaCaret == true)
        #expect(directRes.caretRect == liveCaret)

        // 2. Offscreen textarea (`left: -9999em`) falls back to 0-inset `.xterm-screen` + DSR with high zoom support
        let offscreenChain: [VSCodeAXNodeSnapshot] = [
            VSCodeAXNodeSnapshot(role: "AXTextArea", description: "Terminal 1", domClasses: ["xterm-helper-textarea"], frame: CGRect(x: -9999, y: 520, width: 0, height: 0)),
            VSCodeAXNodeSnapshot(role: "AXGroup", domClasses: ["xterm-screen"], frame: CGRect(x: 100, y: 200, width: 800, height: 480)),
            VSCodeAXNodeSnapshot(role: "AXGroup", domClasses: ["terminal-wrapper"], frame: CGRect(x: 90, y: 190, width: 820, height: 500)),
        ]
        // 40 cols x 10 lines on 800x480 -> cellW=20, cellH=48 (exceeds old 16x32 clamp!)
        let fallbackRes = try #require(CursorLocator.resolveVSCodeTerminalCaretRect(
            ancestorChain: offscreenChain,
            hint: TerminalGeometryHint(columns: 40, lines: 10, cursorRow: 5, cursorCol: 6)
        ))
        #expect(fallbackRes.isDirectTextareaCaret == false)
        #expect(abs(fallbackRes.caretRect.minX - (100 + 5 * 20)) < 0.5)
        #expect(abs(fallbackRes.caretRect.minY - (200 + 4 * 48)) < 0.5)
        #expect(abs(fallbackRes.caretRect.height - 48) < 0.5)

        // 3. Rejects Terminal Find bar (`⌘F`), Command Palette (`⌘⇧P`), and Monaco Code Editor even inside terminal/window
        let findBarChain: [VSCodeAXNodeSnapshot] = [
            VSCodeAXNodeSnapshot(role: "AXTextField", description: "Find in Terminal", domClasses: ["input", "monaco-inputbox"], frame: CGRect(x: 900, y: 530, width: 200, height: 22)),
            VSCodeAXNodeSnapshot(role: "AXGroup", domClasses: ["find-widget"], frame: CGRect(x: 880, y: 525, width: 300, height: 32)),
            VSCodeAXNodeSnapshot(role: "AXGroup", domClasses: ["terminal-wrapper"], frame: wrapperRect),
        ]
        #expect(CursorLocator.resolveVSCodeTerminalCaretRect(ancestorChain: findBarChain, hint: TerminalGeometryHint()) == nil)

        let paletteChain: [VSCodeAXNodeSnapshot] = [
            VSCodeAXNodeSnapshot(role: "AXTextField", description: "Type command", domClasses: ["input"], frame: CGRect(x: 400, y: 80, width: 500, height: 26)),
            VSCodeAXNodeSnapshot(role: "AXGroup", domClasses: ["quick-input-widget"], frame: CGRect(x: 380, y: 60, width: 540, height: 300)),
        ]
        #expect(CursorLocator.resolveVSCodeTerminalCaretRect(ancestorChain: paletteChain, hint: TerminalGeometryHint()) == nil)

        let editorChain: [VSCodeAXNodeSnapshot] = [
            VSCodeAXNodeSnapshot(role: "AXTextArea", description: "terminal.swift", domClasses: ["inputarea", "monaco-mouse-cursor-text"], frame: CGRect(x: 300, y: 200, width: 10, height: 18)),
            VSCodeAXNodeSnapshot(role: "AXGroup", domClasses: ["monaco-editor"], frame: CGRect(x: 250, y: 100, width: 900, height: 600)),
        ]
        #expect(CursorLocator.resolveVSCodeTerminalCaretRect(ancestorChain: editorChain, hint: TerminalGeometryHint()) == nil)
    }

    @Test("VSCodeConfigInspector parses JSONC with comments, URLs, and trailing commas and flags double-popup conflict")
    func vscodeConfigInspectorJSONC() {
        let defaultLike = """
        {
          // User comment with URL https://example.com/a//b
          "workbench.colorTheme": "Dracula",
          /* block comment */
          "editor.accessibilitySupport": "off",
        }
        """
        let r1 = VSCodeConfigInspector.parse(jsonc: defaultLike)
        #expect(r1.terminalSuggestEnabled == true) // VS Code 1.151 default
        #expect(r1.hasDoublePopupConflict == true)
        #expect(r1.recommendsAccessibilityOff == false)

        let compatible = """
        {
          "terminal.integrated.suggest.enabled": false,
          "editor.accessibilitySupport": "off",
          "terminal.integrated.sendKeybindingsToShell": false,
        }
        """
        let r2 = VSCodeConfigInspector.parse(jsonc: compatible)
        #expect(r2.terminalSuggestEnabled == false)
        #expect(r2.hasDoublePopupConflict == false)
        #expect(r2.recommendsAccessibilityOff == false)
    }

    @Test("Sparkle automatic update checks default to OFF, decode backward-compatibly, and persist opt-in")
    @MainActor
    func sparkleAutoUpdatesOptInPersistence() throws {
        // Default is strictly OFF (privacy-first opt-in).
        let defaults = CaronPreferences()
        #expect(defaults.automaticallyChecksForUpdates == false)

        // Legacy Phase 1-3 JSON without `automaticallyChecksForUpdates` decodes cleanly to false.
        let legacyJSON = """
        {
          "isEnabled": true,
          "themeMode": "automatic",
          "enabledTerminals": ["com.apple.Terminal", "com.googlecode.iterm2"]
        }
        """
        let decodedLegacy = try JSONDecoder().decode(CaronPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.automaticallyChecksForUpdates == false)

        // Opt-in persists cleanly through PreferencesStore.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("caron-prefs-sparkle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("preferences.json")

        let store = PreferencesStore(fileURL: fileURL)
        #expect(store.preferences.automaticallyChecksForUpdates == false)
        store.preferences.automaticallyChecksForUpdates = true

        let reloaded = PreferencesStore(fileURL: fileURL)
        #expect(reloaded.preferences.automaticallyChecksForUpdates == true)
    }

    @Test("LaunchAtLoginManager stays off by default, handles requiresApproval, and reflects external System Settings changes")
    @MainActor
    func launchAtLoginStateTransitions() {
        final class MockLoginService: LaunchAtLoginServiceProtocol, @unchecked Sendable {
            var isRunningFromAppBundle: Bool = true
            var status: LaunchAtLoginStatus = .notRegistered
            var registerError: Error?
            var registerNextStatus: LaunchAtLoginStatus = .enabled
            var openedSettingsCount = 0

            func currentStatus() -> LaunchAtLoginStatus { status }
            func register() throws {
                status = registerNextStatus
                if let registerError { throw registerError }
            }
            func unregister() throws {
                status = .notRegistered
            }
            @MainActor func openSystemSettingsLoginItems() {
                openedSettingsCount += 1
            }
        }

        let mock = MockLoginService()
        let manager = LaunchAtLoginManager(service: mock)

        // Default is OFF (not registered)
        #expect(manager.status == .notRegistered)
        #expect(!manager.isEnabled)
        #expect(!manager.isToggleOn)

        // User opts in -> enabled
        manager.setEnabled(true)
        #expect(manager.status == .enabled)
        #expect(manager.isEnabled)
        #expect(manager.lastErrorMessage == nil)

        // User disables externally in System Settings -> refresh reflects real system state
        mock.status = .notRegistered
        manager.refresh()
        #expect(manager.status == .notRegistered)
        #expect(!manager.isEnabled)

        // macOS places item into requiresApproval (even when throwing an error during register)
        mock.registerNextStatus = .requiresApproval
        mock.registerError = NSError(domain: "SMAppService", code: 1, userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"])
        manager.setEnabled(true)
        #expect(manager.status == .requiresApproval)
        #expect(manager.requiresApproval)
        #expect(!manager.isEnabled)
        #expect(manager.isToggleOn)
        #expect(manager.lastErrorMessage == nil)

        manager.openSystemSettingsLoginItems()
        #expect(mock.openedSettingsCount == 1)

        // User turns it back off -> unregistered cleanly
        manager.setEnabled(false)
        #expect(manager.status == .notRegistered)
        #expect(!manager.isToggleOn)

        // Outside .app bundle -> safely refuses with helpful message
        mock.isRunningFromAppBundle = false
        manager.setEnabled(true)
        #expect(manager.status == .notFound)
        #expect(manager.lastErrorMessage != nil)
    }

    @Test("AccessibilityStaleDetector identifies stale signatures after rebuilds and SetupLiveTestMonitor tracks live completions without buffers")
    @MainActor
    func setupAssistantStaleDetectionAndLiveTest() {
        let appleDevSigA = CodeSignatureReport(kind: .appleDevelopment, isValid: true, cdHashHex: "aaa111", summary: "Valid Apple Development signature")
        let appleDevSigB = CodeSignatureReport(kind: .appleDevelopment, isValid: true, cdHashHex: "bbb222", summary: "Valid Apple Development signature")
        let adhocSig = CodeSignatureReport(kind: .adhoc, isValid: true, cdHashHex: "ccc333", summary: "Valid ad-hoc signature")

        #expect(AccessibilityStaleDetector.evaluate(
            isTrusted: true,
            currentSignature: appleDevSigA,
            lastTrustedHash: "bbb222",
            hasPriorInstallArtifacts: true
        ) == .granted)

        #expect(AccessibilityStaleDetector.evaluate(
            isTrusted: false,
            currentSignature: appleDevSigA,
            lastTrustedHash: nil,
            hasPriorInstallArtifacts: false
        ) == .notGranted)

        if case .staleSignature(let reason) = AccessibilityStaleDetector.evaluate(
            isTrusted: false,
            currentSignature: appleDevSigB,
            lastTrustedHash: "aaa111",
            hasPriorInstallArtifacts: true
        ) {
            #expect(reason.contains("different code signature"))
        } else {
            Issue.record("Expected staleSignature when CDHash changed")
        }

        if case .staleSignature = AccessibilityStaleDetector.evaluate(
            isTrusted: false,
            currentSignature: adhocSig,
            lastTrustedHash: nil,
            hasPriorInstallArtifacts: true
        ) {
            // expected
        } else {
            Issue.record("Expected staleSignature for ad-hoc build over existing setup")
        }

        let monitor = SetupLiveTestMonitor()
        #expect(!monitor.didReceiveSuggestion)
        monitor.recordSuggestionShown(shell: "zsh", command: "git", suggestionCount: 0)
        #expect(!monitor.didReceiveSuggestion)
        monitor.recordSuggestionShown(shell: "zsh", command: "git", suggestionCount: 24)
        #expect(monitor.didReceiveSuggestion)
        #expect(monitor.matchedGitCommand)
        #expect(monitor.lastShellName == "zsh")
        #expect(monitor.lastSuggestionCount == 24)
        monitor.reset()
        #expect(!monitor.didReceiveSuggestion)
        #expect(!monitor.matchedGitCommand)
    }

    @Test("UpdateConsentPolicy prompts existing 0.x users once, skips new users in Setup Assistant, and preserves 0.x preferences & custom themes on 1.0 upgrade")
    @MainActor
    func updateConsentAndZeroDotXUpgradePreservation() throws {
        let tmp = try makeTempDir("caron-upgrade-1_0")
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Simulate a 0.5.0 preferences.json (no `hasAnsweredUpdateConsent` field) + custom JSON theme
        let prefsURL = tmp.appendingPathComponent("preferences.json")
        let legacy05JSON = """
        {
          "automaticallyChecksForUpdates": false,
          "darkThemeID": "caron-aurora",
          "disabledCommands": ["rm", "sudo"],
          "enabledTerminals": ["com.apple.Terminal", "com.googlecode.iterm2", "com.microsoft.VSCode"],
          "escKeyTimeoutCs": 2,
          "hasCompletedSetupAssistant": true,
          "isEnabled": true,
          "lightThemeID": "caron-mist",
          "manualThemeID": "my-custom-theme",
          "themeMode": "manual",
          "wrapAroundNavigation": false
        }
        """
        try legacy05JSON.write(to: prefsURL, atomically: true, encoding: .utf8)

        let themesDir = tmp.appendingPathComponent("Themes", isDirectory: true)
        try FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        var customTheme = ThemeManager.fallbackDarkTheme
        customTheme.id = "my-custom-theme"
        customTheme.name = "My Custom 0.5 Theme"
        try JSONEncoder().encode(customTheme).write(to: themesDir.appendingPathComponent("my-custom-theme.json"))

        // Load into 1.0 PreferencesStore & ThemeManager -> everything preserved intact
        let store = PreferencesStore(fileURL: prefsURL)
        #expect(store.preferences.themeMode == .manual)
        #expect(store.preferences.manualThemeID == "my-custom-theme")
        #expect(store.preferences.enabledTerminals.contains("com.microsoft.VSCode"))
        #expect(store.preferences.disabledCommands == ["rm", "sudo"])
        #expect(store.preferences.escKeyTimeoutCs == 2)
        #expect(store.preferences.wrapAroundNavigation == false)
        #expect(store.preferences.hasCompletedSetupAssistant == true)
        #expect(store.preferences.automaticallyChecksForUpdates == false)
        #expect(store.preferences.hasAnsweredUpdateConsent == false)

        let themeManager = ThemeManager(userThemesDirectory: themesDir)
        #expect(themeManager.theme(withID: "my-custom-theme")?.name == "My Custom 0.5 Theme")

        // Existing 0.x user upgrading to configured 1.0 -> prompt once!
        #expect(UpdateConsentPolicy.shouldShowOneTimeUpgradePrompt(
            preferences: store.preferences,
            isUpdaterConfigured: true,
            didOpenSetupAssistant: false
        ) == true)

        // Never prompt in unconfigured dev builds or when Setup Assistant is open
        #expect(UpdateConsentPolicy.shouldShowOneTimeUpgradePrompt(
            preferences: store.preferences,
            isUpdaterConfigured: false,
            didOpenSetupAssistant: false
        ) == false)
        #expect(UpdateConsentPolicy.shouldShowOneTimeUpgradePrompt(
            preferences: store.preferences,
            isUpdaterConfigured: true,
            didOpenSetupAssistant: true
        ) == false)

        // Once answered (even "Keep Off"), never prompt again
        store.preferences.hasAnsweredUpdateConsent = true
        store.preferences.automaticallyChecksForUpdates = false
        #expect(UpdateConsentPolicy.shouldShowOneTimeUpgradePrompt(
            preferences: store.preferences,
            isUpdaterConfigured: true,
            didOpenSetupAssistant: false
        ) == false)

        // Persists across reload
        let reloaded = PreferencesStore(fileURL: prefsURL)
        #expect(reloaded.preferences.hasAnsweredUpdateConsent == true)
        #expect(reloaded.preferences.automaticallyChecksForUpdates == false)
        #expect(reloaded.preferences.manualThemeID == "my-custom-theme")
    }
}
