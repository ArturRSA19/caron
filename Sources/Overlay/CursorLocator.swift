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

    public init(
        columns: Int? = nil,
        lines: Int? = nil,
        cursorRow: Int? = nil,
        cursorCol: Int? = nil,
        fontWidth: CGFloat = 8.2,
        fontHeight: CGFloat = 16.5
    ) {
        self.columns = columns
        self.lines = lines
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.fontWidth = fontWidth
        self.fontHeight = fontHeight
    }
}

public struct CursorLocationResult: Sendable {
    /// Caret rect in AppKit global screen coordinates (origin at bottom-left of primary screen).
    public let caretRect: CGRect
    /// Bundle ID of the frontmost terminal application.
    public let terminalBundleID: String
    /// True when obtained precisely from Accessibility text-range bounds; false when estimated via fallback.
    public let isExactAX: Bool
}

/// Locates the terminal cursor on screen using macOS Accessibility APIs for Terminal.app and iTerm2,
/// with a window-frame + cursor row/col + font-size fallback.
@MainActor
public final class CursorLocator {
    public static let defaultSupportedTerminals: Set<String> = [
        "com.apple.Terminal",
        "com.googlecode.iterm2",
    ]

    public var enabledTerminalBundleIDs: Set<String>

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

    /// Returns the frontmost terminal's cursor rect in AppKit coordinates, or `nil` if the frontmost
    /// app is not a supported/enabled terminal.
    public func locateCursor(geometryHint: TerminalGeometryHint = TerminalGeometryHint()) -> CursorLocationResult? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              let bundleID = frontApp.bundleIdentifier,
              enabledTerminalBundleIDs.contains(bundleID)
        else {
            return nil
        }

        let pid = frontApp.processIdentifier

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
        if let fallbackAXRect = queryFallbackCaretRect(pid: pid, hint: geometryHint) {
            let appKitRect = convertAXRectToAppKit(fallbackAXRect)
            return CursorLocationResult(
                caretRect: appKitRect,
                terminalBundleID: bundleID,
                isExactAX: false
            )
        }

        return nil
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

    // MARK: - Accessibility Queries

    private func queryAXCaretRect(pid: pid_t) -> CGRect? {
        let appElement = AXUIElementCreateApplication(pid)
        guard let focusedElement = copyFocusedTextElement(from: appElement) else {
            return nil
        }

        let windowFrame = copyWindowFrame(from: appElement)

        // Obtain the selected text range (caret location).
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

        // Try exact caret range first, then adjacent 1-char probe (handles Terminal.app/iTerm2 returning zero-width rect).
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

            // If we probed the character immediately before the caret, anchor at its right edge.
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

        // Prefer the focused AXTextArea bounds if AX is trusted; otherwise fall back to CGWindowList frame.
        var containerFrame: CGRect?
        var topInset: CGFloat = 6
        let leftInset: CGFloat = 8

        if AXIsProcessTrusted() {
            if let textEl = copyFocusedTextElement(from: appElement),
               let frame = copyElementFrame(textEl)
            {
                containerFrame = frame
            } else if let winFrame = copyWindowFrame(from: appElement) {
                containerFrame = winFrame
                topInset = 34 // Title bar + tab bar estimate
            }
        }

        if containerFrame == nil {
            if let cgFrame = queryCGWindowFrame(pid: pid) {
                containerFrame = cgFrame
                topInset = 34
            }
        }

        guard let frame = containerFrame else { return nil }

        let cellWidth: CGFloat
        if let cols = hint.columns, cols > 0 {
            cellWidth = max(6.0, min(14.0, (frame.width - leftInset * 2) / CGFloat(cols)))
        } else {
            cellWidth = hint.fontWidth
        }

        let cellHeight: CGFloat
        if let lines = hint.lines, lines > 0 {
            cellHeight = max(12.0, min(28.0, (frame.height - topInset - 8) / CGFloat(lines)))
        } else {
            cellHeight = hint.fontHeight
        }

        let row = CGFloat(max(1, hint.cursorRow ?? 1) - 1)
        let col = CGFloat(max(1, hint.cursorCol ?? 1) - 1)

        let caretX = min(frame.maxX - 16, frame.minX + leftInset + col * cellWidth)
        let caretY = min(frame.maxY - cellHeight - 4, frame.minY + topInset + row * cellHeight)

        return CGRect(x: caretX, y: caretY, width: max(2, cellWidth), height: cellHeight)
    }

    private func copyFocusedTextElement(from appElement: AXUIElement) -> AXUIElement? {
        var focusedRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        guard status == .success, let focusedRef else { return nil }
        return (focusedRef as! AXUIElement)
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
