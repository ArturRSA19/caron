import AppKit
import Foundation
import IPC
import Overlay
import Parser
import Preferences
import ShellIntegration
import SpecEngine
import Themes

/// Coordinates shell IPC sessions, debounced completion evaluation, overlay state, and focus monitoring.
@MainActor
public final class AppCoordinator {
    public static let appVersion = CaronBuildInfo.version

    public let ipcServer: IPCServer
    public let completionEngine: CompletionEngine
    public let themeManager: ThemeManager
    public let preferencesStore: PreferencesStore
    public let overlayController: OverlayController
    public let focusMonitor: TerminalFocusMonitor
    public let updateController: UpdateController
    private var vscodeFocusRecheckTask: Task<Void, Never>?

    /// Fires whenever a non-empty suggestion popup is presented (sanitized metadata only — never raw buffers).
    public var onLiveSuggestionPresented: ((_ shell: String, _ command: String?, _ suggestionCount: Int) -> Void)?

    private struct SessionContext {
        var connectionID: IPCConnectionID
        var shell: ShellKind = .zsh
        var isEphemeral: Bool = false
        var weztermPaneId: String?
        var latestSeq: Int = 0
        var lastBuffer: String = ""
        var lastParsed: ParsedCommand?
        var pendingTask: Task<Void, Never>?
        var isMenuOpen: Bool = false
    }

    private var sessions: [String: SessionContext] = [:]

    public init(
        socketPath: String = SocketPath.resolve(),
        completionEngine: CompletionEngine = CompletionEngine(),
        themeManager: ThemeManager = ThemeManager(),
        preferencesStore: PreferencesStore = PreferencesStore()
    ) {
        self.ipcServer = IPCServer(socketPath: socketPath)
        self.completionEngine = completionEngine
        self.themeManager = themeManager
        self.preferencesStore = preferencesStore

        let locator = CursorLocator(enabledTerminalBundleIDs: Set(preferencesStore.preferences.enabledTerminals))
        self.overlayController = OverlayController(themeManager: themeManager, cursorLocator: locator)
        self.focusMonitor = TerminalFocusMonitor()
        self.updateController = UpdateController(
            initialAutomaticallyChecks: preferencesStore.preferences.automaticallyChecksForUpdates
        )

        applyPreferencesToManagers()
        wireCallbacks()
    }

    public func start() throws {
        // Pre-warm Phase 1 specs on a background queue so first keystroke hits warm JSContext.
        let engine = completionEngine
        DispatchQueue.global(qos: .userInitiated).async {
            engine.warmUp(specs: ["git", "npm", "cd", "ls"])
        }

        focusMonitor.start()

        try ipcServer.start { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleIPCEvent(event)
            }
        }
    }

    public func stop() {
        for (_, ctx) in sessions {
            ctx.pendingTask?.cancel()
        }
        sessions.removeAll()
        overlayController.hide()
        focusMonitor.stop()
        ipcServer.stop()
    }

    public func applyPreferencesToManagers() {
        let prefs = preferencesStore.preferences
        themeManager.mode = prefs.themeMode
        themeManager.lightThemeID = prefs.lightThemeID
        themeManager.darkThemeID = prefs.darkThemeID
        themeManager.manualThemeID = prefs.manualThemeID
        themeManager.updateActiveTheme()
        let enabledTerminals = Set(prefs.enabledTerminals)
        overlayController.cursorLocator.enabledTerminalBundleIDs = enabledTerminals
        focusMonitor.enabledTerminalBundleIDs = enabledTerminals
        overlayController.wrapAroundNavigation = prefs.wrapAroundNavigation
        updateController.setAutomaticallyChecksForUpdates(prefs.automaticallyChecksForUpdates)
        overlayController.syncTheme()

        if !prefs.isEnabled {
            hideActiveOverlayAndNotifyShell()
        }
    }

    private func wireCallbacks() {
        focusMonitor.onShouldHide = { [weak self] in
            self?.hideActiveOverlayAndNotifyShell()
        }

        focusMonitor.onVSCodeFocusChanged = { [weak self] pid in
            self?.handleVSCodeFocusChanged(pid: pid)
        }

        focusMonitor.onVSCodeActivated = { [weak self] pid in
            self?.overlayController.cursorLocator.enableVSCodeManualAccessibility(pid: pid)
            // Right after launch VS Code may ignore the request: ask again a couple of times.
            Task { @MainActor [weak self] in
                for delay in [1.0, 2.5] {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                    self?.overlayController.cursorLocator.enableVSCodeManualAccessibility(pid: pid)
                }
            }
        }

        focusMonitor.onVSCodeDeactivated = { [weak self] in
            self?.overlayController.cursorLocator.releaseVSCodeManualAccessibilityIfSafe()
        }

        overlayController.onClickSuggestion = { [weak self] suggestion, sessionId in
            self?.acceptSuggestionByClick(suggestion, sessionId: sessionId)
        }
    }

    // MARK: - IPC Handling

    private func handleIPCEvent(_ event: IPCServerEvent) {
        switch event {
        case .message(let connID, let message):
            handleMessage(message, from: connID)
        case .disconnected(let connID, let sessionId):
            guard let sessionId, let existing = sessions[sessionId] else { return }
            // Ephemeral sessions (Fish one-shot `caron ipc`) disconnect after every command;
            // keep their popup state until commandStart / promptReady / dismiss / goodbye / focus loss.
            guard !existing.isEphemeral, existing.connectionID == connID else { return }
            if let removed = sessions.removeValue(forKey: sessionId) {
                removed.pendingTask?.cancel()
            }
            if overlayController.activeSessionId == sessionId {
                overlayController.hide()
            }
        }
    }

    private func handleMessage(_ message: ShellToAppMessage, from connID: IPCConnectionID) {
        switch message {
        case .hello(let hello):
            var ctx = sessions[hello.sessionId] ?? SessionContext(connectionID: connID)
            ctx.connectionID = connID
            ctx.shell = ShellKind(shellName: hello.shell)
            if hello.ephemeral == true { ctx.isEphemeral = true }
            if let pane = hello.weztermPaneId, !pane.isEmpty { ctx.weztermPaneId = pane }
            sessions[hello.sessionId] = ctx
            if hello.shell == "doctor" || hello.shell == "cli" {
                let bundlePath = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundlePath : nil
                ipcServer.send(
                    .helloAck(HelloAckMessage(
                        appVersion: Self.appVersion,
                        accessibilityTrusted: CursorLocator.isAccessibilityTrusted(),
                        appBundlePath: bundlePath
                    )),
                    to: connID
                )
            } else {
                ipcServer.send(.helloAck(HelloAckMessage(appVersion: Self.appVersion)), to: connID)
            }

        case .bufferUpdate(let update):
            handleBufferUpdate(update, from: connID)

        case .keyAction(let action):
            handleKeyAction(action, from: connID)

        case .commandStart(let msg):
            overlayController.cursorLocator.invalidatePromptGeometryCache(forSession: msg.sessionId)
            cancelAndCloseMenu(sessionId: msg.sessionId, seq: msg.seq, notifyShell: false)

        case .promptReady(let msg):
            if let pane = msg.weztermPaneId, !pane.isEmpty {
                sessions[msg.sessionId]?.weztermPaneId = pane
            }
            overlayController.cursorLocator.invalidatePromptGeometryCache(forSession: msg.sessionId)
            cancelAndCloseMenu(sessionId: msg.sessionId, seq: msg.seq, notifyShell: false)

        case .goodbye(let msg):
            overlayController.cursorLocator.invalidatePromptGeometryCache(forSession: msg.sessionId)
            if let removed = sessions.removeValue(forKey: msg.sessionId) {
                removed.pendingTask?.cancel()
            }
            if overlayController.activeSessionId == msg.sessionId {
                overlayController.hide()
            }
        }
    }

    private func handleBufferUpdate(_ update: BufferUpdateMessage, from connID: IPCConnectionID) {
        var ctx = sessions[update.sessionId] ?? SessionContext(connectionID: connID)
        ctx.connectionID = connID
        if let shellName = update.shell { ctx.shell = ShellKind(shellName: shellName) }
        if update.ephemeral == true { ctx.isEphemeral = true }
        ctx.latestSeq = update.seq
        ctx.lastBuffer = update.buffer
        ctx.pendingTask?.cancel()

        // Guard: disabled app or empty/whitespace BUFFER never opens the popup.
        let trimmed = update.buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard preferencesStore.preferences.isEnabled, !trimmed.isEmpty else {
            ctx.lastParsed = nil
            let wasOpen = ctx.isMenuOpen
            ctx.isMenuOpen = false
            sessions[update.sessionId] = ctx
            if overlayController.activeSessionId == update.sessionId {
                overlayController.hide()
            }
            if wasOpen && !ctx.isEphemeral {
                ipcServer.send(
                    .menuState(MenuStateMessage(seq: update.seq, open: false, itemCount: 0)),
                    to: connID
                )
            }
            return
        }

        // Instant trigger (0 ms debounce) after space or `/`, otherwise 15 ms debounce for smooth typing.
        let instantTrigger = update.buffer.hasSuffix(" ") || update.buffer.hasSuffix("/")
        let debounceNs: UInt64 = instantTrigger ? 0 : 15_000_000
        let engine = self.completionEngine
        let disabledCmds = Set(preferencesStore.preferences.disabledCommands)
        let sessionId = update.sessionId
        let seq = update.seq

        ctx.pendingTask = Task { [weak self] in
            if debounceNs > 0 {
                try? await Task.sleep(nanoseconds: debounceNs)
            }
            guard !Task.isCancelled else { return }

            let result = await Task.detached(priority: .userInitiated) {
                engine.complete(buffer: update.buffer, cursor: update.cursor, cwd: update.cwd)
            }.value

            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, var liveCtx = self.sessions[sessionId], liveCtx.latestSeq == seq else {
                    return
                }

                // Respect per-command disable list.
                if let cmd = result.parsed.command, disabledCmds.contains(cmd) {
                    self.closeMenuForSession(sessionId, seq: seq)
                    return
                }

                liveCtx.lastParsed = result.parsed

                let hint = TerminalGeometryHint(
                    columns: update.columns,
                    lines: update.lines,
                    cursorRow: update.cursorRow,
                    cursorCol: update.cursorCol,
                    sessionId: sessionId,
                    weztermPaneId: liveCtx.weztermPaneId,
                    bufferCursor: update.cursor
                )

                // Highlight the top row only when it completes the word being typed (`doc` -> `Documents/`).
                // After `cd ` or `cd Documents/` nothing is highlighted, so Enter runs what was typed.
                let typedWord = result.parsed.activeOptionValue?.valuePrefix ?? result.parsed.currentWord
                let preselect = result.suggestions.first.map {
                    CompletionEngine.enterShouldComplete(word: typedWord, with: $0)
                } ?? false

                self.sessions[sessionId] = liveCtx
                let visible = self.presentMenu(
                    suggestions: result.suggestions,
                    sessionId: sessionId,
                    seq: seq,
                    hint: hint,
                    preselect: preselect
                )

                // VS Code rebuilds its accessibility tree for a moment after Caron turns it back on
                // (e.g. returning from the editor), so the first lookup can miss the cursor. Retry briefly.
                if !visible, !result.suggestions.isEmpty,
                   NSWorkspace.shared.frontmostApplication?.bundleIdentifier == CursorLocator.vscodeBundleID
                {
                    self.retryPresentMenu(
                        suggestions: result.suggestions,
                        sessionId: sessionId,
                        seq: seq,
                        hint: hint,
                        preselect: preselect
                    )
                }
            }
        }

        sessions[update.sessionId] = ctx
    }

    /// Shows the menu and tells the shell whether it is open. Returns whether it became visible.
    @discardableResult
    private func presentMenu(
        suggestions: [Suggestion],
        sessionId: String,
        seq: Int,
        hint: TerminalGeometryHint,
        preselect: Bool
    ) -> Bool {
        guard var liveCtx = sessions[sessionId], liveCtx.latestSeq == seq else { return false }
        let visible = overlayController.show(
            suggestions: suggestions,
            sessionId: sessionId,
            geometryHint: hint,
            preselect: preselect
        )

        let stateChanged = (liveCtx.isMenuOpen != visible) || visible
        liveCtx.isMenuOpen = visible
        sessions[sessionId] = liveCtx

        if stateChanged && !liveCtx.isEphemeral {
            ipcServer.send(
                .menuState(MenuStateMessage(seq: seq, open: visible, itemCount: visible ? suggestions.count : 0)),
                to: liveCtx.connectionID
            )
        }
        if visible && !suggestions.isEmpty {
            onLiveSuggestionPresented?(liveCtx.shell.rawValue, liveCtx.lastParsed?.command, suggestions.count)
        }
        return visible
    }

    private func retryPresentMenu(
        suggestions: [Suggestion],
        sessionId: String,
        seq: Int,
        hint: TerminalGeometryHint,
        preselect: Bool
    ) {
        // Keep trying at least ~0.7 s, and until VS Code's accessibility warm-up is over (+0.6 s),
        // capped at 3 s. A newer keystroke (different seq) cancels this loop.
        let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let warmUp = pid.flatMap { overlayController.cursorLocator.vscodeAXWarmUpRemaining(pid: $0) } ?? 0
        let deadline = Date().addingTimeInterval(min(3.0, max(0.7, warmUp + 0.6)))
        Task { @MainActor [weak self] in
            var delayMs = 60
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                delayMs = min(delayMs + 40, 150)
                guard let self, let ctx = self.sessions[sessionId], ctx.latestSeq == seq else { return }
                if self.presentMenu(
                    suggestions: suggestions,
                    sessionId: sessionId,
                    seq: seq,
                    hint: hint,
                    preselect: preselect
                ) {
                    return
                }
            }
        }
    }

    private func handleKeyAction(_ msg: KeyActionMessage, from connID: IPCConnectionID) {
        if var ctx = sessions[msg.sessionId] {
            ctx.connectionID = connID
            if let shellName = msg.shell { ctx.shell = ShellKind(shellName: shellName) }
            if msg.ephemeral == true { ctx.isEphemeral = true }
            sessions[msg.sessionId] = ctx
        }

        let expectReply = msg.expectReply ?? false

        // If the shell sent a current buffer snapshot (Bash/Fish) and it is now empty/whitespace,
        // never intercept arrows, Tab, or Enter.
        if let incomingBuffer = msg.buffer,
           incomingBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            closeMenuForSession(msg.sessionId, seq: msg.seq)
            if expectReply || msg.action == .acceptTab || msg.action == .acceptEnter {
                let fb: FallbackAction
                switch msg.action {
                case .up: fb = .historyUp
                case .down: fb = .historyDown
                case .acceptTab: fb = .completeWord
                case .acceptEnter: fb = .acceptLine
                case .dismiss: fb = .none
                }
                ipcServer.send(.noop(NoopMessage(seq: msg.seq, fallback: fb)), to: connID)
            }
            return
        }

        let isActiveSession = (overlayController.activeSessionId == msg.sessionId)
            && overlayController.isVisible

        switch msg.action {
        case .up:
            if isActiveSession {
                overlayController.moveSelectionUp()
                if expectReply {
                    ipcServer.send(.noop(NoopMessage(seq: msg.seq, fallback: .none)), to: connID)
                }
            } else if expectReply {
                ipcServer.send(.noop(NoopMessage(seq: msg.seq, fallback: .historyUp)), to: connID)
            }

        case .down:
            if isActiveSession {
                overlayController.moveSelectionDown()
                if expectReply {
                    ipcServer.send(.noop(NoopMessage(seq: msg.seq, fallback: .none)), to: connID)
                }
            } else if expectReply {
                ipcServer.send(.noop(NoopMessage(seq: msg.seq, fallback: .historyDown)), to: connID)
            }

        case .dismiss:
            cancelAndCloseMenu(sessionId: msg.sessionId, seq: msg.seq, notifyShell: false)
            if expectReply {
                ipcServer.send(.noop(NoopMessage(seq: msg.seq, fallback: .none)), to: connID)
            }

        case .acceptTab:
            guard isActiveSession,
                  let suggestion = overlayController.suggestionForTab(),
                  let parsed = sessions[msg.sessionId]?.lastParsed
            else {
                closeMenuForSession(msg.sessionId, seq: msg.seq)
                ipcServer.send(.noop(NoopMessage(seq: msg.seq, fallback: .completeWord)), to: connID)
                return
            }
            sendApply(suggestion: suggestion, parsed: parsed, sessionId: msg.sessionId, seq: msg.seq, to: connID)

        case .acceptEnter:
            // One visible rule: Enter uses the highlighted row and runs the line; with no highlighted
            // row (e.g. after `cd ` or `cd Documents/`) it runs exactly what was typed.
            guard isActiveSession,
                  let suggestion = overlayController.highlightedSuggestion(),
                  let parsed = sessions[msg.sessionId]?.lastParsed
            else {
                closeMenuForSession(msg.sessionId, seq: msg.seq)
                ipcServer.send(.noop(NoopMessage(seq: msg.seq, fallback: .acceptLine)), to: connID)
                return
            }
            sendApply(
                suggestion: suggestion,
                parsed: parsed,
                sessionId: msg.sessionId,
                seq: msg.seq,
                to: connID,
                acceptLine: true
            )
        }
    }

    private func acceptSuggestionByClick(_ suggestion: Suggestion, sessionId: String) {
        guard let ctx = sessions[sessionId], let parsed = ctx.lastParsed else { return }
        sendApply(suggestion: suggestion, parsed: parsed, sessionId: sessionId, seq: 0, to: ctx.connectionID)
    }

    private func sendApply(
        suggestion: Suggestion,
        parsed: ParsedCommand,
        sessionId: String,
        seq: Int,
        to connID: IPCConnectionID,
        acceptLine: Bool = false
    ) {
        let shell = sessions[sessionId]?.shell ?? .zsh
        let patch = completionEngine.makeInsertionPatch(for: suggestion, parsed: parsed, shell: shell)
        completionEngine.recordAcceptance(command: parsed.command, suggestion: suggestion)

        let applyMsg = ApplyMessage(
            seq: seq,
            replaceStart: patch.replaceStart,
            replaceEnd: patch.replaceEnd,
            insertText: patch.insertText,
            newCursor: patch.newCursor,
            keepOpen: acceptLine ? false : patch.keepOpen,
            acceptLine: acceptLine ? true : nil
        )
        ipcServer.send(.apply(applyMsg), to: connID)

        if acceptLine || !patch.keepOpen {
            overlayController.hide()
            sessions[sessionId]?.isMenuOpen = false
        }
    }

    /// Hides the menu only when VS Code focus really left the integrated terminal. Right after Caron
    /// re-enables accessibility, focus checks are unreliable, so check again once the tree is ready.
    private func handleVSCodeFocusChanged(pid: pid_t) {
        let locator = overlayController.cursorLocator
        if let remaining = locator.vscodeAXWarmUpRemaining(pid: pid) {
            vscodeFocusRecheckTask?.cancel()
            vscodeFocusRecheckTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64((remaining + 0.05) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.handleVSCodeFocusChanged(pid: pid)
            }
            return
        }
        if !locator.isVSCodeFocusStillInTerminal(pid: pid) {
            hideActiveOverlayAndNotifyShell()
        }
    }

    private func hideActiveOverlayAndNotifyShell() {
        // Called by the focus watchdog several times a second: do nothing when already hidden.
        guard overlayController.isVisible || overlayController.activeSessionId != nil else { return }
        guard let activeSID = overlayController.activeSessionId else {
            overlayController.hide()
            return
        }
        let seq = sessions[activeSID]?.latestSeq ?? 0
        closeMenuForSession(activeSID, seq: seq)
    }

    private func cancelAndCloseMenu(sessionId: String, seq: Int, notifyShell: Bool) {
        sessions[sessionId]?.pendingTask?.cancel()
        sessions[sessionId]?.isMenuOpen = false
        if overlayController.activeSessionId == sessionId {
            overlayController.hide()
        }
        if notifyShell,
           let ctx = sessions[sessionId],
           !ctx.isEphemeral
        {
            ipcServer.send(.menuState(MenuStateMessage(seq: seq, open: false, itemCount: 0)), to: ctx.connectionID)
        }
    }

    private func closeMenuForSession(_ sessionId: String, seq: Int) {
        let wasOpen = sessions[sessionId]?.isMenuOpen ?? false
        sessions[sessionId]?.isMenuOpen = false
        if overlayController.activeSessionId == sessionId {
            overlayController.hide()
        }
        if wasOpen,
           let ctx = sessions[sessionId],
           !ctx.isEphemeral
        {
            ipcServer.send(.menuState(MenuStateMessage(seq: seq, open: false, itemCount: 0)), to: ctx.connectionID)
        }
    }
}
