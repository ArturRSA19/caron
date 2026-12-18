import AppKit
import Foundation
import Observation
import ServiceManagement

/// Normalized representation of `SMAppService.mainApp.status` for UI and unit testing.
public enum LaunchAtLoginStatus: String, Sendable, Equatable {
    case enabled
    case notRegistered
    case requiresApproval
    case notFound

    public var isOnInSystem: Bool {
        self == .enabled
    }
}

/// Injectable backend protocol so `LaunchAtLoginManager` can be tested deterministically
/// without mutating macOS Login Items.
public protocol LaunchAtLoginServiceProtocol: Sendable {
    var isRunningFromAppBundle: Bool { get }
    func currentStatus() -> LaunchAtLoginStatus
    func register() throws
    func unregister() throws
    @MainActor func openSystemSettingsLoginItems()
}

/// Live macOS 13+ backend backed by `SMAppService.mainApp`.
public struct SystemLaunchAtLoginService: LaunchAtLoginServiceProtocol {
    public init() {}

    public var isRunningFromAppBundle: Bool {
        Bundle.main.bundleURL.pathExtension.lowercased() == "app"
    }

    public func currentStatus() -> LaunchAtLoginStatus {
        guard isRunningFromAppBundle else { return .notFound }
        switch SMAppService.mainApp.status {
        case .enabled:
            return .enabled
        case .notRegistered:
            return .notRegistered
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .notFound
        @unknown default:
            return .notFound
        }
    }

    public func register() throws {
        try SMAppService.mainApp.register()
    }

    public func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    @MainActor
    public func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Manages the optional "Open Caron at login" toggle via `SMAppService.mainApp`.
///
/// - Never registers automatically on launch (strictly opt-in / OFF by default).
/// - Always reflects the real macOS Login Items state (including external changes in
///   System Settings -> General -> Login Items and `.requiresApproval`).
@MainActor
@Observable
public final class LaunchAtLoginManager {
    public private(set) var status: LaunchAtLoginStatus
    public private(set) var lastErrorMessage: String?

    private let service: any LaunchAtLoginServiceProtocol

    public init(service: any LaunchAtLoginServiceProtocol = SystemLaunchAtLoginService()) {
        self.service = service
        self.status = service.currentStatus()
    }

    /// Whether the underlying system currently has Caron enabled as a Login Item.
    public var isEnabled: Bool {
        status == .enabled
    }

    /// Whether the user has opted in (either active or awaiting macOS approval in Login Items).
    public var isToggleOn: Bool {
        status == .enabled || status == .requiresApproval
    }

    public var requiresApproval: Bool {
        status == .requiresApproval
    }

    public var isAvailableInCurrentBundle: Bool {
        service.isRunningFromAppBundle
    }

    /// Re-reads the real status from macOS (call on window appear, app activation, and periodic poll).
    public func refresh() {
        status = service.currentStatus()
        if status == .enabled || status == .notRegistered {
            lastErrorMessage = nil
        }
    }

    /// Explicitly registers or unregisters Caron as a macOS Login Item.
    public func setEnabled(_ enabled: Bool) {
        lastErrorMessage = nil
        guard service.isRunningFromAppBundle else {
            status = .notFound
            lastErrorMessage = "Open at login requires running Caron from Caron.app (for example in /Applications)."
            return
        }

        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            status = service.currentStatus()
        } catch {
            // macOS can throw while transitioning to `.requiresApproval`; always inspect real status first.
            status = service.currentStatus()
            if enabled && status == .requiresApproval {
                lastErrorMessage = nil
            } else if !enabled && status == .notRegistered {
                lastErrorMessage = nil
            } else {
                lastErrorMessage = error.localizedDescription
            }
        }
    }

    public func openSystemSettingsLoginItems() {
        service.openSystemSettingsLoginItems()
    }
}
