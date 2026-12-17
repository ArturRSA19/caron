import AppKit
import Foundation
import SpecEngine
import Themes

/// Manages the lifecycle, keyboard navigation state, theme, and screen placement of the overlay popup.
@MainActor
public final class OverlayController {
    public let viewModel: OverlayViewModel
    public let cursorLocator: CursorLocator

    public private(set) var isVisible: Bool = false
    public private(set) var activeSessionId: String?
    public var wrapAroundNavigation: Bool = true

    /// Invoked when the user clicks a suggestion row with the mouse.
    public var onClickSuggestion: ((Suggestion, String) -> Void)?

    private var panel: OverlayPanel?
    private let themeManager: ThemeManager

    public init(themeManager: ThemeManager, cursorLocator: CursorLocator = CursorLocator()) {
        self.themeManager = themeManager
        self.cursorLocator = cursorLocator
        self.viewModel = OverlayViewModel(theme: themeManager.activeTheme)
    }

    public func syncTheme() {
        let theme = themeManager.activeTheme
        viewModel.theme = theme
        panel?.applyTheme(theme)
    }

    /// Shows or updates the overlay for `sessionId`.
    /// Returns `true` if the overlay is visible after the call, `false` if hidden or terminal is unfocused.
    @discardableResult
    /// `preselect`: highlight the first row so Enter uses it (the user is typing a word it completes).
    /// When `false` nothing is highlighted and Enter runs the line exactly as typed; ↓/↑ pick a row.
    public func show(
        suggestions: [Suggestion],
        sessionId: String,
        geometryHint: TerminalGeometryHint = TerminalGeometryHint(),
        preselect: Bool = true
    ) -> Bool {
        guard !suggestions.isEmpty else {
            hide()
            return false
        }

        syncTheme()
        guard let location = cursorLocator.locateCursor(geometryHint: geometryHint) else {
            hide()
            return false
        }

        // Unique ids are required for SwiftUI's ForEach; duplicates make rows render stale content.
        var seenIDs = Set<String>()
        viewModel.suggestions = suggestions.filter { seenIDs.insert($0.id).inserted }
        viewModel.selectedIndex = preselect ? 0 : -1
        // Reset explicit navigation whenever new suggestions replace the menu (Enter only accepts after ↑/↓).
        viewModel.hasUserNavigated = false
        activeSessionId = sessionId

        let panel = ensurePanel()
        let size = computePanelSize(itemCount: suggestions.count)
        let origin = CursorLocator.computePanelOrigin(caretRect: location.caretRect, panelSize: size)

        panel.setFrame(CGRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
        isVisible = true
        return true
    }

    public func hide() {
        panel?.orderOut(nil)
        isVisible = false
        viewModel.suggestions = []
        viewModel.selectedIndex = 0
        viewModel.hasUserNavigated = false
        activeSessionId = nil
    }

    public func moveSelectionUp() {
        guard isVisible, !viewModel.suggestions.isEmpty else { return }
        if viewModel.selectedIndex > 0 {
            viewModel.selectedIndex -= 1
        } else if viewModel.selectedIndex < 0 {
            viewModel.selectedIndex = viewModel.suggestions.count - 1
        } else if wrapAroundNavigation {
            viewModel.selectedIndex = viewModel.suggestions.count - 1
        }
        viewModel.hasUserNavigated = true
    }

    public func moveSelectionDown() {
        guard isVisible, !viewModel.suggestions.isEmpty else { return }
        if viewModel.selectedIndex + 1 < viewModel.suggestions.count {
            viewModel.selectedIndex += 1
        } else if wrapAroundNavigation {
            viewModel.selectedIndex = 0
        }
        viewModel.hasUserNavigated = true
    }

    /// Enter: the highlighted row, or `nil` when nothing is highlighted (the line then runs as typed).
    public func highlightedSuggestion() -> Suggestion? {
        guard isVisible else { return nil }
        return viewModel.selectedSuggestion
    }

    /// Tab: the highlighted row, falling back to the first row when nothing is highlighted.
    public func suggestionForTab() -> Suggestion? {
        guard isVisible else { return nil }
        return viewModel.selectedSuggestion ?? viewModel.suggestions.first
    }

    // MARK: - Private

    private func ensurePanel() -> OverlayPanel {
        if let existing = panel {
            return existing
        }
        let view = OverlayView(viewModel: viewModel) { [weak self] index in
            guard let self,
                  let sid = self.activeSessionId,
                  index >= 0 && index < self.viewModel.suggestions.count
            else { return }
            let item = self.viewModel.suggestions[index]
            self.onClickSuggestion?(item, sid)
        }
        let created = OverlayPanel(rootView: view, theme: viewModel.theme)
        self.panel = created
        return created
    }

    private func computePanelSize(itemCount: Int) -> CGSize {
        let metrics = viewModel.theme.metrics
        let visibleRows = min(max(1, itemCount), metrics.maxVisibleItems)
        let listHeight = CGFloat(visibleRows) * CGFloat(metrics.rowHeight) + 8 + CGFloat(max(0, visibleRows - 1)) * 2
        let footerHeight: CGFloat = 29
        return CGSize(width: CGFloat(metrics.width), height: listHeight + footerHeight)
    }
}
