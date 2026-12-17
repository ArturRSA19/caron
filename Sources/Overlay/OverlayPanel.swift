import AppKit
import SwiftUI
import Themes

/// Borderless, non-activating floating NSPanel with native macOS blur and rounded corners.
/// Never steals keyboard focus from Terminal.app or iTerm2.
@MainActor
public final class OverlayPanel: NSPanel {
    private let effectView: NSVisualEffectView

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public init<Content: View>(rootView: Content, theme: CaronTheme) {
        self.effectView = NSVisualEffectView()

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: theme.metrics.width, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        // `.floating` (not `.popUpMenu`) so system UI such as screenshot previews stays above the popup.
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle, .transient]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isMovable = false
        isMovableByWindowBackground = false
        animationBehavior = .none

        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.masksToBounds = true
        effectView.autoresizingMask = [.width, .height]

        let hosting = NSHostingView(rootView: rootView)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(hosting)

        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effectView.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
        ])

        contentView = effectView
        applyTheme(theme)
    }

    public func applyTheme(_ theme: CaronTheme) {
        effectView.material = theme.nsVisualEffectMaterial
        effectView.layer?.cornerRadius = CGFloat(theme.metrics.cornerRadius)
        alphaValue = CGFloat(theme.metrics.opacity)
        appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
    }
}
