import Foundation
import Observation
import Themes

public struct CaronPreferences: Codable, Sendable, Equatable {
    public var isEnabled: Bool
    public var themeMode: ThemeSelectionMode
    public var lightThemeID: String
    public var darkThemeID: String
    public var manualThemeID: String
    public var enabledTerminals: [String]
    public var disabledCommands: [String]

    public init(
        isEnabled: Bool = true,
        themeMode: ThemeSelectionMode = .automatic,
        lightThemeID: String = "caron-mist",
        darkThemeID: String = "caron-slate",
        manualThemeID: String = "caron-slate",
        enabledTerminals: [String] = [
            "com.apple.Terminal",
            "com.googlecode.iterm2",
        ],
        disabledCommands: [String] = []
    ) {
        self.isEnabled = isEnabled
        self.themeMode = themeMode
        self.lightThemeID = lightThemeID
        self.darkThemeID = darkThemeID
        self.manualThemeID = manualThemeID
        self.enabledTerminals = enabledTerminals
        self.disabledCommands = disabledCommands
    }
}

/// Persists local-only Caron preferences in `~/Library/Application Support/Caron/preferences.json`.
@MainActor
@Observable
public final class PreferencesStore {
    public var preferences: CaronPreferences {
        didSet { save() }
    }

    private let fileURL: URL?

    public init(fileURL: URL? = PreferencesStore.defaultFileURL()) {
        self.fileURL = fileURL
        if let fileURL,
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(CaronPreferences.self, from: data)
        {
            self.preferences = decoded
        } else {
            self.preferences = CaronPreferences()
        }
    }

    public static func defaultFileURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Caron/preferences.json")
    }

    public func save() {
        guard let fileURL else { return }
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(preferences)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Non-fatal local persistence failure.
        }
    }
}
