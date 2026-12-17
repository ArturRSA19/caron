import AppKit
import Foundation
import Observation

public enum ThemeSelectionMode: String, Codable, Sendable {
    case automatic
    case manual
}

/// Manages JSON themes and automatically tracks macOS Light/Dark mode.
@MainActor
@Observable
public final class ThemeManager {
    public private(set) var availableThemes: [CaronTheme] = []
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

    private var appearanceObserver: NSObjectProtocol?

    public init() {
        let loaded = Self.loadBundledThemes()
        self.availableThemes = loaded
        self.activeTheme = loaded.first(where: { $0.id == "caron-slate" }) ?? Self.fallbackDarkTheme
        updateActiveTheme()
        startObservingSystemAppearance()
    }

    public func theme(withID id: String) -> CaronTheme? {
        availableThemes.first(where: { $0.id == id })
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

    public static func loadBundledThemes() -> [CaronTheme] {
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

        // Also load user custom JSON themes from ~/Library/Application Support/Caron/Themes/
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let userDir = appSupport.appendingPathComponent("Caron/Themes", isDirectory: true)
            if let urls = try? FileManager.default.contentsOfDirectory(at: userDir, includingPropertiesForKeys: nil) {
                for url in urls where url.pathExtension == "json" {
                    if let data = try? Data(contentsOf: url),
                       let theme = try? decoder.decode(CaronTheme.self, from: data)
                    {
                        themes.removeAll { $0.id == theme.id }
                        themes.append(theme)
                    }
                }
            }
        }

        if themes.isEmpty {
            return [fallbackLightTheme, fallbackDarkTheme]
        }
        return themes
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
