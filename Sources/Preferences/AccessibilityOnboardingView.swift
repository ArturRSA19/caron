import AppKit
import Combine
import Overlay
import ShellIntegration
import SwiftUI

/// Onboarding window explaining why Caron requests macOS Accessibility permission
/// and guiding Zsh integration setup.
public struct AccessibilityOnboardingView: View {
    @State private var isTrusted: Bool = CursorLocator.isAccessibilityTrusted()
    @State private var isZshInstalled: Bool = ShellIntegrationManager.isInstalled()
    @State private var statusMessage: String?

    private let timer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()
    private let onDismiss: () -> Void

    public init(onDismiss: @escaping () -> Void) {
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                CaronMarkView()
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Welcome to Caron")
                        .font(.title2.weight(.semibold))
                    Text("Native visual autocomplete for macOS terminals — 100% local, zero telemetry.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            // Step 1: Accessibility Permission
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("1. Accessibility Permission", systemImage: isTrusted ? "checkmark.circle.fill" : "hand.raised.circle.fill")
                        .font(.headline)
                        .foregroundStyle(isTrusted ? .green : .primary)
                    Spacer()
                    Text(isTrusted ? "Granted" : "Required")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill((isTrusted ? Color.green : Color.orange).opacity(0.18))
                        )
                        .foregroundStyle(isTrusted ? .green : .orange)
                }

                Text("Caron uses the macOS Accessibility API strictly to read the cursor screen coordinates in Terminal.app and iTerm2 so the suggestion popup appears right below your cursor. Caron never sends keystrokes or commands over the internet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !isTrusted {
                    HStack(spacing: 10) {
                        Button("Request Permission") {
                            _ = CursorLocator.requestAccessibilityPermission(prompt: true)
                            isTrusted = CursorLocator.isAccessibilityTrusted()
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Open Accessibility Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))

            // Step 2: Zsh Integration
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("2. Zsh Shell Integration", systemImage: isZshInstalled ? "checkmark.circle.fill" : "terminal.fill")
                        .font(.headline)
                        .foregroundStyle(isZshInstalled ? .green : .primary)
                    Spacer()
                    Text(isZshInstalled ? "Installed" : "Not configured")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule().fill((isZshInstalled ? Color.green : Color.secondary).opacity(0.18))
                        )
                        .foregroundStyle(isZshInstalled ? .green : .secondary)
                }

                Text("Run `caron install` in your terminal to back up `~/.zshrc`, preview the exact line to be added, and confirm installation (reversible anytime with `caron uninstall`).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                let plan = ShellIntegrationManager.makeZshInstallPlan()
                Text(plan.snippetToAdd)
                    .font(.system(size: 11.5, design: .monospaced))
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.08)))
                    .textSelection(.enabled)

                if let statusMessage {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))

            Spacer(minLength: 4)

            HStack {
                Text("Tip: Sign dev builds with a fixed Apple Development certificate so macOS preserves Accessibility permission across rebuilds.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer()

                Button(isTrusted ? "Done" : "Continue Anyway") {
                    onDismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 540, height: 470)
        .onReceive(timer) { _ in
            isTrusted = CursorLocator.isAccessibilityTrusted()
            isZshInstalled = ShellIntegrationManager.isInstalled()
        }
    }
}

private struct CaronMarkView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(hex: "#1A2234"), Color(hex: "#0D121D")],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            VStack(spacing: 4) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 15, weight: .heavy))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(hex: "#5EEAD4"), Color(hex: "#38BDF8")],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(hex: "#38BDF8").opacity(0.55))
                    .frame(width: 24, height: 4)
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white.opacity(0.35))
                    .frame(width: 18, height: 3.5)
            }
        }
    }
}
