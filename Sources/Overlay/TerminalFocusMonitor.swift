import AppKit
import ApplicationServices
import Foundation

/// Monitors terminal focus, window movement/resizing, and outside clicks so the overlay
/// hides immediately whenever the user leaves or moves the terminal window.
@MainActor
public final class TerminalFocusMonitor {
    public var onShouldHide: (() -> Void)?
    /// Fired when VS Code's focused UI element changes (e.g. terminal -> editor/sidebar/palette/tab).
    public var onVSCodeFocusChanged: ((pid_t) -> Void)?
    /// Fired when VS Code becomes the frontmost app (and is an enabled terminal).
    public var onVSCodeActivated: ((pid_t) -> Void)?
    /// Fired when VS Code loses frontmost application focus.
    public var onVSCodeDeactivated: (() -> Void)?
    public var enabledTerminalBundleIDs: Set<String> = CursorLocator.defaultSupportedTerminals

    private var workspaceObservers: [NSObjectProtocol] = []
    private var axObserver: AXObserver?
    private var observedPID: pid_t?
    private var observedBundleID: String?
    private var globalClickMonitor: Any?
    private var frontmostTimer: Timer?

    public init() {}

    public func start() {
        let wsCenter = NSWorkspace.shared.notificationCenter

        let appChange = wsCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            let bundleID = app?.bundleIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onShouldHide?()
                if bundleID != CursorLocator.vscodeBundleID {
                    self.onVSCodeDeactivated?()
                } else if let pid, self.enabledTerminalBundleIDs.contains(CursorLocator.vscodeBundleID) {
                    self.onVSCodeActivated?(pid)
                }
                self.updateAXObserver(pid: pid, bundleID: bundleID)
            }
        }

        let appDeactivate = wsCenter.addObserver(
            forName: NSWorkspace.didDeactivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onShouldHide?()
                if bundleID == CursorLocator.vscodeBundleID {
                    self.onVSCodeDeactivated?()
                }
            }
        }

        let spaceChange = wsCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onShouldHide?()
            }
        }

        workspaceObservers = [appChange, appDeactivate, spaceChange]

        // Safety net: some system UI (screenshot previews, Quick Look, Spotlight) takes over the
        // screen without an app-activation notification. Poll the frontmost app cheaply.
        frontmostTimer?.invalidate()
        frontmostTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                if bundleID.map({ !self.enabledTerminalBundleIDs.contains($0) }) ?? true {
                    self.onShouldHide?()
                }
            }
        }

        if let front = NSWorkspace.shared.frontmostApplication {
            if front.bundleIdentifier == CursorLocator.vscodeBundleID,
               enabledTerminalBundleIDs.contains(CursorLocator.vscodeBundleID)
            {
                onVSCodeActivated?(front.processIdentifier)
            }
            updateAXObserver(pid: front.processIdentifier, bundleID: front.bundleIdentifier)
        }
    }

    public func stop() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        for obs in workspaceObservers {
            wsCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        frontmostTimer?.invalidate()
        frontmostTimer = nil
        tearDownAXObserver()
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
    }

    public func refreshObserverForFrontmostApp() {
        if let front = NSWorkspace.shared.frontmostApplication {
            updateAXObserver(pid: front.processIdentifier, bundleID: front.bundleIdentifier)
        }
    }

    private func updateAXObserver(pid: pid_t?, bundleID: String?) {
        guard let pid, let bundleID, enabledTerminalBundleIDs.contains(bundleID) else {
            tearDownAXObserver()
            return
        }
        guard AXIsProcessTrusted() else {
            tearDownAXObserver()
            return
        }
        if observedPID == pid && axObserver != nil {
            return
        }

        tearDownAXObserver()

        var observer: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon else { return }
            let monitor = Unmanaged<TerminalFocusMonitor>.fromOpaque(refcon).takeUnretainedValue()
            let notifName = notification as String
            Task { @MainActor in
                // In VS Code, focus moves inside the window constantly (and Chromium fires extra focus
                // events while rebuilding its tree after Caron re-enables accessibility). Let the
                // coordinator decide whether focus really left the terminal instead of hiding blindly.
                if notifName == kAXFocusedUIElementChangedNotification,
                   monitor.observedBundleID == CursorLocator.vscodeBundleID,
                   let pid = monitor.observedPID
                {
                    monitor.onVSCodeFocusChanged?(pid)
                } else {
                    monitor.onShouldHide?()
                }
            }
        }

        let err = AXObserverCreate(pid, callback, &observer)
        guard err == .success, let observer else { return }

        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var notifications: [String] = [
            kAXMovedNotification,
            kAXResizedNotification,
            kAXFocusedWindowChangedNotification,
            kAXMainWindowChangedNotification,
            kAXWindowMiniaturizedNotification,
        ]
        // In VS Code, moving focus from the integrated terminal to the editor changes the focused
        // UI element within the same window — hide immediately when that happens.
        if bundleID == CursorLocator.vscodeBundleID {
            notifications.append(kAXFocusedUIElementChangedNotification)
        }
        for notif in notifications {
            AXObserverAddNotification(observer, appElement, notif as CFString, refcon)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        self.axObserver = observer
        self.observedPID = pid
        self.observedBundleID = bundleID
    }

    private func tearDownAXObserver() {
        if let observer = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            axObserver = nil
        }
        observedPID = nil
        observedBundleID = nil
    }
}
