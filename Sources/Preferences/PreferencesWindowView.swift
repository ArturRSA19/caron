import AppKit
import Combine
import Overlay
import ShellIntegration
import SpecEngine
import SwiftUI
import Themes

public enum PreferencesTab: String, CaseIterable, Identifiable {
    case general = "General"
    case appearance = "Themes"
    case shortcuts = "Shortcuts"
    case terminals = "Terminals"
    case commands = "Commands"

    public var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintpalette"
        case .shortcuts: return "keyboard"
        case .terminals: return "apple.terminal"
        case .commands: return "list.bullet.rectangle"
        }
    }
}

/// Full macOS SwiftUI Preferences window with live theme color/geometry editor,
/// real `OverlayView` preview, shortcuts, terminal toggles, and per-command controls.
public struct PreferencesWindowView: View {
    /// Smallest content size where every tab fits without clipping (Themes: 450 pt editor column +
    /// 540 pt live preview, plus tab and window padding).
    public static let minimumContentSize = CGSize(width: 1060, height: 600)
    /// Size the window opens at when the screen has room for it.
    public static let preferredContentSize = CGSize(width: 1120, height: 700)

    @Bindable var preferencesStore: PreferencesStore
    @Bindable var themeManager: ThemeManager
    let availableCommands: [SpecCommandEntry]
    let updateInfo: UpdateAvailabilityInfo
    let launchAtLogin: LaunchAtLoginManager
    let onPreferencesChanged: () -> Void
    let onClearCache: () -> Void
    let onResetFrecency: () -> Void
    let onOpenOnboarding: () -> Void
    let onCheckForUpdates: () -> Void

    @State private var selectedTab: PreferencesTab = .appearance

    public init(
        preferencesStore: PreferencesStore,
        themeManager: ThemeManager,
        availableCommands: [SpecCommandEntry],
        updateInfo: UpdateAvailabilityInfo = .unconfigured,
        launchAtLogin: LaunchAtLoginManager = LaunchAtLoginManager(),
        onPreferencesChanged: @escaping () -> Void,
        onClearCache: @escaping () -> Void,
        onResetFrecency: @escaping () -> Void,
        onOpenOnboarding: @escaping () -> Void,
        onCheckForUpdates: @escaping () -> Void = {}
    ) {
        self.preferencesStore = preferencesStore
        self.themeManager = themeManager
        self.availableCommands = availableCommands
        self.updateInfo = updateInfo
        self.launchAtLogin = launchAtLogin
        self.onPreferencesChanged = onPreferencesChanged
        self.onClearCache = onClearCache
        self.onResetFrecency = onResetFrecency
        self.onOpenOnboarding = onOpenOnboarding
        self.onCheckForUpdates = onCheckForUpdates
    }

    public var body: some View {
        TabView(selection: $selectedTab) {
            GeneralTabView(
                preferencesStore: preferencesStore,
                specCount: availableCommands.count,
                updateInfo: updateInfo,
                launchAtLogin: launchAtLogin,
                onPreferencesChanged: onPreferencesChanged,
                onClearCache: onClearCache,
                onResetFrecency: onResetFrecency,
                onOpenOnboarding: onOpenOnboarding,
                onCheckForUpdates: onCheckForUpdates
            )
            .tabItem { Label(PreferencesTab.general.rawValue, systemImage: PreferencesTab.general.icon) }
            .tag(PreferencesTab.general)

            AppearanceTabView(
                preferencesStore: preferencesStore,
                themeManager: themeManager,
                onPreferencesChanged: onPreferencesChanged
            )
            .tabItem { Label(PreferencesTab.appearance.rawValue, systemImage: PreferencesTab.appearance.icon) }
            .tag(PreferencesTab.appearance)

            ShortcutsTabView(
                preferencesStore: preferencesStore,
                onPreferencesChanged: onPreferencesChanged
            )
            .tabItem { Label(PreferencesTab.shortcuts.rawValue, systemImage: PreferencesTab.shortcuts.icon) }
            .tag(PreferencesTab.shortcuts)

            TerminalsTabView(
                preferencesStore: preferencesStore,
                onPreferencesChanged: onPreferencesChanged
            )
            .tabItem { Label(PreferencesTab.terminals.rawValue, systemImage: PreferencesTab.terminals.icon) }
            .tag(PreferencesTab.terminals)

            CommandsTabView(
                preferencesStore: preferencesStore,
                availableCommands: availableCommands,
                onPreferencesChanged: onPreferencesChanged
            )
            .tabItem { Label(PreferencesTab.commands.rawValue, systemImage: PreferencesTab.commands.icon) }
            .tag(PreferencesTab.commands)
        }
        .padding(16)
        .frame(minWidth: PreferencesWindowView.minimumContentSize.width, minHeight: PreferencesWindowView.minimumContentSize.height)
    }
}

// MARK: - 1. General Tab

private struct GeneralTabView: View {
    @Bindable var preferencesStore: PreferencesStore
    let specCount: Int
    let updateInfo: UpdateAvailabilityInfo
    @Bindable var launchAtLogin: LaunchAtLoginManager
    let onPreferencesChanged: () -> Void
    let onClearCache: () -> Void
    let onResetFrecency: () -> Void
    let onOpenOnboarding: () -> Void
    let onCheckForUpdates: () -> Void

    @State private var isTrusted: Bool = CursorLocator.isAccessibilityTrusted()
    @State private var isZshInstalled: Bool = ShellIntegrationManager.isInstalled(shell: .zsh)
    @State private var isBashInstalled: Bool = ShellIntegrationManager.isInstalled(shell: .bash)
    @State private var isFishInstalled: Bool = ShellIntegrationManager.isInstalled(shell: .fish)
    @State private var feedbackText: String?

    private let timer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()
    private let appDidBecomeActive = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLogin.isToggleOn },
            set: { launchAtLogin.setEnabled($0) }
        )
    }

    var body: some View {
        Form {
            Section("Autocomplete") {
                Toggle("Enable Caron Autocomplete", isOn: $preferencesStore.preferences.isEnabled)
                    .onChange(of: preferencesStore.preferences.isEnabled) { _, _ in
                        onPreferencesChanged()
                    }

                Toggle("Open Caron at login", isOn: launchAtLoginBinding)
                    .disabled(!launchAtLogin.isAvailableInCurrentBundle)

                if launchAtLogin.requiresApproval {
                    HStack(alignment: .center, spacing: 10) {
                        Label(
                            "Approval required in System Settings → General → Login Items.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.orange)
                        Spacer()
                        Button("Open Login Items…") {
                            launchAtLogin.openSystemSettingsLoginItems()
                        }
                        .controlSize(.small)
                    }
                } else if !launchAtLogin.isAvailableInCurrentBundle {
                    Text("Available when running Caron from Caron.app (e.g. in /Applications).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if let errorMsg = launchAtLogin.lastErrorMessage {
                    Text(errorMsg)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                LabeledContent("Loaded Completion Specs") {
                    Text("\(specCount) commands (withfig/autocomplete, local JavaScriptCore)")
                        .foregroundStyle(.secondary)
                }
            }

            Section("System Integration") {
                LabeledContent("Accessibility Permission") {
                    HStack(spacing: 10) {
                        Label(
                            isTrusted ? "Granted" : "Not Granted",
                            systemImage: isTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(isTrusted ? .green : .orange)
                        Button("Setup Assistant…") {
                            onOpenOnboarding()
                        }
                    }
                }

                LabeledContent("Shell Hooks") {
                    VStack(alignment: .trailing, spacing: 6) {
                        HStack(spacing: 12) {
                            shellBadge("Zsh", installed: isZshInstalled)
                            shellBadge("Bash 4.3+", installed: isBashInstalled)
                            shellBadge("Fish 3.6+", installed: isFishInstalled)
                        }
                        HStack(spacing: 8) {
                            Button("Copy Zsh Install") {
                                copyInstallCommand(shell: "zsh")
                            }
                            .controlSize(.small)
                            Button("Copy Bash Install") {
                                copyInstallCommand(shell: "bash")
                            }
                            .controlSize(.small)
                            Button("Copy Fish Install") {
                                copyInstallCommand(shell: "fish")
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            Section("Updates (Optional)") {
                Toggle("Automatically check for updates (Sparkle)", isOn: $preferencesStore.preferences.automaticallyChecksForUpdates)
                    .onChange(of: preferencesStore.preferences.automaticallyChecksForUpdates) { _, _ in
                        preferencesStore.preferences.hasAnsweredUpdateConsent = true
                        onPreferencesChanged()
                    }

                HStack(spacing: 12) {
                    Button("Check for Updates Now") {
                        onCheckForUpdates()
                    }
                    .disabled(!updateInfo.isConfigured)

                    if let feedURL = updateInfo.feedURL, updateInfo.isConfigured {
                        Text("EdDSA-verified appcast")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .help(feedURL)
                    }
                }

                if !updateInfo.statusMessage.isEmpty {
                    Text(updateInfo.statusMessage)
                        .font(.caption)
                        .foregroundStyle(updateInfo.isConfigured ? Color.secondary : Color.orange)
                }

                Text("Disabled by default. Update checks are the only optional network request in Caron: they fetch only the EdDSA-signed appcast XML and send no telemetry, system profile, or command data.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Privacy & Local Storage") {
                Text("Everything else runs 100% locally on your Mac. Caron sends zero telemetry, never logs command buffers, and blocks network commands inside spec generators.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    Button("Clear Generator & Icon Cache") {
                        onClearCache()
                        feedbackText = "Cleared generator and Finder icon caches."
                    }
                    Button("Reset Local Usage Ranking") {
                        onResetFrecency()
                        feedbackText = "Cleared local frecency history."
                    }
                    Button("Copy Diagnostics") {
                        let report = CaronDoctor.collect(options: DoctorOptions(
                            runningAppBundleURL: Bundle.main.bundleURL,
                            runningAppVersion: CaronBuildInfo.version,
                            runningAppAccessibilityTrusted: CursorLocator.isAccessibilityTrusted(),
                            lastUpdateCheckDate: UserDefaults.standard.object(forKey: "SULastCheckTime") as? Date
                        ))
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report.formattedText(), forType: .string)
                        feedbackText = "Copied sanitized diagnostics (`caron doctor`) to clipboard — no personal paths or command data."
                    }
                }

                if let feedbackText {
                    Text(feedbackText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            launchAtLogin.refresh()
        }
        .onReceive(appDidBecomeActive) { _ in
            launchAtLogin.refresh()
            isTrusted = CursorLocator.isAccessibilityTrusted()
        }
        .onReceive(timer) { _ in
            isTrusted = CursorLocator.isAccessibilityTrusted()
            isZshInstalled = ShellIntegrationManager.isInstalled(shell: .zsh)
            isBashInstalled = ShellIntegrationManager.isInstalled(shell: .bash)
            isFishInstalled = ShellIntegrationManager.isInstalled(shell: .fish)
            launchAtLogin.refresh()
        }
    }

    private func shellBadge(_ title: String, installed: Bool) -> some View {
        Label(title, systemImage: installed ? "checkmark.circle.fill" : "circle.dashed")
            .font(.caption)
            .foregroundStyle(installed ? .green : .secondary)
    }

    private func copyInstallCommand(shell: String) {
        let cmd = "\(Bundle.main.bundlePath)/Contents/MacOS/caron install --shell \(shell)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        feedbackText = "Copied `caron install --shell \(shell)` to clipboard."
    }
}

// MARK: - 2. Appearance & Themes Tab (Live Editor + Real OverlayView Preview)

private struct AppearanceTabView: View {
    @Bindable var preferencesStore: PreferencesStore
    @Bindable var themeManager: ThemeManager
    let onPreferencesChanged: () -> Void

    @State private var editingThemeID: String = ""
    @State private var draft: CaronTheme = ThemeManager.fallbackDarkTheme
    @State private var hasUnsavedEdits: Bool = false
    @State private var previewViewModel: OverlayViewModel = OverlayViewModel(theme: ThemeManager.fallbackDarkTheme)
    @State private var previewDarkBackdrop: Bool = true
    @State private var showDuplicateSheet: Bool = false
    @State private var duplicateName: String = ""
    @State private var statusBanner: String?

    private static let suggestedFonts: [String] = [
        "SF Mono",
        "Menlo",
        "Monaco",
        "Courier New",
        "JetBrains Mono",
        "Fira Code",
        "SF Pro",
    ]

    static let editorColumnWidth: CGFloat = 450
    /// Room for the preview header (title + two toggles) and a 440 pt wide popup with its margins.
    static let previewColumnMinWidth: CGFloat = 540

    var body: some View {
        // Fixed columns instead of a draggable HSplitView: the split view placed the divider so the
        // preview column was narrower than its content, which then got clipped on the left.
        HStack(alignment: .top, spacing: 0) {
            // Left column: Theme selection + color/typography/metric controls
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    themeModeSection
                    Divider()
                    themeSelectorAndActions
                    Divider()
                    colorEditorSection
                    Divider()
                    typographyAndMetricsSection
                }
                .padding(12)
            }
            .frame(width: Self.editorColumnWidth)

            Divider()

            // Right column: Live interactive preview using the real OverlayView
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Live Preview")
                        .font(.headline)
                    Spacer()
                    Toggle("Dark Terminal", isOn: $previewDarkBackdrop)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    Toggle("Pre-select Row", isOn: Binding(
                        get: { previewViewModel.selectedIndex >= 0 },
                        set: { preselect in
                            previewViewModel.selectedIndex = preselect ? 0 : -1
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }

                TerminalPreviewBackdrop(
                    darkBackdrop: previewDarkBackdrop,
                    previewViewModel: previewViewModel
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                HStack(spacing: 10) {
                    if let statusBanner {
                        Text(statusBanner)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if hasUnsavedEdits {
                        Label("Unsaved changes to \"\(draft.name)\"", systemImage: "pencil.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        Text("Click any row in the preview to inspect its footer description.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if hasUnsavedEdits {
                        Button("Discard") {
                            loadThemeIntoEditor(id: editingThemeID)
                            statusBanner = "Discarded unsaved changes."
                        }
                    }

                    Button("Save Theme") {
                        saveDraft()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasUnsavedEdits)
                }
            }
            .padding(12)
            .frame(minWidth: Self.previewColumnMinWidth, maxWidth: .infinity)
        }
        .onAppear {
            initializePreviewSuggestions()
            let initialID = themeManager.activeTheme.id
            loadThemeIntoEditor(id: initialID)
            previewDarkBackdrop = draft.isDark
        }
        .onChange(of: draft) { _, newDraft in
            previewViewModel.theme = newDraft
            if let saved = themeManager.theme(withID: newDraft.id) {
                hasUnsavedEdits = (saved != newDraft)
            } else {
                hasUnsavedEdits = true
            }
            if themeManager.activeTheme.id == newDraft.id {
                themeManager.applyLiveTheme(newDraft)
                onPreferencesChanged()
            }
        }
        .sheet(isPresented: $showDuplicateSheet) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Duplicate Theme as Custom JSON")
                    .font(.headline)
                TextField("New theme name", text: $duplicateName)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("Cancel") { showDuplicateSheet = false }
                    Button("Create") {
                        createDuplicateTheme()
                        showDuplicateSheet = false
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(duplicateName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 340)
        }
    }

    private var themeModeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Appearance Mode")
                .font(.headline)

            Picker("Mode", selection: $preferencesStore.preferences.themeMode) {
                Text("Automatic (macOS Light/Dark)").tag(ThemeSelectionMode.automatic)
                Text("Manual").tag(ThemeSelectionMode.manual)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: preferencesStore.preferences.themeMode) { _, _ in
                onPreferencesChanged()
            }

            if preferencesStore.preferences.themeMode == .automatic {
                HStack {
                    Text("Light mode:")
                        .frame(width: 86, alignment: .leading)
                    Picker("", selection: $preferencesStore.preferences.lightThemeID) {
                        ForEach(themeManager.availableThemes) { theme in
                            Text(theme.name).tag(theme.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: preferencesStore.preferences.lightThemeID) { _, _ in
                        onPreferencesChanged()
                    }
                }
                HStack {
                    Text("Dark mode:")
                        .frame(width: 86, alignment: .leading)
                    Picker("", selection: $preferencesStore.preferences.darkThemeID) {
                        ForEach(themeManager.availableThemes) { theme in
                            Text(theme.name).tag(theme.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: preferencesStore.preferences.darkThemeID) { _, _ in
                        onPreferencesChanged()
                    }
                }
            } else {
                HStack {
                    Text("Active theme:")
                        .frame(width: 86, alignment: .leading)
                    Picker("", selection: $preferencesStore.preferences.manualThemeID) {
                        ForEach(themeManager.availableThemes) { theme in
                            Text(theme.name).tag(theme.id)
                        }
                    }
                    .labelsHidden()
                    .onChange(of: preferencesStore.preferences.manualThemeID) { _, newID in
                        onPreferencesChanged()
                        loadThemeIntoEditor(id: newID)
                    }
                }
            }
        }
    }

    private var themeSelectorAndActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Theme Editor")
                    .font(.headline)
                Spacer()
                Button("Open JSON Folder") {
                    openThemesFolder()
                }
                .controlSize(.small)
            }

            HStack {
                Picker("Editing", selection: $editingThemeID) {
                    ForEach(themeManager.availableThemes) { theme in
                        let suffix = themeManager.hasUserOverride(themeID: theme.id)
                            ? (themeManager.isBuiltIn(themeID: theme.id) ? " (Edited)" : " (Custom)")
                            : ""
                        Text("\(theme.name)\(suffix)").tag(theme.id)
                    }
                }
                .onChange(of: editingThemeID) { _, newID in
                    loadThemeIntoEditor(id: newID)
                    previewDarkBackdrop = draft.isDark
                }
            }

            HStack(spacing: 8) {
                Button("Duplicate…") {
                    duplicateName = "\(draft.name) Copy"
                    showDuplicateSheet = true
                }
                .controlSize(.small)

                if themeManager.isBuiltIn(themeID: editingThemeID) {
                    Button("Reset to Factory") {
                        resetCurrentTheme()
                    }
                    .controlSize(.small)
                    .disabled(!themeManager.hasUserOverride(themeID: editingThemeID) && !hasUnsavedEdits)
                } else {
                    Button("Delete Theme", role: .destructive) {
                        deleteCurrentCustomTheme()
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private var colorEditorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Colors")
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                colorRow("Background", hex: $draft.colors.background)
                colorRow("Footer", hex: $draft.colors.footerBackground)
                colorRow("Selection", hex: $draft.colors.selection)
                colorRow("Selection Border", hex: $draft.colors.selectionBorder)
                colorRow("Primary Text", hex: $draft.colors.primaryText)
                colorRow("Secondary Args", hex: $draft.colors.secondaryText)
                colorRow("Description", hex: $draft.colors.descriptionText)
                colorRow("Panel Border", hex: $draft.colors.border)
                colorRow("Accent", hex: $draft.colors.accent)
                colorRow("Match Highlight", hex: $draft.colors.matchHighlight)
            }
        }
    }

    @ViewBuilder
    private func colorRow(_ label: String, hex: Binding<String>) -> some View {
        GridRow {
            Text(label)
                .font(.callout)
                .frame(width: 122, alignment: .leading)

            ColorPicker(
                "",
                selection: Binding(
                    get: { Color(hex: hex.wrappedValue) },
                    set: { newColor in
                        hex.wrappedValue = newColor.toHexString(includeAlpha: true)
                    }
                ),
                supportsOpacity: true
            )
            .labelsHidden()

            Text(hex.wrappedValue)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 82, alignment: .leading)
        }
    }

    private var typographyAndMetricsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Typography & Window Geometry")
                .font(.headline)

            HStack {
                Text("Font Family")
                    .frame(width: 112, alignment: .leading)
                Picker("", selection: $draft.typography.fontFamily) {
                    ForEach(Self.suggestedFonts, id: \.self) { font in
                        Text(font).tag(font)
                    }
                    if !Self.suggestedFonts.contains(draft.typography.fontFamily) {
                        Text(draft.typography.fontFamily).tag(draft.typography.fontFamily)
                    }
                }
                .labelsHidden()
            }

            HStack {
                Text("Appearance")
                    .frame(width: 112, alignment: .leading)
                Picker("", selection: $draft.appearance) {
                    Text("Dark").tag("dark")
                    Text("Light").tag("light")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            HStack {
                Text("Blur Material")
                    .frame(width: 112, alignment: .leading)
                Picker("", selection: $draft.blurMaterial) {
                    Text("Popover").tag("popover")
                    Text("HUD Window").tag("hudWindow")
                    Text("Menu").tag("menu")
                    Text("Sidebar").tag("sidebar")
                }
                .labelsHidden()
            }

            sliderRow("Font Size", value: $draft.typography.fontSize, range: 11...18, step: 0.5, format: "%.1f pt")
            sliderRow("Corner Radius", value: $draft.metrics.cornerRadius, range: 0...20, step: 1, format: "%.0f pt")
            sliderRow("Width", value: $draft.metrics.width, range: 340...560, step: 10, format: "%.0f pt")
            sliderRow("Row Height", value: $draft.metrics.rowHeight, range: 22...36, step: 1, format: "%.0f pt")
            sliderRow("Opacity", value: $draft.metrics.opacity, range: 0.65...1.0, step: 0.01, format: "%.0f%%", multiplier: 100)

            HStack {
                Text("Visible Rows")
                    .frame(width: 112, alignment: .leading)
                Stepper(value: $draft.metrics.maxVisibleItems, in: 4...12) {
                    Text("\(draft.metrics.maxVisibleItems) items")
                        .font(.system(size: 12, design: .monospaced))
                }
            }
        }
    }

    private func sliderRow(
        _ title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        format: String,
        multiplier: Double = 1
    ) -> some View {
        HStack {
            Text(title)
                .frame(width: 112, alignment: .leading)
            Slider(value: value, in: range, step: step)
            Text(String(format: format, value.wrappedValue * multiplier))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .trailing)
        }
    }

    private func loadThemeIntoEditor(id: String) {
        let resolved = themeManager.theme(withID: id) ?? themeManager.activeTheme
        editingThemeID = resolved.id
        draft = resolved
        previewViewModel.theme = resolved
        hasUnsavedEdits = false
        statusBanner = nil
    }

    private func saveDraft() {
        do {
            try themeManager.saveTheme(draft)
            hasUnsavedEdits = false
            onPreferencesChanged()
            statusBanner = "Saved \"\(draft.name)\" to JSON."
        } catch {
            statusBanner = "Save failed: \(error.localizedDescription)"
        }
    }

    private func resetCurrentTheme() {
        do {
            try themeManager.resetBuiltInTheme(id: editingThemeID)
            loadThemeIntoEditor(id: editingThemeID)
            onPreferencesChanged()
            statusBanner = "Restored factory defaults for \"\(draft.name)\"."
        } catch {
            statusBanner = "Reset failed: \(error.localizedDescription)"
        }
    }

    private func deleteCurrentCustomTheme() {
        let targetID = editingThemeID
        do {
            try themeManager.deleteCustomTheme(id: targetID)
            if preferencesStore.preferences.manualThemeID == targetID {
                preferencesStore.preferences.manualThemeID = "caron-slate"
            }
            if preferencesStore.preferences.lightThemeID == targetID {
                preferencesStore.preferences.lightThemeID = "caron-mist"
            }
            if preferencesStore.preferences.darkThemeID == targetID {
                preferencesStore.preferences.darkThemeID = "caron-slate"
            }
            onPreferencesChanged()
            loadThemeIntoEditor(id: themeManager.activeTheme.id)
            statusBanner = "Deleted custom theme."
        } catch {
            statusBanner = "Delete failed: \(error.localizedDescription)"
        }
    }

    private func createDuplicateTheme() {
        do {
            let created = try themeManager.duplicateTheme(draft, newName: duplicateName)
            preferencesStore.preferences.themeMode = .manual
            preferencesStore.preferences.manualThemeID = created.id
            onPreferencesChanged()
            loadThemeIntoEditor(id: created.id)
            statusBanner = "Created custom theme \"\(created.name)\"."
        } catch {
            statusBanner = "Duplicate failed: \(error.localizedDescription)"
        }
    }

    private func openThemesFolder() {
        guard let dir = themeManager.userThemesDirectoryURL() else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    private func initializePreviewSuggestions() {
        let homeURL = ShellIntegrationManager.resolveHomeDirectory()
        let sampleFolderURL = FileManager.default.fileExists(atPath: homeURL.appendingPathComponent("Applications").path)
            ? homeURL.appendingPathComponent("Applications")
            : nil

        previewViewModel.suggestions = [
            Suggestion(
                displayName: "status",
                expectedArgs: "[pathspec...]",
                description: "Show the working tree status",
                kind: .subcommand,
                matchedRanges: [0..<2]
            ),
            Suggestion(
                displayName: "push",
                expectedArgs: "[remote] [branch]",
                description: "Update remote refs along with associated objects",
                kind: .subcommand
            ),
            Suggestion(
                displayName: "Projects/",
                description: "Folder",
                kind: .folder,
                fileURL: sampleFolderURL,
                finderTags: [
                    FinderTag(name: "Work", colorIndex: 4),
                    FinderTag(name: "Active", colorIndex: 2),
                ]
            ),
            Suggestion(
                displayName: "main",
                description: "Current branch",
                kind: .branch
            ),
            Suggestion(
                displayName: "build",
                description: "swift build -c release",
                kind: .script
            ),
            Suggestion(
                displayName: "--force-with-lease",
                expectedArgs: "[refname]",
                description: "Protect remote ref against unexpected updates",
                kind: .option
            ),
        ]
        previewViewModel.selectedIndex = 0
    }
}

private struct TerminalPreviewBackdrop: View {
    let darkBackdrop: Bool
    @Bindable var previewViewModel: OverlayViewModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: darkBackdrop
                            ? [Color(hex: "#0F172A"), Color(hex: "#1E293B")]
                            : [Color(hex: "#F8FAFC"), Color(hex: "#E2E8F0")],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 10) {
                // Simulated macOS terminal title bar
                HStack(spacing: 6) {
                    Circle().fill(Color(hex: "#EF4444")).frame(width: 10, height: 10)
                    Circle().fill(Color(hex: "#F59E0B")).frame(width: 10, height: 10)
                    Circle().fill(Color(hex: "#22C55E")).frame(width: 10, height: 10)
                    Spacer()
                    Text("zsh — ~/Projects/caron")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(darkBackdrop ? Color.white.opacity(0.55) : Color.black.opacity(0.55))
                    Spacer()
                }
                .padding(.bottom, 6)

                // Simulated terminal prompt line
                HStack(spacing: 6) {
                    Text("❯")
                        .foregroundStyle(Color(hex: "#38BDF8"))
                    Text("git st")
                        .foregroundStyle(darkBackdrop ? Color.white : Color.black)
                    Rectangle()
                        .fill(Color(hex: "#38BDF8"))
                        .frame(width: 7, height: 15)
                }
                .font(.system(size: 13.5, design: .monospaced))

                // Real OverlayView anchored directly below the simulated cursor
                OverlayView(viewModel: previewViewModel) { idx in
                    previewViewModel.selectedIndex = idx
                }
                .opacity(previewViewModel.theme.metrics.opacity)
                .shadow(color: .black.opacity(0.28), radius: 14, x: 0, y: 8)
                .padding(.leading, 18)
                .scaleEffect(previewScale, anchor: .topLeading)
                // scaleEffect is visual only: reserve the scaled size so wide themes never overflow.
                .frame(
                    width: (previewViewModel.theme.metrics.width + 18) * previewScale,
                    alignment: .topLeading
                )

                Spacer()
            }
            .padding(16)
        }
    }

    private var previewScale: CGFloat {
        let w = previewViewModel.theme.metrics.width
        return w > 440 ? CGFloat(440.0 / w) : 1.0
    }
}

// MARK: - 3. Shortcuts Tab

private struct ShortcutsTabView: View {
    @Bindable var preferencesStore: PreferencesStore
    let onPreferencesChanged: () -> Void

    @State private var copiedHint = false

    var body: some View {
        Form {
            Section("Menu Keybindings (Active Only When Popup Is Open)") {
                shortcutRow("↑ / ↓", "Move highlight up or down (when BUFFER is empty, navigates shell history)")
                shortcutRow("⇥ Tab", "Complete highlighted suggestion (or top row) without running the command")
                shortcutRow("↵ Enter", "Complete highlighted suggestion and run, or run the line as typed when no row is highlighted")
                shortcutRow("Esc / ^G", "Dismiss popup immediately and restore normal shell keymap")
            }

            Section("Navigation Behavior") {
                Toggle("Wrap around at top and bottom of suggestion list", isOn: $preferencesStore.preferences.wrapAroundNavigation)
                    .onChange(of: preferencesStore.preferences.wrapAroundNavigation) { _, _ in
                        onPreferencesChanged()
                    }
            }

            Section("Instant Escape Timing (Zsh / Bash / Fish)") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Escape wait (`CARON_KEYTIMEOUT`):")
                        Spacer()
                        Text("\(preferencesStore.preferences.escKeyTimeoutCs * 10) ms (value: \(preferencesStore.preferences.escKeyTimeoutCs))")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(preferencesStore.preferences.escKeyTimeoutCs) },
                            set: { preferencesStore.preferences.escKeyTimeoutCs = Int(round($0)) }
                        ),
                        in: 1...40,
                        step: 1
                    )
                    Text("Caron sets a ~10 ms escape timeout at the prompt and restores your original value before command execution (`KEYTIMEOUT` in Zsh, `keyseq-timeout` in Bash, `fish_escape_delay_ms` in Fish). Override via `CARON_KEYTIMEOUT` (Zsh), `CARON_KEYTIMEOUT_MS` (Bash), or `CARON_ESCAPE_DELAY_MS` (Fish):")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("export CARON_KEYTIMEOUT=\(preferencesStore.preferences.escKeyTimeoutCs)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))

                        Button(copiedHint ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("export CARON_KEYTIMEOUT=\(preferencesStore.preferences.escKeyTimeoutCs)", forType: .string)
                            copiedHint = true
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func shortcutRow(_ keys: String, _ desc: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(keys)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .frame(width: 84, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 5).fill(.quaternary))
            Text(desc)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 4. Terminals Tab

private struct TerminalsTabView: View {
    @Bindable var preferencesStore: PreferencesStore
    let onPreferencesChanged: () -> Void

    @State private var customBundleID: String = ""
    @State private var vscodeReport: VSCodeConfigReport = VSCodeConfigInspector.inspect()
    @State private var copiedVSCodeSnippet: Bool = false

    private struct KnownTerminal: Identifiable {
        let id: String
        let name: String
        let note: String
        let tier: TerminalSupportTier
        let warning: String?
    }

    private static let supportedTerminals: [KnownTerminal] = [
        KnownTerminal(
            id: CursorLocator.terminalAppBundleID,
            name: "Terminal.app",
            note: "Built-in macOS terminal — exact Accessibility caret positioning + fallback",
            tier: .supported,
            warning: nil
        ),
        KnownTerminal(
            id: CursorLocator.iTerm2BundleID,
            name: "iTerm2",
            note: "Exact Accessibility caret positioning + fallback",
            tier: .supported,
            warning: nil
        ),
    ]

    private static let experimentalTerminals: [KnownTerminal] = [
        KnownTerminal(
            id: CursorLocator.ghosttyBundleID,
            name: "Ghostty",
            note: "Uses focused surface frame + safe DSR cursor query (skips AXBoundsForRange to avoid scrollback lag)",
            tier: .experimental,
            warning: nil
        ),
        KnownTerminal(
            id: CursorLocator.weztermBundleID,
            name: "WezTerm",
            note: "Caches `wezterm cli list` once per prompt + DSR fallback (secondary split pane offsets may vary)",
            tier: .experimental,
            warning: nil
        ),
        KnownTerminal(
            id: CursorLocator.vscodeBundleID,
            name: "Visual Studio Code (Integrated Terminal)",
            note: "Disabled by default — reads `.xterm-helper-textarea` live cursor cell + `.xterm-screen` DSR fallback",
            tier: .experimental,
            warning: "Warning: Enabling VS Code activates Electron's Accessibility tree (`AXManualAccessibility`) while the terminal has focus (Caron disables it automatically when focus returns to the editor), which may still impact VS Code performance."
        ),
    ]

    private static var allKnownIDs: Set<String> {
        Set((supportedTerminals + experimentalTerminals).map(\.id))
    }

    var body: some View {
        Form {
            Section("Supported Terminals") {
                ForEach(Self.supportedTerminals) { terminal in
                    terminalRow(terminal)
                }
            }

            Section("Experimental Terminals") {
                ForEach(Self.experimentalTerminals) { terminal in
                    terminalRow(terminal)
                }
            }

            Section("Custom Bundle Identifiers") {
                let extraIDs = preferencesStore.preferences.enabledTerminals.filter { id in
                    !Self.allKnownIDs.contains(id)
                }

                if extraIDs.isEmpty {
                    Text("No custom terminal bundle IDs configured.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(extraIDs, id: \.self) { bundleID in
                        HStack {
                            Text(bundleID)
                                .font(.system(size: 12, design: .monospaced))
                            Spacer()
                            Button("Remove", role: .destructive) {
                                preferencesStore.preferences.enabledTerminals.removeAll { $0 == bundleID }
                                onPreferencesChanged()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                HStack {
                    TextField("e.g. org.alacritty", text: $customBundleID)
                        .textFieldStyle(.roundedBorder)
                    Button("Add") {
                        let trimmed = customBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        if !preferencesStore.preferences.enabledTerminals.contains(trimmed) {
                            preferencesStore.preferences.enabledTerminals.append(trimmed)
                            onPreferencesChanged()
                        }
                        customBundleID = ""
                    }
                    .disabled(customBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            vscodeReport = VSCodeConfigInspector.inspect()
        }
    }

    @ViewBuilder
    private func terminalRow(_ terminal: KnownTerminal) -> some View {
        let installedURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: terminal.id)
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: bindingForTerminal(terminal.id)) {
                HStack(spacing: 10) {
                    if let url = installedURL {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                            .resizable()
                            .frame(width: 24, height: 24)
                    } else {
                        Image(systemName: "apple.terminal")
                            .frame(width: 24, height: 24)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(terminal.name).font(.body.weight(.medium))
                            Text(terminal.tier == .supported ? "Supported" : "Experimental")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill((terminal.tier == .supported ? Color.blue : Color.orange).opacity(0.16)))
                                .foregroundStyle(terminal.tier == .supported ? .blue : .orange)
                            Text(installedURL != nil ? "Installed" : "Not installed")
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill((installedURL != nil ? Color.green : Color.secondary).opacity(0.16)))
                                .foregroundStyle(installedURL != nil ? .green : .secondary)
                        }
                        Text("\(terminal.id) — \(terminal.note)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let warning = terminal.warning {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(warning)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                .padding(.leading, 34)
            }

            if terminal.id == CursorLocator.vscodeBundleID && installedURL != nil {
                vscodeConfigNoticeView
                    .padding(.leading, 34)
            }
        }
    }

    @ViewBuilder
    private var vscodeConfigNoticeView: some View {
        if vscodeReport.hasDoublePopupConflict || vscodeReport.recommendsAccessibilityOff {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(.blue)
                        .font(.caption)
                    VStack(alignment: .leading, spacing: 2) {
                        if vscodeReport.hasDoublePopupConflict {
                            Text("VS Code's built-in terminal suggestions (`terminal.integrated.suggest.enabled`) appear to be ON and will overlap with Caron.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if vscodeReport.recommendsAccessibilityOff {
                            Text("Set `\"editor.accessibilitySupport\": \"off\"` in VS Code to avoid Screen Reader Mode side effects.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                HStack(spacing: 8) {
                    Button(copiedVSCodeSnippet ? "Copied VS Code Settings" : "Copy Recommended VS Code Settings") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(VSCodeConfigReport.recommendedSettingsSnippet, forType: .string)
                        copiedVSCodeSnippet = true
                    }
                    .controlSize(.small)
                    Button("Re-check") {
                        vscodeReport = VSCodeConfigInspector.inspect()
                        copiedVSCodeSnippet = false
                    }
                    .controlSize(.small)
                }
            }
        } else {
            Label("VS Code settings look compatible (`terminal.integrated.suggest.enabled: false`).", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        }
    }

    private func bindingForTerminal(_ bundleID: String) -> Binding<Bool> {
        Binding(
            get: { preferencesStore.preferences.enabledTerminals.contains(bundleID) },
            set: { enabled in
                if enabled {
                    if !preferencesStore.preferences.enabledTerminals.contains(bundleID) {
                        preferencesStore.preferences.enabledTerminals.append(bundleID)
                    }
                } else {
                    preferencesStore.preferences.enabledTerminals.removeAll { $0 == bundleID }
                }
                onPreferencesChanged()
            }
        )
    }
}

// MARK: - 5. Commands Tab (Enable / Disable per Command)

private struct CommandsTabView: View {
    @Bindable var preferencesStore: PreferencesStore
    let availableCommands: [SpecCommandEntry]
    let onPreferencesChanged: () -> Void

    enum FilterMode: String, CaseIterable {
        case all = "All"
        case enabled = "Enabled"
        case disabled = "Disabled"
    }

    @State private var searchText: String = ""
    @State private var filterMode: FilterMode = .all
    @State private var customCommandName: String = ""

    private var disabledSet: Set<String> {
        Set(preferencesStore.preferences.disabledCommands)
    }

    private var filteredCommands: [SpecCommandEntry] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let disabled = disabledSet
        return availableCommands.filter { entry in
            switch filterMode {
            case .all: break
            case .enabled: if disabled.contains(entry.name) { return false }
            case .disabled: if !disabled.contains(entry.name) { return false }
            }
            if q.isEmpty { return true }
            return entry.name.lowercased().contains(q)
                || entry.description.lowercased().contains(q)
                || entry.aliases.contains(where: { $0.lowercased().contains(q) })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                TextField("Search \(availableCommands.count) commands…", text: $searchText)
                    .textFieldStyle(.roundedBorder)

                Picker("", selection: $filterMode) {
                    ForEach(FilterMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 220)

                if !preferencesStore.preferences.disabledCommands.isEmpty {
                    Button("Enable All") {
                        preferencesStore.preferences.disabledCommands.removeAll()
                        onPreferencesChanged()
                    }
                    .controlSize(.small)
                }
            }

            // Custom disabled commands not in the spec catalog
            let catalogNames = Set(availableCommands.map(\.name))
            let customDisabled = preferencesStore.preferences.disabledCommands.filter { !catalogNames.contains($0) }
            if !customDisabled.isEmpty {
                HStack(spacing: 6) {
                    Text("Custom disabled:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(customDisabled, id: \.self) { cmd in
                        HStack(spacing: 4) {
                            Text(cmd).font(.system(size: 11, design: .monospaced))
                            Button {
                                preferencesStore.preferences.disabledCommands.removeAll { $0 == cmd }
                                onPreferencesChanged()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(.quaternary))
                    }
                }
            }

            List(filteredCommands) { entry in
                HStack(spacing: 10) {
                    Toggle("", isOn: Binding(
                        get: { !disabledSet.contains(entry.name) },
                        set: { enabled in
                            setCommand(entry.name, enabled: enabled)
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    Text(entry.name)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .frame(minWidth: 110, alignment: .leading)

                    Text(entry.description.isEmpty ? "CLI command specification" : entry.description)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer()
                }
                .padding(.vertical, 1)
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
            .clipShape(RoundedRectangle(cornerRadius: 8))

            HStack {
                TextField("Disable custom command (e.g. my-internal-cli)", text: $customCommandName)
                    .textFieldStyle(.roundedBorder)
                Button("Disable") {
                    let trimmed = customCommandName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    setCommand(trimmed, enabled: false)
                    customCommandName = ""
                }
                .disabled(customCommandName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(.vertical, 4)
    }

    private func setCommand(_ name: String, enabled: Bool) {
        if enabled {
            preferencesStore.preferences.disabledCommands.removeAll { $0 == name }
        } else if !preferencesStore.preferences.disabledCommands.contains(name) {
            preferencesStore.preferences.disabledCommands.append(name)
        }
        onPreferencesChanged()
    }
}
