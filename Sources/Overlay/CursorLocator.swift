import AppKit
import ApplicationServices
import Foundation

public struct TerminalGeometryHint: Sendable {
    public let columns: Int?
    public let lines: Int?
    public let cursorRow: Int?
    public let cursorCol: Int?
    public let fontWidth: CGFloat
    public let fontHeight: CGFloat
    public let sessionId: String?
    public let weztermPaneId: String?
    public let bufferCursor: Int?

    public init(
        columns: Int? = nil,
        lines: Int? = nil,
        cursorRow: Int? = nil,
        cursorCol: Int? = nil,
        fontWidth: CGFloat = 8.2,
        fontHeight: CGFloat = 16.5,
        sessionId: String? = nil,
        weztermPaneId: String? = nil,
        bufferCursor: Int? = nil
    ) {
        self.columns = columns
        self.lines = lines
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.fontWidth = fontWidth
        self.fontHeight = fontHeight
        self.sessionId = sessionId
        self.weztermPaneId = weztermPaneId
        self.bufferCursor = bufferCursor
    }
}

public struct CursorLocationResult: Sendable {
    /// Caret rect in AppKit global screen coordinates (origin at bottom-left of primary screen).
    public let caretRect: CGRect
    /// Bundle ID of the frontmost terminal application.
    public let terminalBundleID: String
    /// True when obtained precisely from Accessibility text-range bounds; false when estimated via geometry/CLI.
    public let isExactAX: Bool
}

public struct VSCodeAXNodeSnapshot: Sendable, Equatable {
    public let role: String?
    public let description: String?
    public let title: String?
    public let domClasses: [String]
    public let frame: CGRect?

    public init(
        role: String? = nil,
        description: String? = nil,
        title: String? = nil,
        domClasses: [String] = [],
        frame: CGRect? = nil
    ) {
        self.role = role
        self.description = description
        self.title = title
        self.domClasses = domClasses
        self.frame = frame
    }
}

public struct VSCodeCaretResolution: Sendable, Equatable {
    public let caretRect: CGRect
    /// True when read directly from `.xterm-helper-textarea`'s live `_syncTextArea()` cursor cell box;
    /// false when computed from `.xterm-screen` container geometry + DSR `(cursorRow, cursorCol)`.
    public let isDirectTextareaCaret: Bool
}

public enum TerminalSupportTier: String, Sendable, Equatable {
    case supported
    case experimental
}

public struct WezTermPaneMetrics: Sendable, Equatable {
    public let paneId: String
    public let cursorX: Int
    public let cursorY: Int
    public let rows: Int
    public let cols: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let dpi: Double

    public init(
        paneId: String,
        cursorX: Int,
        cursorY: Int,
        rows: Int,
        cols: Int,
        pixelWidth: Int,
        pixelHeight: Int,
        dpi: Double
    ) {
        self.paneId = paneId
        self.cursorX = cursorX
        self.cursorY = cursorY
        self.rows = rows
        self.cols = cols
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.dpi = dpi
    }
}

/// Locates the terminal cursor on screen using macOS Accessibility APIs for Terminal.app and iTerm2,
/// plus dedicated experimental positioning strategies for Ghostty, WezTerm, and VS Code.
@MainActor
public final class CursorLocator {
    public static let terminalAppBundleID = "com.apple.Terminal"
    public static let iTerm2BundleID = "com.googlecode.iterm2"
    public static let ghosttyBundleID = "com.mitchellh.ghostty"
    public static let weztermBundleID = "com.github.wez.wezterm"
    public static let vscodeBundleID = "com.microsoft.VSCode"

    /// Default enabled terminals (VS Code and experimental terminals remain opt-in).
    public static let defaultSupportedTerminals: Set<String> = [
        terminalAppBundleID,
        iTerm2BundleID,
    ]

    public static let experimentalTerminals: Set<String> = [
        ghosttyBundleID,
        weztermBundleID,
        vscodeBundleID,
    ]

    public var enabledTerminalBundleIDs: Set<String>

    private struct CachedWezTermEntry {
        let paneId: String?
        let metrics: WezTermPaneMetrics?
        let baseBufferCursor: Int
        let windowFrame: CGRect
    }

    /// Cached once per prompt per session so `wezterm cli` is NEVER invoked on every keystroke.
    private var weztermPromptCache: [String: CachedWezTermEntry] = [:]
    /// Tracks Electron PIDs where `AXManualAccessibility` is currently enabled by Caron.
    private var enabledManualAXPIDs: Set<pid_t> = []
    /// VS Code PIDs where something other than Caron had already enabled `AXManualAccessibility`.
    private var foreignManualAXPIDs: Set<pid_t> = []
    /// When Caron last turned `AXManualAccessibility` on for each VS Code PID.
    private var manualAXEnabledAt: [pid_t: Date] = [:]
    /// Short-lived cache of the last valid VS Code `.xterm-screen` viewport frame while Electron
    /// rebuilds its AX tree right after transitioning `AXManualAccessibility` from `false` -> `true`.
    private var cachedVSCodeContainer: [pid_t: (frame: CGRect, updatedAt: Date)] = [:]

    public init(enabledTerminalBundleIDs: Set<String> = CursorLocator.defaultSupportedTerminals) {
        self.enabledTerminalBundleIDs = enabledTerminalBundleIDs
    }

    public static func isAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    /// Prompts macOS to display the Accessibility permission dialog if not already granted.
    @discardableResult
    public static func requestAccessibilityPermission(prompt: Bool = true) -> Bool {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    /// Clears cached per-prompt WezTerm CLI geometry for `sessionId` (called on `promptReady` / `commandStart` / `goodbye`).
    public func invalidatePromptGeometryCache(forSession sessionId: String? = nil) {
        if let sessionId {
            weztermPromptCache.removeValue(forKey: sessionId)
        } else {
            weztermPromptCache.removeAll()
        }
    }

    /// Disables `AXManualAccessibility` on VS Code when focus leaves the integrated terminal
    /// (to the editor, sidebar, command palette, or another app), avoiding ongoing Chromium AX tree
    /// maintenance while editing large files. Never disables accessibility if VoiceOver is active.
    public func releaseVSCodeManualAccessibilityIfSafe(pid: pid_t? = nil) {
        guard !enabledManualAXPIDs.isEmpty else { return }
        guard !NSWorkspace.shared.isVoiceOverEnabled else { return }
        guard AXIsProcessTrusted() else { return }

        // Focus events fire while Chromium rebuilds the tree right after enabling; ignore them briefly.
        // Leaving VS Code entirely (pid == nil) always releases.
        if let pid, vscodeAXWarmUpRemaining(pid: pid) != nil {
            return
        }
        let targets: [pid_t] = pid.map { enabledManualAXPIDs.contains($0) ? [$0] : [] } ?? Array(enabledManualAXPIDs)
        for targetPID in targets {
            let appElement = AXUIElementCreateApplication(targetPID)
            _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanFalse)
            enabledManualAXPIDs.remove(targetPID)
        }
    }

    /// Turns `AXManualAccessibility` on for VS Code (if Caron hasn't already, and no other assistive
    /// tool did). Called as soon as VS Code becomes the active app, so Chromium's accessibility tree is
    /// ready by the time the user types in the integrated terminal.
    public func enableVSCodeManualAccessibility(pid: pid_t) {
        guard AXIsProcessTrusted() else { return }
        let appElement = AXUIElementCreateApplication(pid)
        // Always check the real value: VS Code ignores the request while it is still launching,
        // so remembering "already enabled" is not enough.
        var current: CFTypeRef?
        let isOn = AXUIElementCopyAttributeValue(appElement, "AXManualAccessibility" as CFString, &current) == .success
            && (current as? Bool) == true
        if isOn {
            // Turned on by another assistive tool: use it but never turn it off later.
            if !enabledManualAXPIDs.contains(pid) { foreignManualAXPIDs.insert(pid) }
            return
        }
        foreignManualAXPIDs.remove(pid)
        _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        enabledManualAXPIDs.insert(pid)
        manualAXEnabledAt[pid] = Date()
    }

    /// Seconds left in the warm-up window after Caron turned `AXManualAccessibility` on for `pid`
    /// (Chromium's tree is incomplete and focus checks are unreliable then), or nil if not warming up.
    public func vscodeAXWarmUpRemaining(pid: pid_t) -> TimeInterval? {
        guard let enabledAt = manualAXEnabledAt[pid] else { return nil }
        let remaining = Self.vscodeAXWarmUpSeconds - Date().timeIntervalSince(enabledAt)
        return remaining > 0 ? remaining : nil
    }

    public static let vscodeAXWarmUpSeconds: TimeInterval = 1.5

    /// Checks whether VS Code's currently focused AX element is still inside the integrated terminal.
    public func isVSCodeFocusStillInTerminal(pid: pid_t) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let appElement = AXUIElementCreateApplication(pid)
        guard let focused = copyFocusedElement(from: appElement) else { return false }
        let chain = collectVSCodeAncestorSnapshots(startingAt: focused, maxDepth: 8)
        return Self.isVSCodeChainInsideTerminal(chain)
    }

    /// Returns whether `bundleID` should skip `AXBoundsForRange` / `AXSelectedTextRange` queries.
    ///
    /// Ghostty (Issue #9932) hangs for seconds if `AXVisibleCharacterRange` / text-range AX attributes
    /// are probed on large scrollbacks; WezTerm (GPU) and VS Code (Electron/xterm.js) do not expose
    /// per-character AX bounds.
    public static func shouldSkipAXCaretRange(for bundleID: String) -> Bool {
        experimentalTerminals.contains(bundleID)
    }

    /// Returns the frontmost terminal's cursor rect in AppKit coordinates, or `nil` if the frontmost
    /// app is not an enabled terminal (or, for VS Code, when focus is outside the integrated terminal).
    public func locateCursor(geometryHint: TerminalGeometryHint = TerminalGeometryHint()) -> CursorLocationResult? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              let bundleID = frontApp.bundleIdentifier,
              enabledTerminalBundleIDs.contains(bundleID)
        else {
            return nil
        }

        let pid = frontApp.processIdentifier

        switch bundleID {
        case Self.ghosttyBundleID:
            return locateGhosttyCursor(pid: pid, bundleID: bundleID, hint: geometryHint)
        case Self.weztermBundleID:
            return locateWezTermCursor(pid: pid, bundleID: bundleID, hint: geometryHint)
        case Self.vscodeBundleID:
            return locateVSCodeTerminalCursor(pid: pid, bundleID: bundleID, hint: geometryHint)
        default:
            return locateStandardTerminalCursor(pid: pid, bundleID: bundleID, hint: geometryHint)
        }
    }

    /// Computes the optimal screen origin for `panelSize` anchored directly beneath `caretRect`,
    /// flipping above the cursor if there isn't enough vertical space below and clamping to the screen.
    public static func computePanelOrigin(
        caretRect: CGRect,
        panelSize: CGSize,
        verticalGap: CGFloat = 5
    ) -> CGPoint {
        let screen = screenContaining(rect: caretRect) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        // Preferred position: directly below the caret line.
        var originX = caretRect.minX
        var originY = caretRect.minY - panelSize.height - verticalGap

        // Flip above the cursor if the panel would extend below the visible frame (e.g., Dock).
        if originY < visible.minY + 4 {
            let aboveY = caretRect.maxY + verticalGap
            if aboveY + panelSize.height <= visible.maxY - 4 {
                originY = aboveY
            } else {
                originY = visible.minY + 4
            }
        }

        // Clamp horizontally inside the active display's visible frame.
        if originX + panelSize.width > visible.maxX - 8 {
            originX = visible.maxX - panelSize.width - 8
        }
        if originX < visible.minX + 8 {
            originX = visible.minX + 8
        }

        return CGPoint(x: round(originX), y: round(originY))
    }

    // MARK: - Pure Geometry Helpers (Unit-Testable)

    /// Computes a cell-aligned caret rect in AX coordinates (top-left origin) from a container rect
    /// and 1-based `(cursorRow, cursorCol)` + `(columns, lines)` hints.
    public static func computeCellCaretRect(
        containerFrame frame: CGRect,
        hint: TerminalGeometryHint,
        topInset: CGFloat = 6,
        leftInset: CGFloat = 8,
        maxCellWidth: CGFloat = 40.0,
        maxCellHeight: CGFloat = 80.0
    ) -> CGRect {
        let cellWidth: CGFloat
        if let cols = hint.columns, cols > 0 {
            cellWidth = max(4.0, min(maxCellWidth, (frame.width - leftInset * 2) / CGFloat(cols)))
        } else {
            cellWidth = hint.fontWidth
        }

        let cellHeight: CGFloat
        if let lines = hint.lines, lines > 0 {
            let bottomPadding: CGFloat = topInset == 0 ? 0 : 8
            cellHeight = max(8.0, min(maxCellHeight, (frame.height - topInset - bottomPadding) / CGFloat(lines)))
        } else {
            cellHeight = hint.fontHeight
        }

        let row = CGFloat(max(1, hint.cursorRow ?? 1) - 1)
        let col = CGFloat(max(1, hint.cursorCol ?? 1) - 1)

        let caretX = min(frame.maxX - 8, frame.minX + leftInset + col * cellWidth)
        let caretY = min(frame.maxY - cellHeight, frame.minY + topInset + row * cellHeight)
        return CGRect(x: caretX, y: caretY, width: max(2, cellWidth), height: cellHeight)
    }

    /// Parses `wezterm cli list --format json` output and extracts metrics for `paneId` (or the active/first pane).
    public static func parseWezTermPaneJSON(_ data: Data, paneId: String?) -> WezTermPaneMetrics? {
        struct SizeDTO: Decodable {
            let rows: Int
            let cols: Int
            let pixel_width: Int?
            let pixel_height: Int?
            let dpi: Double?
        }
        struct PaneDTO: Decodable {
            let pane_id: Int
            let cursor_x: Int
            let cursor_y: Int
            let is_active: Bool?
            let size: SizeDTO
        }

        guard let panes = try? JSONDecoder().decode([PaneDTO].self, from: data), !panes.isEmpty else {
            return nil
        }

        let chosen: PaneDTO
        if let paneId, let targetInt = Int(paneId), let exact = panes.first(where: { $0.pane_id == targetInt }) {
            chosen = exact
        } else if let active = panes.first(where: { $0.is_active == true }) {
            chosen = active
        } else {
            chosen = panes[0]
        }

        return WezTermPaneMetrics(
            paneId: String(chosen.pane_id),
            cursorX: chosen.cursor_x,
            cursorY: chosen.cursor_y,
            rows: max(1, chosen.size.rows),
            cols: max(1, chosen.size.cols),
            pixelWidth: chosen.size.pixel_width ?? 0,
            pixelHeight: chosen.size.pixel_height ?? 0,
            dpi: chosen.size.dpi ?? 72.0
        )
    }

    /// Computes an AX-space caret rect from cached WezTerm prompt metrics plus in-memory typing delta
    /// (zero extra `wezterm cli` spawns per keystroke).
    public static func computeWezTermCaretRect(
        windowFrame: CGRect,
        metrics: WezTermPaneMetrics,
        cursorDelta: Int,
        topInset: CGFloat = 32,
        leftInset: CGFloat = 8
    ) -> CGRect {
        let cols = max(1, metrics.cols)
        let rows = max(1, metrics.rows)
        let linear = max(0, metrics.cursorY * cols + metrics.cursorX + cursorDelta)
        let row0 = min(rows - 1, linear / cols)
        let col0 = linear % cols

        let contentW = max(100, windowFrame.width - leftInset * 2)
        let contentH = max(60, windowFrame.height - topInset - 8)
        let cellWidth = max(6.0, min(16.0, contentW / CGFloat(cols)))
        let cellHeight = max(12.0, min(32.0, contentH / CGFloat(rows)))

        let caretX = min(windowFrame.maxX - 16, windowFrame.minX + leftInset + CGFloat(col0) * cellWidth)
        let caretY = min(windowFrame.maxY - cellHeight - 4, windowFrame.minY + topInset + CGFloat(row0) * cellHeight)
        return CGRect(x: caretX, y: caretY, width: max(2, cellWidth), height: cellHeight)
    }

    /// Non-terminal VS Code DOM classes that must NEVER trigger Caron (code editor, find widget,
    /// command palette / quick open, Monaco input boxes, suggest widgets).
    private static let vscodeRejectedDOMClasses: Set<String> = [
        "monaco-editor",
        "inputarea",
        "monaco-inputbox",
        "find-widget",
        "quick-input",
        "quick-input-widget",
        "quick-input-box",
        "suggest-widget",
        "search-view",
    ]

    /// Checks AX metadata strings to verify whether a VS Code focused element belongs to the integrated terminal.
    public static func matchesVSCodeTerminalAccessibilityMetadata(
        role: String?,
        description: String?,
        title: String?,
        domClasses: [String]
    ) -> Bool {
        let lowerClasses = domClasses.map { $0.lowercased() }
        if lowerClasses.contains(where: { vscodeRejectedDOMClasses.contains($0) }) {
            return false
        }
        if lowerClasses.contains(where: { $0.contains("xterm") || $0.contains("terminal") }) {
            return true
        }
        let haystacks = [description ?? "", title ?? ""].map { $0.lowercased() }
        if haystacks.contains(where: { $0.contains("terminal") }) {
            return true
        }
        return false
    }

    public static func isVSCodeChainInsideTerminal(_ chain: [VSCodeAXNodeSnapshot]) -> Bool {
        guard !chain.isEmpty else { return false }
        // Reject immediately if the focused node or a close ancestor is a code editor, Find bar, or Quick Open.
        for node in chain.prefix(4) {
            let lowerClasses = node.domClasses.map { $0.lowercased() }
            if lowerClasses.contains(where: { vscodeRejectedDOMClasses.contains($0) }) {
                return false
            }
        }
        return chain.contains {
            matchesVSCodeTerminalAccessibilityMetadata(
                role: $0.role,
                description: $0.description,
                title: $0.title,
                domClasses: $0.domClasses
            )
        }
    }

    /// Resolves the VS Code integrated terminal caret rect (in AX coordinates) from the focused
    /// element's ancestor chain:
    /// 1. Prefers `.xterm-helper-textarea`'s exact live `_syncTextArea()` cursor cell frame when
    ///    it has plausible cell bounds inside the terminal viewport (handles splits, zoom, fontSize,
    ///    scroll, bottom/side/editor-tab, sidebar, and multi-DPI automatically).
    /// 2. Falls back to `.xterm-screen` (exact 0-inset grid rect) + DSR `(cursorRow, cursorCol)`.
    public static func resolveVSCodeTerminalCaretRect(
        ancestorChain chain: [VSCodeAXNodeSnapshot],
        hint: TerminalGeometryHint
    ) -> VSCodeCaretResolution? {
        guard isVSCodeChainInsideTerminal(chain) else { return nil }

        // Select the tightest terminal viewport container (preferring `.xterm-screen` with 0 padding).
        var screenContainer: (frame: CGRect, topInset: CGFloat, leftInset: CGFloat)? = nil
        var xtermContainer: (frame: CGRect, topInset: CGFloat, leftInset: CGFloat)? = nil
        var fallbackContainer: (frame: CGRect, topInset: CGFloat, leftInset: CGFloat)? = nil

        for node in chain {
            guard let frame = node.frame, frame.width > 80 && frame.height > 30 else { continue }
            let classes = Set(node.domClasses.map { $0.lowercased() })
            if classes.contains("xterm-screen") && screenContainer == nil {
                screenContainer = (frame, 0, 0)
            } else if classes.contains("xterm") && xtermContainer == nil {
                xtermContainer = (frame, 0, 0)
            } else if fallbackContainer == nil,
                      frame.width > 120 && frame.height > 60,
                      (classes.contains("terminal-wrapper") || classes.contains("terminal")
                        || matchesVSCodeTerminalAccessibilityMetadata(
                            role: node.role, description: node.description, title: node.title, domClasses: node.domClasses
                        ))
            {
                let isWrapper = classes.contains("terminal-wrapper")
                fallbackContainer = (frame, isWrapper ? 6 : 0, isWrapper ? 10 : 0)
            }
        }

        let bestContainer = screenContainer ?? xtermContainer ?? fallbackContainer

        // Primary path: `.xterm-helper-textarea` live cursor cell box positioned by xterm.js `_syncTextArea()`.
        if let focused = chain.first, let fRect = focused.frame {
            let fClasses = Set(focused.domClasses.map { $0.lowercased() })
            let isHelperTextarea = fClasses.contains("xterm-helper-textarea") || focused.role == "AXTextArea"
            let plausibleCellSize = fRect.width >= 2 && fRect.width <= 64
                && fRect.height >= 8 && fRect.height <= 96
            let insideViewport: Bool
            if let container = bestContainer {
                // Rejects offscreen initial CSS `left: -9999em` or scrolled-out positions.
                insideViewport = container.frame.insetBy(dx: -8, dy: -8).contains(fRect.origin)
            } else {
                insideViewport = fRect.origin.x > -1000 && fRect.origin.y > -1000
            }

            if isHelperTextarea && plausibleCellSize && insideViewport {
                return VSCodeCaretResolution(caretRect: fRect, isDirectTextareaCaret: true)
            }
        }

        // Secondary path: tight `.xterm-screen` / `.xterm` container + DSR `(cursorRow, cursorCol)`.
        guard let container = bestContainer else { return nil }
        let axRect = computeCellCaretRect(
            containerFrame: container.frame,
            hint: hint,
            topInset: container.topInset,
            leftInset: container.leftInset,
            maxCellWidth: 40.0,
            maxCellHeight: 80.0
        )
        return VSCodeCaretResolution(caretRect: axRect, isDirectTextareaCaret: false)
    }

    // MARK: - Terminal-Specific Locators

    private func locateStandardTerminalCursor(
        pid: pid_t,
        bundleID: String,
        hint: TerminalGeometryHint
    ) -> CursorLocationResult? {
        // Primary path: Accessibility API exact caret bounds.
        if AXIsProcessTrusted(), let axCaret = queryAXCaretRect(pid: pid) {
            let appKitRect = convertAXRectToAppKit(axCaret)
            return CursorLocationResult(
                caretRect: appKitRect,
                terminalBundleID: bundleID,
                isExactAX: true
            )
        }

        // Fallback path: terminal window/text-area frame + cursor row/col + font metrics.
        if let fallbackAXRect = queryFallbackCaretRect(pid: pid, hint: hint) {
            let appKitRect = convertAXRectToAppKit(fallbackAXRect)
            return CursorLocationResult(
                caretRect: appKitRect,
                terminalBundleID: bundleID,
                isExactAX: false
            )
        }

        return nil
    }

    /// Ghostty (Experimental): intentionally skips `AXBoundsForRange` / `AXSelectedTextRange` /
    /// `AXVisibleCharacterRange` (Issue #9932) and uses the focused surface frame + safe DSR coordinates.
    private func locateGhosttyCursor(
        pid: pid_t,
        bundleID: String,
        hint: TerminalGeometryHint
    ) -> CursorLocationResult? {
        let appElement = AXUIElementCreateApplication(pid)
        var containerFrame: CGRect?
        var topInset: CGFloat = 6

        if AXIsProcessTrusted() {
            if let focused = copyFocusedElement(from: appElement),
               let frame = copyElementFrame(focused),
               frame.width > 80 && frame.height > 40
            {
                containerFrame = frame
                topInset = 6
            } else if let winFrame = copyWindowFrame(from: appElement) {
                containerFrame = winFrame
                topInset = 32
            }
        }
        if containerFrame == nil, let cgFrame = queryCGWindowFrame(pid: pid) {
            containerFrame = cgFrame
            topInset = 32
        }
        guard let frame = containerFrame else { return nil }

        let axRect = Self.computeCellCaretRect(containerFrame: frame, hint: hint, topInset: topInset, leftInset: 8)
        return CursorLocationResult(
            caretRect: convertAXRectToAppKit(axRect),
            terminalBundleID: bundleID,
            isExactAX: false
        )
    }

    /// WezTerm (Experimental): queries `wezterm cli list --format json` AT MOST ONCE PER PROMPT
    /// (cached per session with <= 30 ms timeout) and applies in-memory column delta while typing;
    /// falls back to AX window frame + DSR if WezTerm CLI is unavailable.
    private func locateWezTermCursor(
        pid: pid_t,
        bundleID: String,
        hint: TerminalGeometryHint
    ) -> CursorLocationResult? {
        let appElement = AXUIElementCreateApplication(pid)
        let windowFrame: CGRect?
        if AXIsProcessTrusted(), let axWin = copyWindowFrame(from: appElement) {
            windowFrame = axWin
        } else {
            windowFrame = queryCGWindowFrame(pid: pid)
        }
        guard let winFrame = windowFrame else { return nil }

        let cacheKey = hint.sessionId ?? "wezterm-default"
        let currentCursor = hint.bufferCursor ?? 0
        let entry: CachedWezTermEntry

        if let cached = weztermPromptCache[cacheKey],
           cached.paneId == hint.weztermPaneId,
           cached.windowFrame == winFrame
        {
            entry = cached
        } else {
            let fetched = runWezTermCLIList(paneId: hint.weztermPaneId, timeoutMs: 30)
            let newEntry = CachedWezTermEntry(
                paneId: hint.weztermPaneId,
                metrics: fetched,
                baseBufferCursor: currentCursor,
                windowFrame: winFrame
            )
            weztermPromptCache[cacheKey] = newEntry
            entry = newEntry
        }

        if let metrics = entry.metrics {
            let delta = currentCursor - entry.baseBufferCursor
            let axRect = Self.computeWezTermCaretRect(
                windowFrame: winFrame,
                metrics: metrics,
                cursorDelta: delta,
                topInset: 32,
                leftInset: 8
            )
            return CursorLocationResult(
                caretRect: convertAXRectToAppKit(axRect),
                terminalBundleID: bundleID,
                isExactAX: false
            )
        }

        // Fallback to DSR cell geometry when `wezterm cli` is absent or timed out.
        let axRect = Self.computeCellCaretRect(containerFrame: winFrame, hint: hint, topInset: 32, leftInset: 8)
        return CursorLocationResult(
            caretRect: convertAXRectToAppKit(axRect),
            terminalBundleID: bundleID,
            isExactAX: false
        )
    }

    /// VS Code integrated terminal (Experimental, opt-in / disabled by default):
    /// enables `AXManualAccessibility` on demand while typing in the terminal (and releases it when
    /// focus leaves to the editor), prefers `.xterm-helper-textarea`'s exact `_syncTextArea()` cursor
    /// cell rect, and falls back cleanly to `.xterm-screen` (0-inset) + safe DSR.
    private func locateVSCodeTerminalCursor(
        pid: pid_t,
        bundleID: String,
        hint: TerminalGeometryHint
    ) -> CursorLocationResult? {
        guard AXIsProcessTrusted() else { return nil }

        let appElement = AXUIElementCreateApplication(pid)
        enableVSCodeManualAccessibility(pid: pid)

        guard let focused = copyFocusedElement(from: appElement) else {
            // Brief grace fallback if Chromium is still spinning up its AX tree right after `false -> true`.
            if let cached = cachedVSCodeContainer[pid], Date().timeIntervalSince(cached.updatedAt) < 2.0 {
                let axRect = Self.computeCellCaretRect(
                    containerFrame: cached.frame,
                    hint: hint,
                    topInset: 0,
                    leftInset: 0,
                    maxCellWidth: 40.0,
                    maxCellHeight: 80.0
                )
                return CursorLocationResult(
                    caretRect: convertAXRectToAppKit(axRect),
                    terminalBundleID: bundleID,
                    isExactAX: false
                )
            }
            return nil
        }

        let chain = collectVSCodeAncestorSnapshots(startingAt: focused, maxDepth: 10)
        guard let resolved = Self.resolveVSCodeTerminalCaretRect(ancestorChain: chain, hint: hint) else {
            // Focus is inside VS Code's code editor, sidebar, Find widget, or Command Palette: no popup.
            // Accessibility stays on while VS Code is frontmost so returning to the terminal is instant
            // (Chromium needs ~1.5 s to rebuild its tree after re-enabling); it is released when VS Code
            // stops being the active app.
            return nil
        }

        // Refresh short-lived container cache for fast recovery when toggling AX back on.
        if let screenNode = chain.first(where: {
            let classes = Set($0.domClasses.map { $0.lowercased() })
            return (classes.contains("xterm-screen") || classes.contains("xterm"))
                && ($0.frame?.width ?? 0) > 80 && ($0.frame?.height ?? 0) > 30
        }), let frame = screenNode.frame {
            cachedVSCodeContainer[pid] = (frame, Date())
        }

        return CursorLocationResult(
            caretRect: convertAXRectToAppKit(resolved.caretRect),
            terminalBundleID: bundleID,
            isExactAX: resolved.isDirectTextareaCaret
        )
    }

    private func collectVSCodeAncestorSnapshots(
        startingAt element: AXUIElement,
        maxDepth: Int
    ) -> [VSCodeAXNodeSnapshot] {
        var result: [VSCodeAXNodeSnapshot] = []
        result.reserveCapacity(maxDepth)
        var current: AXUIElement? = element
        var depth = 0
        while let el = current, depth < maxDepth {
            result.append(
                VSCodeAXNodeSnapshot(
                    role: copyStringAttribute(el, kAXRoleAttribute),
                    description: copyStringAttribute(el, kAXDescriptionAttribute),
                    title: copyStringAttribute(el, kAXTitleAttribute),
                    domClasses: copyStringArrayAttribute(el, "AXDOMClassList"),
                    frame: copyElementFrame(el)
                )
            )
            current = copyParentElement(el)
            depth += 1
        }
        return result
    }

    // MARK: - WezTerm CLI Runner (Strict <= 30ms Timeout)

    private func runWezTermCLIList(paneId: String?, timeoutMs: Int) -> WezTermPaneMetrics? {
        let candidates = [
            "/opt/homebrew/bin/wezterm",
            "/usr/local/bin/wezterm",
            "/Applications/WezTerm.app/Contents/MacOS/wezterm",
        ]
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return nil
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = ["cli", "list", "--format", "json"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while proc.isRunning && Date() < deadline {
            usleep(1_000) // 1 ms slice, max ~30 ms total
        }
        if proc.isRunning {
            proc.terminate()
            return nil
        }
        guard proc.terminationStatus == 0 else { return nil }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        return Self.parseWezTermPaneJSON(data, paneId: paneId)
    }

    // MARK: - Accessibility Queries

    private func queryAXCaretRect(pid: pid_t) -> CGRect? {
        let appElement = AXUIElementCreateApplication(pid)
        guard let focusedElement = copyFocusedElement(from: appElement) else {
            return nil
        }

        let windowFrame = copyWindowFrame(from: appElement)

        var rangeValueRef: CFTypeRef?
        let rangeStatus = AXUIElementCopyAttributeValue(
            focusedElement,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeValueRef
        )
        guard rangeStatus == .success, let rangeRef = rangeValueRef else {
            return nil
        }

        var selectedRange = CFRange(location: 0, length: 0)
        guard CFGetTypeID(rangeRef) == AXValueGetTypeID(),
              AXValueGetValue(rangeRef as! AXValue, .cfRange, &selectedRange)
        else {
            return nil
        }

        let candidates: [CFRange] = [
            selectedRange,
            CFRange(location: max(0, selectedRange.location - 1), length: 1),
            CFRange(location: selectedRange.location, length: 1),
        ]

        for (idx, candidate) in candidates.enumerated() {
            var mutableRange = candidate
            guard let param = AXValueCreate(.cfRange, &mutableRange) else { continue }
            var boundsRef: CFTypeRef?
            let boundsStatus = AXUIElementCopyParameterizedAttributeValue(
                focusedElement,
                kAXBoundsForRangeParameterizedAttribute as CFString,
                param,
                &boundsRef
            )
            guard boundsStatus == .success,
                  let bRef = boundsRef,
                  CFGetTypeID(bRef) == AXValueGetTypeID()
            else {
                continue
            }

            var rect = CGRect.zero
            guard AXValueGetValue(bRef as! AXValue, .cgRect, &rect) else { continue }
            guard rect.height > 2 && rect.height < 200 else { continue }
            guard !(rect.origin.x == 0 && rect.origin.y == 0 && rect.width == 0) else { continue }

            if idx == 1 && selectedRange.location > 0 {
                rect.origin.x = rect.maxX
                rect.size.width = 2
            }

            if let winFrame = windowFrame, !winFrame.insetBy(dx: -20, dy: -20).contains(rect.origin) {
                continue
            }

            return rect
        }

        return nil
    }

    private func queryFallbackCaretRect(pid: pid_t, hint: TerminalGeometryHint) -> CGRect? {
        let appElement = AXUIElementCreateApplication(pid)

        var containerFrame: CGRect?
        var topInset: CGFloat = 6

        if AXIsProcessTrusted() {
            if let textEl = copyFocusedElement(from: appElement),
               let frame = copyElementFrame(textEl)
            {
                containerFrame = frame
            } else if let winFrame = copyWindowFrame(from: appElement) {
                containerFrame = winFrame
                topInset = 34
            }
        }

        if containerFrame == nil, let cgFrame = queryCGWindowFrame(pid: pid) {
            containerFrame = cgFrame
            topInset = 34
        }

        guard let frame = containerFrame else { return nil }
        return Self.computeCellCaretRect(containerFrame: frame, hint: hint, topInset: topInset, leftInset: 8)
    }

    private func copyFocusedElement(from appElement: AXUIElement) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        guard status == .success, let focusedRef else { return nil }
        return (focusedRef as! AXUIElement)
    }

    private func copyParentElement(_ element: AXUIElement) -> AXUIElement? {
        var parentRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentRef)
        guard status == .success, let parentRef else { return nil }
        return (parentRef as! AXUIElement)
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let str = ref as? String
        else {
            return nil
        }
        return str
    }

    private func copyStringArrayAttribute(_ element: AXUIElement, _ attribute: String) -> [String] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let arr = ref as? [String]
        else {
            return []
        }
        return arr
    }

    private func copyWindowFrame(from appElement: AXUIElement) -> CGRect? {
        var windowRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &windowRef
        )
        guard status == .success, let windowRef else { return nil }
        return copyElementFrame(windowRef as! AXUIElement)
    }

    private func copyElementFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, CFGetTypeID(posVal) == AXValueGetTypeID(),
              let sizeVal = sizeRef, CFGetTypeID(sizeVal) == AXValueGetTypeID()
        else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0
        else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }

    private func queryCGWindowFrame(pid: pid_t) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]
        else {
            return nil
        }

        for info in list {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == pid,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width > 100 && rect.height > 60
            else {
                continue
            }
            return rect
        }
        return nil
    }

    /// Converts AX coordinates (top-left of primary screen, Y downwards) to AppKit global coordinates
    /// (bottom-left of primary screen, Y upwards).
    private func convertAXRectToAppKit(_ axRect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.screens
            .first(where: { $0.frame.origin == .zero })?
            .frame.height ?? NSScreen.main?.frame.height ?? 900
        let appKitY = primaryHeight - axRect.origin.y - axRect.size.height
        return CGRect(x: axRect.origin.x, y: appKitY, width: axRect.size.width, height: axRect.size.height)
    }

    private static func screenContaining(rect: CGRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first(where: { $0.frame.contains(center) })
            ?? NSScreen.screens.first(where: { $0.frame.intersects(rect) })
    }
}
