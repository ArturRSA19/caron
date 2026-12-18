import AppKit
import Foundation
import Preferences
import Sparkle

/// Opt-in Sparkle auto-update wrapper with strict EdDSA verification and zero telemetry.
///
/// Privacy guarantees:
/// - Automatic checks default to OFF (`SUEnableAutomaticChecks = false` + `CaronPreferences.automaticallyChecksForUpdates = false`).
/// - System profile submission is unconditionally disabled (`sendsSystemProfile = false`,
///   `allowedSystemProfileKeys = []`, `feedParameters = []`).
/// - Local dev builds without a valid 32-byte Ed25519 `SUPublicEDKey` never start Sparkle,
///   avoiding network activity or misconfiguration popups.
@MainActor
public final class UpdateController: NSObject, SPUUpdaterDelegate {
    public private(set) var availabilityInfo: UpdateAvailabilityInfo
    private var standardController: SPUStandardUpdaterController?

    public init(initialAutomaticallyChecks: Bool) {
        self.availabilityInfo = Self.inspectBundleConfiguration()
        super.init()

        guard availabilityInfo.isConfigured else {
            return
        }

        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: nil
        )
        // Enforce strict zero-telemetry settings BEFORE starting the updater scheduler.
        controller.updater.sendsSystemProfile = false
        controller.updater.automaticallyDownloadsUpdates = false
        controller.updater.automaticallyChecksForUpdates = initialAutomaticallyChecks
        controller.startUpdater()
        self.standardController = controller
    }

    public func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        guard let updater = standardController?.updater else { return }
        updater.sendsSystemProfile = false
        updater.automaticallyDownloadsUpdates = false
        if updater.automaticallyChecksForUpdates != enabled {
            updater.automaticallyChecksForUpdates = enabled
        }
    }

    public var canCheckForUpdates: Bool {
        standardController?.updater.canCheckForUpdates ?? false
    }

    public func checkForUpdates() {
        guard let controller = standardController else {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Automatic Updates Not Configured"
            alert.informativeText = availabilityInfo.statusMessage
            alert.addButton(withTitle: "OK")
            alert.runModal()
            return
        }

        // Bring Sparkle's update window to the front even though Caron is an LSUIElement menu bar app.
        NSApp.activate(ignoringOtherApps: true)
        controller.updater.sendsSystemProfile = false
        controller.checkForUpdates(nil)
    }

    // MARK: - SPUUpdaterDelegate (Strict Zero-Data Policy)

    public func feedParameters(
        for updater: SPUUpdater,
        sendingSystemProfile sendingProfile: Bool
    ) -> [[String: String]] {
        []
    }

    public func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? {
        // Explicit empty array (NOT nil) ensures Sparkle never appends hardware/OS/locale query params.
        []
    }

    public func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        // Never show a surprise prompt on second launch; users opt in explicitly in Caron Preferences.
        false
    }

    // MARK: - Bundle Validation

    private static func inspectBundleConfiguration(bundle: Bundle = .main) -> UpdateAvailabilityInfo {
        guard bundle.bundleURL.pathExtension == "app" else {
            return UpdateAvailabilityInfo(
                isConfigured: false,
                feedURL: nil,
                statusMessage: "Running outside Caron.app bundle — Sparkle auto-updates are inactive."
            )
        }

        let feedURLString = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let parsedFeed = URL(string: feedURLString), parsedFeed.scheme == "https" else {
            return UpdateAvailabilityInfo(
                isConfigured: false,
                feedURL: nil,
                statusMessage: "No HTTPS appcast URL (SUFeedURL) configured in this build."
            )
        }

        let publicKey = (bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let keyData = Data(base64Encoded: publicKey), keyData.count == 32 else {
            return UpdateAvailabilityInfo(
                isConfigured: false,
                feedURL: parsedFeed.absoluteString,
                statusMessage: "Local build without a Sparkle EdDSA public key (SUPublicEDKey). Official signed releases enable verified updates."
            )
        }

        return UpdateAvailabilityInfo(
            isConfigured: true,
            feedURL: parsedFeed.absoluteString,
            statusMessage: ""
        )
    }
}
