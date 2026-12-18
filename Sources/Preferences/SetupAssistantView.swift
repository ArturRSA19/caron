import AppKit
import Combine
import Observation
import Overlay
import Parser
import ShellIntegration
import SwiftUI

// MARK: - Accessibility Stale Signature Detector

public enum AccessibilityPermissionState: Sendable, Equatable {
    case granted
    case staleSignature(reason: String)
    case notGranted
}

/// Pure, unit-testable detector for the common macOS case where Caron appears toggled ON
/// in System Settings -> Accessibility, yet `AXIsProcessTrusted()` is false because the app
/// was replaced by a build with a different code signature / CDHash.
public enum AccessibilityStaleDetector {
    public static func evaluate(
        isTrusted: Bool,
        currentSignature: CodeSignatureReport?,
        lastTrustedHash: String?,
        hasPriorInstallArtifacts: Bool
    ) -> AccessibilityPermissionState {
        if isTrusted {
            return .granted
        }

        if let lastHash = lastTrustedHash, !lastHash.isEmpty {
            if let currentHash = currentSignature?.cdHashHex, currentHash != lastHash {
                return .staleSignature(
                    reason: "Caron was replaced with a build that has a different code signature. macOS may still show Caron switched ON in Accessibility, but that entry belongs to the previous build."
                )
            }
            if currentSignature?.kind == .adhoc {
                return .staleSignature(
                    reason: "This build uses an ad-hoc signature, which changes on every build and invalidates the previous macOS Accessibility entry."
                )
            }
        }

        if hasPriorInstallArtifacts && (currentSignature?.kind == .adhoc || currentSignature?.kind == .unsigned) {
            return .staleSignature(
                reason: "An existing Caron setup was found, and this build is ad-hoc/unsigned. If Caron already appears toggled ON in Accessibility, macOS is ignoring that stale entry."
            )
        }

        return .notGranted
    }
}

// MARK: - Live Test Monitor (Step 4)

/// Observes live completion popups during Step 4 without ever recording command buffers or secrets.
@MainActor
@Observable
public final class SetupLiveTestMonitor {
    public private(set) var didReceiveSuggestion: Bool = false
    public private(set) var lastShellName: String? = nil
    public private(set) var lastSuggestionCount: Int = 0
    public private(set) var matchedGitCommand: Bool = false

    public init() {}

    public func recordSuggestionShown(shell: String, command: String?, suggestionCount: Int) {
        guard suggestionCount > 0 else { return }
        didReceiveSuggestion = true
        lastShellName = shell
        lastSuggestionCount = suggestionCount
        if command == "git" {
            matchedGitCommand = true
        }
    }

    public func reset() {
        didReceiveSuggestion = false
        lastShellName = nil
        lastSuggestionCount = 0
        matchedGitCommand = false
    }
}

// MARK: - Setup Assistant Steps

public enum SetupAssistantStep: Int, CaseIterable, Identifiable {
    case accessibility = 0
    case shells = 1
    case terminals = 2
    case liveTest = 3
    case startup = 4

    public var id: Int { rawValue }

    public var shortTitle: String {
        switch self {
        case .accessibility: return "Accessibility"
        case .shells: return "Shells"
        case .terminals: return "Terminals"
        case .liveTest: return "Test"
        case .startup: return "Startup"
        }
    }

    public var systemImage: String {
        switch self {
        case .accessibility: return "hand.raised.circle"
        case .shells: return "terminal"
        case .terminals: return "macwindow"
        case .liveTest: return "sparkles"
        case .startup: return "power"
        }
    }
}

// MARK: - 5-Step Setup Assistant View

/// Interactive first-run (and re-openable) Setup Assistant guiding macOS users through
/// Accessibility permission, shell hooks, terminal configuration, live testing, and Launch at Login.
public struct SetupAssistantView: View {
    @Bindable var preferencesStore: PreferencesStore
    @Bindable var launchAtLogin: LaunchAtLoginManager
    @Bindable var liveTestMonitor: SetupLiveTestMonitor
    let onPreferencesChanged: () -> Void
    let onAccessibilityGranted: () -> Void
    let onOpenPreferences: () -> Void
    let onFinish: () -> Void

    @State private var currentStep: SetupAssistantStep = .accessibility

    // Step 1: Accessibility
    @State private var isTrusted: Bool = CursorLocator.isAccessibilityTrusted()
    @State private var currentSignature: CodeSignatureReport = CodeSignatureInspector.inspectCurrentBundle()
    @State private var showManualResetSteps: Bool = false

    // Step 2: Shells
    @State private var detectedShells: [DetectedShellInfo] = []
    @State private var selectedShells: Set<ShellKind> = []
    @State private var installedShells: Set<ShellKind> = []
    @State private var shellInstallFeedback: [ShellKind: String] = [:]
    @State private var shellInstallError: String?

    // Step 3: Terminals
    @State private var vscodeInstalled: Bool = false
    @State private var vscodeReport: VSCodeConfigReport = VSCodeConfigInspector.inspect()
    @State private var copiedVSCodeSettings: Bool = false

    // Step 5: Updates consent (nil = no option pre-selected)
    @State private var updateConsentSelection: Bool? = nil

    private let timer = Timer.publish(every: 1.0, on: .main, in: .common).autoconnect()
    private let appDidBecomeActive = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)

    public init(
        preferencesStore: PreferencesStore,
        launchAtLogin: LaunchAtLoginManager,
        liveTestMonitor: SetupLiveTestMonitor,
        onPreferencesChanged: @escaping () -> Void,
        onAccessibilityGranted: @escaping () -> Void,
        onOpenPreferences: @escaping () -> Void,
        onFinish: @escaping () -> Void
    ) {
        self.preferencesStore = preferencesStore
        self.launchAtLogin = launchAtLogin
        self.liveTestMonitor = liveTestMonitor
        self.onPreferencesChanged = onPreferencesChanged
        self.onAccessibilityGranted = onAccessibilityGranted
        self.onOpenPreferences = onOpenPreferences
        self.onFinish = onFinish
    }

    private var accessibilityState: AccessibilityPermissionState {
        let hasPriorSetup = !installedShells.isEmpty
            || FileManager.default.fileExists(atPath: ShellIntegrationManager.defaultConfigDirectory().path)
        return AccessibilityStaleDetector.evaluate(
            isTrusted: isTrusted,
            currentSignature: currentSignature,
            lastTrustedHash: preferencesStore.preferences.lastTrustedSignatureHash,
            hasPriorInstallArtifacts: hasPriorSetup
        )
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerView
            Divider()
            stepProgressBar
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch currentStep {
                    case .accessibility:
                        accessibilityStepView
                    case .shells:
                        shellsStepView
                    case .terminals:
                        terminalsStepView
                    case .liveTest:
                        liveTestStepView
                    case .startup:
                        startupStepView
                    }
                }
                .padding(22)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            footerNavigationBar
        }
        .frame(width: 660, height: 570)
        .onAppear {
            refreshAllStates(initialSelection: true)
        }
        .onReceive(timer) { _ in
            pollLiveStates()
        }
        .onReceive(appDidBecomeActive) { _ in
            pollLiveStates()
            vscodeReport = VSCodeConfigInspector.inspect()
        }
    }

    // MARK: - Header & Stepper

    private var headerView: some View {
        HStack(spacing: 14) {
            CaronMarkView()
                .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("Caron Setup Assistant")
                    .font(.title2.weight(.semibold))
                Text("Native visual autocomplete for macOS terminals — local-first, zero telemetry.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
    }

    private var stepProgressBar: some View {
        HStack(spacing: 6) {
            ForEach(SetupAssistantStep.allCases) { step in
                let isCurrent = step == currentStep
                let isComplete = isStepComplete(step)
                Button {
                    currentStep = step
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isComplete ? "checkmark.circle.fill" : step.systemImage)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(isComplete ? Color.green : (isCurrent ? Color.accentColor : Color.secondary))
                        Text("\(step.rawValue + 1). \(step.shortTitle)")
                            .font(.caption.weight(isCurrent ? .semibold : .regular))
                            .foregroundStyle(isCurrent ? Color.primary : Color.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(isCurrent ? Color.accentColor.opacity(0.14) : Color.clear)
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func isStepComplete(_ step: SetupAssistantStep) -> Bool {
        switch step {
        case .accessibility: return isTrusted
        case .shells: return !installedShells.isEmpty
        case .terminals: return !preferencesStore.preferences.enabledTerminals.isEmpty
        case .liveTest: return liveTestMonitor.didReceiveSuggestion
        case .startup: return preferencesStore.preferences.hasCompletedSetupAssistant
        }
    }

    // MARK: - Step 1: Accessibility

    private var accessibilityStepView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Step 1 — Accessibility Permission", systemImage: isTrusted ? "checkmark.circle.fill" : "hand.raised.circle.fill")
                    .font(.headline)
                    .foregroundStyle(isTrusted ? Color.green : Color.primary)
                Spacer()
                statusPill(
                    title: isTrusted ? "Granted" : (isStaleAccessibility ? "Needs Refresh" : "Required"),
                    color: isTrusted ? .green : .orange
                )
            }

            Text("Caron uses the macOS Accessibility API strictly to read the screen coordinates of your terminal cursor so the suggestion menu appears directly underneath it. Caron never logs keystrokes or sends commands over the network.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if isTrusted {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title3)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Accessibility permission is active.")
                            .font(.callout.weight(.semibold))
                        Text("You're ready to configure your shell hook in the next step.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.12)))
            } else {
                HStack(spacing: 10) {
                    Button("Request Permission") {
                        _ = CursorLocator.requestAccessibilityPermission(prompt: true)
                        pollLiveStates()
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Open Accessibility Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                }

                Text("Caron detects permission automatically as soon as you turn the switch ON — no restart needed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if case .staleSignature(let reason) = accessibilityState {
                    staleSignatureCallout(reason: reason)
                } else {
                    DisclosureGroup(
                        "Already toggled ON in Settings, but still showing Required?",
                        isExpanded: $showManualResetSteps
                    ) {
                        staleSignatureInstructions
                            .padding(.top, 6)
                    }
                    .font(.callout)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))
                }
            }
        }
    }

    private var isStaleAccessibility: Bool {
        if case .staleSignature = accessibilityState { return true }
        return false
    }

    private func staleSignatureCallout(reason: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Existing Accessibility entry appears stale", systemImage: "exclamationmark.triangle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.orange)

            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            staleSignatureInstructions
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.12)))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.orange.opacity(0.35), lineWidth: 1)
        )
    }

    private var staleSignatureInstructions: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("When Caron.app is replaced by a build with a different signature, toggling the switch off/on is not enough. To refresh macOS trust:")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("1. Open System Settings → Privacy & Security → Accessibility.")
            Text("2. Select Caron in the list and click the minus (−) button to remove it.")
            Text("3. Click plus (+) and add \(Bundle.main.bundlePath), then confirm the toggle is ON.")
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Step 2: Shells

    private var shellsStepView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Step 2 — Shell Integration", systemImage: "terminal.fill")
                    .font(.headline)
                Spacer()
                if !installedShells.isEmpty {
                    statusPill(title: "\(installedShells.count) configured", color: .green)
                }
            }

            Text("Choose which shells Caron should configure. Caron creates a timestamped backup of each config file first, appends only the previewed block at the end, and leaves unchecked shells untouched.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                ForEach(detectedShells, id: \.shell) { info in
                    shellRow(for: info)
                }
            }

            let previewPlans = selectedShells
                .sorted(by: { $0.rawValue < $1.rawValue })
                .map { makePlanForAssistant(shell: $0) }

            if !previewPlans.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Preview of changes")
                        .font(.subheadline.weight(.semibold))

                    ForEach(previewPlans, id: \.shell) { plan in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("\(plan.shell.rawValue.capitalized) → \(abbreviatingHome(plan.configFileURL.path))")
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Text(plan.alreadyInstalled ? "Updates managed block" : "Appends at end of file")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text(plan.snippetToAdd)
                                .font(.system(size: 11, design: .monospaced))
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.08)))
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            HStack(spacing: 12) {
                Button("Install Selected Shells") {
                    installSelectedShells()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedShells.isEmpty)

                if let shellInstallError {
                    Text(shellInstallError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
    }

    private func shellRow(for info: DetectedShellInfo) -> some View {
        let isInstalled = installedShells.contains(info.shell)
        let canSelect = info.isSupported
        let binding = Binding<Bool>(
            get: { selectedShells.contains(info.shell) },
            set: { checked in
                if checked {
                    selectedShells.insert(info.shell)
                } else {
                    selectedShells.remove(info.shell)
                }
            }
        )

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle("", isOn: binding)
                    .labelsHidden()
                    .disabled(!canSelect)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(info.shell.rawValue.capitalized)
                            .font(.callout.weight(.semibold))
                        if let ver = info.version, let bin = info.binaryPath {
                            Text("\(ver) (\(bin))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Not installed")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let note = info.note {
                        Text(note)
                            .font(.caption)
                            .foregroundStyle(info.isSupported ? Color.secondary : Color.orange)
                    }
                    if let feedback = shellInstallFeedback[info.shell] {
                        Text(feedback)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }

                Spacer()

                if isInstalled {
                    statusPill(title: "Installed", color: .green)
                } else if !info.isSupported {
                    statusPill(title: info.binaryPath == nil ? "Not found" : "Unsupported", color: .secondary)
                } else {
                    statusPill(title: "Available", color: .blue)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.45)))
    }

    // MARK: - Step 3: Terminals

    private var terminalsStepView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Step 3 — Supported Terminals", systemImage: "macwindow")
                .font(.headline)

            Text("Caron works out of the box in Terminal.app and iTerm2 with exact Accessibility cursor positioning.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 8) {
                terminalCard(
                    title: "Terminal.app",
                    subtitle: "Supported — exact Accessibility cursor coordinates",
                    bundleID: CursorLocator.terminalAppBundleID
                )
                terminalCard(
                    title: "iTerm2",
                    subtitle: "Supported — exact Accessibility cursor coordinates",
                    bundleID: CursorLocator.iTerm2BundleID
                )
            }

            if vscodeInstalled {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text("Visual Studio Code (Integrated Terminal)")
                                    .font(.callout.weight(.semibold))
                                statusPill(title: "Experimental", color: .orange)
                            }
                            Text("Detected in your Applications folder.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: terminalBinding(for: CursorLocator.vscodeBundleID))
                            .labelsHidden()
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        if vscodeReport.hasDoublePopupConflict {
                            Label(
                                "VS Code's built-in terminal suggestions (terminal.integrated.suggest.enabled) are ON by default and will show a second popup on top of Caron.",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Label(
                                "Your VS Code settings already disable built-in terminal suggestions.",
                                systemImage: "checkmark.circle.fill"
                            )
                            .font(.caption)
                            .foregroundStyle(.green)
                        }

                        Text("Caron never edits your VS Code settings.json automatically. Copy and paste these keys into User Settings (JSON) if you enable VS Code:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(VSCodeConfigReport.recommendedSettingsSnippet)
                            .font(.system(size: 11, design: .monospaced))
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.08)))
                            .textSelection(.enabled)

                        HStack(spacing: 8) {
                            Button(copiedVSCodeSettings ? "Copied!" : "Copy Recommended VS Code Settings") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(
                                    VSCodeConfigReport.recommendedSettingsSnippet,
                                    forType: .string
                                )
                                copiedVSCodeSettings = true
                            }
                            .controlSize(.small)

                            Button("Re-check") {
                                vscodeReport = VSCodeConfigInspector.inspect()
                                copiedVSCodeSettings = false
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))
            }

            Text("Ghostty and WezTerm can also be enabled anytime in Preferences → Terminals.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func terminalCard(title: String, subtitle: String, bundleID: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.callout.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: terminalBinding(for: bundleID))
                .labelsHidden()
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.45)))
    }

    private func terminalBinding(for bundleID: String) -> Binding<Bool> {
        Binding(
            get: { preferencesStore.preferences.enabledTerminals.contains(bundleID) },
            set: { enabled in
                var list = preferencesStore.preferences.enabledTerminals
                if enabled {
                    if !list.contains(bundleID) { list.append(bundleID) }
                } else {
                    list.removeAll { $0 == bundleID }
                }
                preferencesStore.preferences.enabledTerminals = list
                onPreferencesChanged()
            }
        )
    }

    // MARK: - Step 4: Live Test

    private var liveTestStepView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Step 4 — Try It Live", systemImage: liveTestMonitor.didReceiveSuggestion ? "checkmark.circle.fill" : "sparkles")
                    .font(.headline)
                    .foregroundStyle(liveTestMonitor.didReceiveSuggestion ? Color.green : Color.primary)
                Spacer()
                statusPill(
                    title: liveTestMonitor.didReceiveSuggestion ? "Working!" : "Waiting",
                    color: liveTestMonitor.didReceiveSuggestion ? .green : .blue
                )
            }

            Text("Open a new terminal window (so your updated shell config loads) and type:")
                .font(.callout)
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Text("git ")
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.10)))
                Text("(including the trailing space)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Open Terminal.app") {
                    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: CursorLocator.terminalAppBundleID) {
                        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                    }
                }
                .buttonStyle(.bordered)
            }

            if liveTestMonitor.didReceiveSuggestion {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title2)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(liveTestMonitor.matchedGitCommand
                             ? "Confirmed! Caron delivered git suggestions."
                             : "Confirmed! Caron delivered live suggestions.")
                            .font(.callout.weight(.semibold))
                        Text("Received \(liveTestMonitor.lastSuggestionCount) suggestions in \(liveTestMonitor.lastShellName ?? "your terminal"). Everything is connected.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Test Again") {
                        liveTestMonitor.reset()
                    }
                    .controlSize(.small)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.12)))
            } else {
                HStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Listening for your first autocomplete popup…")
                            .font(.callout.weight(.medium))
                        Text("Tip: If you already had a terminal open, open a brand-new tab/window or run `source ~/.zshrc` first.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))

                if !isTrusted {
                    Label("Accessibility permission is still not granted (Step 1), so the popup cannot position yet.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    // MARK: - Step 5: Launch at Login & Finish

    private var startupStepView: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Step 5 — Open at Login & Ready to Go", systemImage: "power")
                .font(.headline)

            VStack(alignment: .leading, spacing: 10) {
                Toggle("Open Caron automatically when you log in to macOS", isOn: Binding(
                    get: { launchAtLogin.isToggleOn },
                    set: { launchAtLogin.setEnabled($0) }
                ))
                .disabled(!launchAtLogin.isAvailableInCurrentBundle)

                Text("Optional and off by default. You can change this anytime in Preferences → General or System Settings → General → Login Items.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if launchAtLogin.requiresApproval {
                    HStack {
                        Label("Requires approval in System Settings → General → Login Items.", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Open Login Items…") {
                            launchAtLogin.openSystemSettingsLoginItems()
                        }
                        .controlSize(.small)
                    }
                } else if !launchAtLogin.isAvailableInCurrentBundle {
                    Text("Available when running Caron from Caron.app (e.g. /Applications/Caron.app).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let err = launchAtLogin.lastErrorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))

            VStack(alignment: .leading, spacing: 10) {
                Text("Check for updates automatically?")
                    .font(.subheadline.weight(.semibold))

                Text("Caron fetches only the signed release list (appcast.xml) from GitHub. No data about your Mac, terminal, or commands is ever sent. You can always check manually from the menu bar or change this in Preferences → General.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button {
                        updateConsentSelection = true
                        preferencesStore.preferences.automaticallyChecksForUpdates = true
                        preferencesStore.preferences.hasAnsweredUpdateConsent = true
                        onPreferencesChanged()
                    } label: {
                        Label(
                            "Check Automatically",
                            systemImage: updateConsentSelection == true ? "checkmark.circle.fill" : "arrow.triangle.2.circlepath"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(updateConsentSelection == true ? .accentColor : nil)

                    Button {
                        updateConsentSelection = false
                        preferencesStore.preferences.automaticallyChecksForUpdates = false
                        preferencesStore.preferences.hasAnsweredUpdateConsent = true
                        onPreferencesChanged()
                    } label: {
                        Label(
                            "Keep Off (Manual Only)",
                            systemImage: updateConsentSelection == false ? "checkmark.circle.fill" : "hand.raised"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(updateConsentSelection == false ? .accentColor : nil)
                }

                if let choice = updateConsentSelection {
                    Text(choice
                         ? "Automatic checks enabled. Caron will notify you when a signed update is available."
                         : "Automatic checks kept off. You can still use \"Check for Updates…\" in the menu bar anytime.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))

            VStack(alignment: .leading, spacing: 6) {
                Text("Keyboard Controls")
                    .font(.subheadline.weight(.semibold))
                keyHintRow("Tab", "Complete highlighted (or top) suggestion")
                keyHintRow("Enter", "Run command — or complete highlighted word & run")
                keyHintRow("↑ / ↓", "Move selection (empty line keeps shell history)")
                keyHintRow("Esc", "Close popup immediately (~10 ms)")
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.45)))

            HStack {
                Text("You can reopen this Setup Assistant anytime from the Caron menu bar icon.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Open Preferences…") {
                    onOpenPreferences()
                }
                .controlSize(.small)
            }
        }
    }

    private func keyHintRow(_ key: String, _ desc: String) -> some View {
        HStack(spacing: 10) {
            Text(key)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .frame(width: 56, alignment: .center)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.10)))
            Text(desc)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Footer Navigation

    private var footerNavigationBar: some View {
        HStack {
            if currentStep.rawValue > 0 {
                Button("Back") {
                    if let prev = SetupAssistantStep(rawValue: currentStep.rawValue - 1) {
                        currentStep = prev
                    }
                }
            }

            Spacer()

            if currentStep == .startup {
                Button("Finish") {
                    preferencesStore.preferences.hasCompletedSetupAssistant = true
                    preferencesStore.preferences.hasAnsweredUpdateConsent = true
                    onPreferencesChanged()
                    onFinish()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button("Next") {
                    if let next = SetupAssistantStep(rawValue: currentStep.rawValue + 1) {
                        currentStep = next
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    // MARK: - Helpers & Actions

    private func statusPill(title: String, color: Color) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.16)))
            .foregroundStyle(color)
    }

    private func abbreviatingHome(_ path: String) -> String {
        let home = ShellIntegrationManager.resolveHomeDirectory().path
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func makePlanForAssistant(shell: ShellKind) -> ShellInstallPlan {
        let cliPath: String?
        if shell == .zsh {
            cliPath = nil
        } else {
            let bundled = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("caron").path
            cliPath = bundled.flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
        }
        return ShellIntegrationManager.makeInstallPlan(for: shell, cliBinaryPath: cliPath)
    }

    private func installSelectedShells() {
        shellInstallError = nil
        if let exeDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            ShellIntegrationManager.linkHelperCLI(executableDirectory: exeDir)
        }

        for shell in selectedShells.sorted(by: { $0.rawValue < $1.rawValue }) {
            let plan = makePlanForAssistant(shell: shell)
            do {
                let result = try ShellIntegrationManager.install(plan: plan)
                installedShells.insert(shell)
                if let backup = result.backupURL {
                    shellInstallFeedback[shell] = "Installed! Backup: \(abbreviatingHome(backup.path))"
                } else {
                    shellInstallFeedback[shell] = "Installed in \(abbreviatingHome(plan.configFileURL.path))"
                }
            } catch {
                shellInstallError = "Failed for \(shell.rawValue): \(error.localizedDescription)"
            }
        }
    }

    private func refreshAllStates(initialSelection: Bool) {
        currentSignature = CodeSignatureInspector.inspectCurrentBundle()
        detectedShells = ShellKind.allCases.map { ShellIntegrationManager.detectShellInfo(for: $0) }
        installedShells = Set(ShellKind.allCases.filter { ShellIntegrationManager.isInstalled(shell: $0) })

        if initialSelection {
            let envShellName = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
                .lastPathComponent.lowercased()
            let currentShell = ShellKind(rawValue: envShellName) ?? .zsh
            if let info = detectedShells.first(where: { $0.shell == currentShell }),
               info.isSupported,
               !installedShells.contains(currentShell)
            {
                selectedShells.insert(currentShell)
            }
        }

        vscodeInstalled = (NSWorkspace.shared.urlForApplication(withBundleIdentifier: CursorLocator.vscodeBundleID) != nil)
            || FileManager.default.fileExists(atPath: "/Applications/Visual Studio Code.app")
        vscodeReport = VSCodeConfigInspector.inspect()
        if preferencesStore.preferences.hasAnsweredUpdateConsent {
            updateConsentSelection = preferencesStore.preferences.automaticallyChecksForUpdates
        } else {
            updateConsentSelection = nil
        }
        pollLiveStates()
    }

    private func pollLiveStates() {
        let nowTrusted = CursorLocator.isAccessibilityTrusted()
        let becameTrusted = !isTrusted && nowTrusted
        isTrusted = nowTrusted

        if nowTrusted, let hash = currentSignature.cdHashHex,
           preferencesStore.preferences.lastTrustedSignatureHash != hash
        {
            preferencesStore.preferences.lastTrustedSignatureHash = hash
        }
        if becameTrusted {
            onAccessibilityGranted()
        }

        launchAtLogin.refresh()
    }
}

private struct CaronMarkView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(hex: "#1A2234"), Color(hex: "#0D121D")],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            VStack(spacing: 3.5) {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .heavy))
                    .foregroundStyle(
                        LinearGradient(
                            colors: [Color(hex: "#5EEAD4"), Color(hex: "#38BDF8")],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color(hex: "#38BDF8").opacity(0.55))
                    .frame(width: 22, height: 3.5)
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.white.opacity(0.35))
                    .frame(width: 16, height: 3)
            }
        }
    }
}
