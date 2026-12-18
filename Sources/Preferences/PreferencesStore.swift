import Foundation
import Observation
import ShellIntegration
import Themes

public struct CaronPreferences: Codable, Sendable, Equatable {
    public var isEnabled: Bool
    public var themeMode: ThemeSelectionMode
    public var lightThemeID: String
    public var darkThemeID: String
    public var manualThemeID: String
    public var enabledTerminals: [String]
    public var disabledCommands: [String]
    public var wrapAroundNavigation: Bool
    public var escKeyTimeoutCs: Int
    /// Opt-in Sparkle appcast check (OFF by default — the only optional network feature in Caron).
    public var automaticallyChecksForUpdates: Bool
    /// Tracks whether the user has explicitly answered the automatic updates consent prompt.
    public var hasAnsweredUpdateConsent: Bool
    /// Tracks whether the user finished the Phase 5 Setup Assistant at least once.
    public var hasCompletedSetupAssistant: Bool
    /// Non-PII CDHash recorded the last time macOS Accessibility trusted this binary,
    /// used to detect stale Accessibility entries after replacing Caron.app with a different signature.
    public var lastTrustedSignatureHash: String?

    public static let defaultTerminals: [String] = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
    ]

    public init(
        isEnabled: Bool = true,
        themeMode: ThemeSelectionMode = .automatic,
        lightThemeID: String = "caron-mist",
        darkThemeID: String = "caron-slate",
        manualThemeID: String = "caron-slate",
        enabledTerminals: [String] = CaronPreferences.defaultTerminals,
        disabledCommands: [String] = [],
        wrapAroundNavigation: Bool = true,
        escKeyTimeoutCs: Int = 1,
        automaticallyChecksForUpdates: Bool = false,
        hasAnsweredUpdateConsent: Bool = false,
        hasCompletedSetupAssistant: Bool = false,
        lastTrustedSignatureHash: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.themeMode = themeMode
        self.lightThemeID = lightThemeID
        self.darkThemeID = darkThemeID
        self.manualThemeID = manualThemeID
        self.enabledTerminals = enabledTerminals
        self.disabledCommands = disabledCommands
        self.wrapAroundNavigation = wrapAroundNavigation
        self.escKeyTimeoutCs = escKeyTimeoutCs
        self.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        self.hasAnsweredUpdateConsent = hasAnsweredUpdateConsent
        self.hasCompletedSetupAssistant = hasCompletedSetupAssistant
        self.lastTrustedSignatureHash = lastTrustedSignatureHash
    }

    // Backward-compatible decoding so existing 0.x preferences.json files load seamlessly.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.themeMode = try c.decodeIfPresent(ThemeSelectionMode.self, forKey: .themeMode) ?? .automatic
        self.lightThemeID = try c.decodeIfPresent(String.self, forKey: .lightThemeID) ?? "caron-mist"
        self.darkThemeID = try c.decodeIfPresent(String.self, forKey: .darkThemeID) ?? "caron-slate"
        self.manualThemeID = try c.decodeIfPresent(String.self, forKey: .manualThemeID) ?? "caron-slate"
        self.enabledTerminals = try c.decodeIfPresent([String].self, forKey: .enabledTerminals) ?? Self.defaultTerminals
        self.disabledCommands = try c.decodeIfPresent([String].self, forKey: .disabledCommands) ?? []
        self.wrapAroundNavigation = try c.decodeIfPresent(Bool.self, forKey: .wrapAroundNavigation) ?? true
        self.escKeyTimeoutCs = try c.decodeIfPresent(Int.self, forKey: .escKeyTimeoutCs) ?? 1
        self.automaticallyChecksForUpdates = try c.decodeIfPresent(Bool.self, forKey: .automaticallyChecksForUpdates) ?? false
        self.hasAnsweredUpdateConsent = try c.decodeIfPresent(Bool.self, forKey: .hasAnsweredUpdateConsent) ?? false
        self.hasCompletedSetupAssistant = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedSetupAssistant) ?? false
        self.lastTrustedSignatureHash = try c.decodeIfPresent(String.self, forKey: .lastTrustedSignatureHash)
    }
}

/// Decides when to show the one-time automatic-update consent notice to existing 0.x users upgrading to 1.0.
public enum UpdateConsentPolicy {
    public static func shouldShowOneTimeUpgradePrompt(
        preferences: CaronPreferences,
        isUpdaterConfigured: Bool,
        didOpenSetupAssistant: Bool
    ) -> Bool {
        guard isUpdaterConfigured else { return false }
        guard !didOpenSetupAssistant else { return false }
        guard !preferences.hasAnsweredUpdateConsent else { return false }
        guard !preferences.automaticallyChecksForUpdates else { return false }
        return true
    }
}

/// Lightweight status summary passed from `CaronApp`'s Sparkle wrapper into Preferences
/// so the `Preferences` module stays decoupled from `Sparkle.framework`.
public struct UpdateAvailabilityInfo: Sendable, Equatable {
    public let isConfigured: Bool
    public let feedURL: String?
    public let statusMessage: String

    public init(isConfigured: Bool, feedURL: String? = nil, statusMessage: String = "") {
        self.isConfigured = isConfigured
        self.feedURL = feedURL
        self.statusMessage = statusMessage
    }

    public static let unconfigured = UpdateAvailabilityInfo(
        isConfigured: false,
        feedURL: nil,
        statusMessage: "Sparkle updates are inactive in local builds without a configured EdDSA public key (SUPublicEDKey)."
    )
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
        let env = ProcessInfo.processInfo.environment
        if let override = env["CARON_HOME"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
                .appendingPathComponent("Library/Application Support/Caron/preferences.json")
        }
        if let envHome = env["HOME"], !envHome.isEmpty {
            return URL(fileURLWithPath: envHome, isDirectory: true)
                .appendingPathComponent("Library/Application Support/Caron/preferences.json")
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Caron/preferences.json")
    }

    public func resetToDefaults() {
        preferences = CaronPreferences()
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
