import AppKit
import Foundation
import Observation

public enum ThemeSelectionMode: String, Codable, Sendable {
    case automatic
    case manual
}

/// Manages JSON themes (4 built-in + user custom themes/overrides) and automatically tracks macOS Light/Dark mode.
@MainActor
@Observable
public final class ThemeManager {
    public private(set) var availableThemes: [CaronTheme] = []
    public private(set) var builtInThemes: [CaronTheme] = []
    public private(set) var userOverrideIDs: Set<String> = []

    public var mode: ThemeSelectionMode = .automatic {
        didSet { updateActiveTheme() }
    }
    public var lightThemeID: String = "caron-mist" {
        didSet { updateActiveTheme() }
    }
    public var darkThemeID: String = "caron-slate" {
        didSet { updateActiveTheme() }
    }
    public var manualThemeID: String = "caron-slate" {
        didSet { updateActiveTheme() }
    }
    public private(set) var activeTheme: CaronTheme

    private let userThemesDirectory: URL?
    private var appearanceObserver: NSObjectProtocol?

    public init(userThemesDirectory: URL? = ThemeManager.defaultUserThemesDirectory()) {
        self.userThemesDirectory = userThemesDirectory
        self.activeTheme = Self.fallbackDarkTheme
        reloadThemes()
        startObservingSystemAppearance()
    }

    public static func defaultUserThemesDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Caron/Themes", isDirectory: true)
    }

    public func userThemesDirectoryURL() -> URL? {
        userThemesDirectory
    }

    public func isBuiltIn(themeID: String) -> Bool {
        builtInThemes.contains { $0.id == themeID }
    }

    public func hasUserOverride(themeID: String) -> Bool {
        userOverrideIDs.contains(themeID)
    }

    public func builtInDefault(for id: String) -> CaronTheme? {
        builtInThemes.first { $0.id == id }
    }

    public func theme(withID id: String) -> CaronTheme? {
        availableThemes.first(where: { $0.id == id })
    }

    public func reloadThemes() {
        let bundled = Self.loadBuiltInThemes()
        self.builtInThemes = bundled

        var merged = bundled
        var overrides = Set<String>()
        let decoder = JSONDecoder()

        if let userDir = userThemesDirectory,
           let urls = try? FileManager.default.contentsOfDirectory(at: userDir, includingPropertiesForKeys: nil)
        {
            for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
                where url.pathExtension.lowercased() == "json"
            {
                if let data = try? Data(contentsOf: url),
                   let theme = try? decoder.decode(CaronTheme.self, from: data)
                {
                    overrides.insert(theme.id)
                    if let idx = merged.firstIndex(where: { $0.id == theme.id }) {
                        merged[idx] = theme
                    } else {
                        merged.append(theme)
                    }
                }
            }
        }

        self.userOverrideIDs = overrides
        self.availableThemes = merged.isEmpty ? [Self.fallbackLightTheme, Self.fallbackDarkTheme] : merged
        updateActiveTheme()
    }

    /// Saves a new or edited theme as JSON inside `~/Library/Application Support/Caron/Themes/`.
    public func saveTheme(_ theme: CaronTheme) throws {
        guard let userDir = userThemesDirectory else { return }
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(theme)

        let safeID = Self.sanitizeFileSlug(theme.id)
        let targetURL = userDir.appendingPathComponent("\(safeID).json")
        try data.write(to: targetURL, options: .atomic)

        reloadThemes()
    }

    /// Removes the user override JSON for a built-in theme, restoring its original factory values.
    public func resetBuiltInTheme(id: String) throws {
        guard isBuiltIn(themeID: id), let userDir = userThemesDirectory else { return }
        let safeID = Self.sanitizeFileSlug(id)
        let targetURL = userDir.appendingPathComponent("\(safeID).json")
        if FileManager.default.fileExists(atPath: targetURL.path) {
            try FileManager.default.removeItem(at: targetURL)
        }
        reloadThemes()
    }

    /// Deletes a user-created custom theme JSON file.
    public func deleteCustomTheme(id: String) throws {
        guard !isBuiltIn(themeID: id), let userDir = userThemesDirectory else { return }
        let safeID = Self.sanitizeFileSlug(id)
        let targetURL = userDir.appendingPathComponent("\(safeID).json")
        if FileManager.default.fileExists(atPath: targetURL.path) {
            try FileManager.default.removeItem(at: targetURL)
        }
        if manualThemeID == id { manualThemeID = "caron-slate" }
        if lightThemeID == id { lightThemeID = "caron-mist" }
        if darkThemeID == id { darkThemeID = "caron-slate" }
        reloadThemes()
    }

    /// Duplicates `source` under a unique custom ID and saves it to the user themes folder.
    @discardableResult
    public func duplicateTheme(_ source: CaronTheme, newName: String) throws -> CaronTheme {
        let baseSlug = Self.sanitizeFileSlug(newName)
        var candidateID = baseSlug.isEmpty ? "custom-theme" : baseSlug
        var suffix = 2
        while availableThemes.contains(where: { $0.id == candidateID }) {
            candidateID = "\(baseSlug)-\(suffix)"
            suffix += 1
        }
        var copy = source
        copy.id = candidateID
        copy.name = newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Custom Theme" : newName
        try saveTheme(copy)
        return copy
    }

    /// Updates `activeTheme` immediately (useful for live preview in the overlay while editing).
    public func applyLiveTheme(_ theme: CaronTheme) {
        activeTheme = theme
    }

    public func updateActiveTheme() {
        let targetID: String
        switch mode {
        case .automatic:
            targetID = Self.isSystemDarkMode() ? darkThemeID : lightThemeID
        case .manual:
            targetID = manualThemeID
        }
        activeTheme = theme(withID: targetID)
            ?? (Self.isSystemDarkMode() ? Self.fallbackDarkTheme : Self.fallbackLightTheme)
    }

    private func startObservingSystemAppearance() {
        appearanceObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.updateActiveTheme()
            }
        }
    }

    private static func isSystemDarkMode() -> Bool {
        let style = UserDefaults.standard.string(forKey: "AppleInterfaceStyle")
        if let style {
            return style.caseInsensitiveCompare("dark") == .orderedSame
        }
        if let app = NSApp {
            return app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
        return false
    }

    public static func sanitizeFileSlug(_ raw: String) -> String {
        let lowered = raw.lowercased()
        let mapped = lowered.unicodeScalars.map { scalar -> Character in
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" {
                return Character(scalar)
            }
            return "-"
        }
        let collapsed = String(mapped)
            .replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? "custom-theme" : collapsed
    }

    public static func loadBuiltInThemes() -> [CaronTheme] {
        var themes: [CaronTheme] = []
        let decoder = JSONDecoder()

        if let urls = Bundle.module.urls(forResourcesWithExtension: "json", subdirectory: nil) {
            for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if let data = try? Data(contentsOf: url),
                   let theme = try? decoder.decode(CaronTheme.self, from: data)
                {
                    themes.append(theme)
                }
            }
        }

        // Present the 4 original themes in a predictable order: Light, Dark, High Contrast, Colorful.
        let preferredOrder = ["caron-mist", "caron-slate", "caron-ink", "caron-aurora"]
        themes.sort { lhs, rhs in
            let li = preferredOrder.firstIndex(of: lhs.id) ?? Int.max
            let ri = preferredOrder.firstIndex(of: rhs.id) ?? Int.max
            if li != ri { return li < ri }
            return lhs.name < rhs.name
        }

        if themes.isEmpty {
            return [fallbackLightTheme, fallbackDarkTheme]
        }
        return themes
    }

    public static func loadBundledThemes() -> [CaronTheme] {
        loadBuiltInThemes()
    }

    public static let fallbackLightTheme = CaronTheme(
        id: "caron-mist",
        name: "Caron Mist",
        appearance: "light",
        blurMaterial: "popover",
        colors: ThemeColors(
            background: "#FFFFFFCC",
            footerBackground: "#F1F5F9D9",
            selection: "#0284C724",
            selectionBorder: "#0284C766",
            primaryText: "#0F172A",
            secondaryText: "#64748B",
            descriptionText: "#475569",
            border: "#CBD5E199",
            accent: "#0284C7",
            matchHighlight: "#0369A1"
        )
    )

    public static let fallbackDarkTheme = CaronTheme(
        id: "caron-slate",
        name: "Caron Slate",
        appearance: "dark",
        blurMaterial: "hudWindow",
        colors: ThemeColors(
            background: "#131926D9",
            footerBackground: "#0D121DE6",
            selection: "#38BDF82E",
            selectionBorder: "#38BDF866",
            primaryText: "#F8FAFC",
            secondaryText: "#94A3B8",
            descriptionText: "#CBD5E1",
            border: "#33415599",
            accent: "#38BDF8",
            matchHighlight: "#5EEAD4"
        )
    )
}
