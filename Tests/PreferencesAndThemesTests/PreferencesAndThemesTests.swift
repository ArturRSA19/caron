import Foundation
import Overlay
import Preferences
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
}
