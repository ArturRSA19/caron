import Foundation
import IPC
import Overlay
import Parser
import Preferences
import SpecEngine
import Themes

/// Coordinates shell IPC sessions, debounced completion evaluation, overlay state, and focus monitoring.
@MainActor
public final class AppCoordinator {
    public static let appVersion = "0.2.0"

    public let ipcServer: IPCServer
    public let completionEngine: CompletionEngine
    public let themeManager: ThemeManager
    public let preferencesStore: PreferencesStore
    public let overlayController: OverlayController
    public let focusMonitor: TerminalFocusMonitor

    private struct SessionContext {
        var connectionID: IPCConnectionID
        var latestSeq: Int = 0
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
        overlayController.syncTheme()

        if !prefs.isEnabled {
            hideActiveOverlayAndNotifyShell()
        }
    }

    private func wireCallbacks() {
        focusMonitor.onShouldHide = { [weak self] in
            self?.hideActiveOverlayAndNotifyShell()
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
        case .disconnected(_, let sessionId):
            guard let sessionId else { return }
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
            sessions[hello.sessionId] = ctx
            ipcServer.send(.helloAck(HelloAckMessage(appVersion: Self.appVersion)), to: connID)

        case .bufferUpdate(let update):
            handleBufferUpdate(update, from: connID)

        case .keyAction(let action):
            handleKeyAction(action, from: connID)

        case .commandStart(let msg):
            cancelAndCloseMenu(sessionId: msg.sessionId, seq: msg.seq, notifyShell: false)

        case .promptReady(let msg):
            cancelAndCloseMenu(sessionId: msg.sessionId, seq: msg.seq, notifyShell: false)

        case .goodbye(let msg):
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
        ctx.latestSeq = update.seq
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
            if wasOpen {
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
                    cursorCol: update.cursorCol
                )

                // Highlight the top row only when it completes the word being typed (`doc` -> `Documents/`).
                // After `cd ` or `cd Documents/` nothing is highlighted, so Enter runs what was typed.
                let typedWord = result.parsed.activeOptionValue?.valuePrefix ?? result.parsed.currentWord
                let preselect = result.suggestions.first.map {
                    CompletionEngine.enterShouldComplete(word: typedWord, with: $0)
                } ?? false

                let visible = self.overlayController.show(
                    suggestions: result.suggestions,
                    sessionId: sessionId,
                    geometryHint: hint,
                    preselect: preselect
                )

                let stateChanged = (liveCtx.isMenuOpen != visible) || visible
                liveCtx.isMenuOpen = visible
                self.sessions[sessionId] = liveCtx

                if stateChanged {
                    self.ipcServer.send(
                        .menuState(MenuStateMessage(seq: seq, open: visible, itemCount: visible ? result.suggestions.count : 0)),
                        to: liveCtx.connectionID
                    )
                }
            }
        }

        sessions[update.sessionId] = ctx
    }

    private func handleKeyAction(_ msg: KeyActionMessage, from connID: IPCConnectionID) {
        let isActiveSession = (overlayController.activeSessionId == msg.sessionId)

        switch msg.action {
        case .up:
            if isActiveSession {
                overlayController.moveSelectionUp()
            }

        case .down:
            if isActiveSession {
                overlayController.moveSelectionDown()
            }

        case .dismiss:
            cancelAndCloseMenu(sessionId: msg.sessionId, seq: msg.seq, notifyShell: false)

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
        let patch = completionEngine.makeInsertionPatch(for: suggestion, parsed: parsed)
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
        if notifyShell, let connID = sessions[sessionId]?.connectionID {
            ipcServer.send(.menuState(MenuStateMessage(seq: seq, open: false, itemCount: 0)), to: connID)
        }
    }

    private func closeMenuForSession(_ sessionId: String, seq: Int) {
        let wasOpen = sessions[sessionId]?.isMenuOpen ?? false
        sessions[sessionId]?.isMenuOpen = false
        if overlayController.activeSessionId == sessionId {
            overlayController.hide()
        }
        if wasOpen, let connID = sessions[sessionId]?.connectionID {
            ipcServer.send(.menuState(MenuStateMessage(seq: seq, open: false, itemCount: 0)), to: connID)
        }
    }
}
