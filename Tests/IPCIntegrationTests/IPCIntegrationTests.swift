import Foundation
import IPC
import Parser
import ShellIntegration
import SpecEngine
import Testing

@Suite("IPC Protocol & Zsh Integration Tests")
struct IPCIntegrationTests {

    private func makeTempSocketPath() -> String {
        "/tmp/caron-test-\(UUID().uuidString.prefix(8)).sock"
    }

    @Test("SocketPath prefers CARON_SOCKET, then $TMPDIR if within 104-byte limit, then /tmp fallback")
    func socketPathResolution() {
        let override = SocketPath.resolve(environment: ["CARON_SOCKET": "/tmp/custom.sock"])
        #expect(override == "/tmp/custom.sock")

        let shortTmp = SocketPath.resolve(environment: ["TMPDIR": "/var/folders/aa/bb/T/"])
        #expect(shortTmp == "/var/folders/aa/bb/T/caron.sock")
        #expect(shortTmp.utf8.count < 104)

        let hugeTmp = "/" + String(repeating: "a", count: 110) + "/"
        let fallback = SocketPath.resolve(environment: ["TMPDIR": hugeTmp], uid: 501)
        #expect(fallback == "/tmp/caron-501/ipc.sock")
    }

    @Test("ApplyMessage intentionally omits `execute` field (app never executes commands)")
    func applyMessageHasNoExecuteField() throws {
        let msg = AppToShellMessage.apply(
            ApplyMessage(
                seq: 7,
                replaceStart: 16,
                replaceEnd: 16,
                insertText: "main ",
                newCursor: 21,
                keepOpen: false
            )
        )
        let data = try msg.encodeLine()
        let jsonStr = try #require(String(data: data, encoding: .utf8))
        #expect(!jsonStr.contains("\"execute\""))
        #expect(jsonStr.hasSuffix("\n"))
    }

    @Test("End-to-end IPCServer <-> IPCClient handshake, bufferUpdate, Tab accept, and Enter behavior")
    func endToEndIPCProtocol() async throws {
        let sockPath = makeTempSocketPath()
        defer { unlink(sockPath) }

        let server = IPCServer(socketPath: sockPath)
        let engine = CompletionEngine(frecency: FrecencyStore(fileURL: nil))

        final class MockSessionState: @unchecked Sendable {
            let lock = NSLock()
            var hasNavigated = false
            var lastParsed: ParsedCommand?
            var suggestions: [Suggestion] = []
        }
        let state = MockSessionState()

        try server.start { event in
            guard case .message(let connID, let msg) = event else { return }
            switch msg {
            case .hello:
                server.send(.helloAck(HelloAckMessage(appVersion: "0.1.0-test")), to: connID)
            case .bufferUpdate(let upd):
                let res = engine.complete(buffer: upd.buffer, cursor: upd.cursor, cwd: upd.cwd)
                state.lock.lock()
                state.lastParsed = res.parsed
                state.suggestions = res.suggestions
                state.hasNavigated = false
                state.lock.unlock()
                server.send(
                    .menuState(MenuStateMessage(seq: upd.seq, open: !res.suggestions.isEmpty, itemCount: res.suggestions.count)),
                    to: connID
                )
            case .keyAction(let act):
                state.lock.lock()
                defer { state.lock.unlock() }
                switch act.action {
                case .down, .up:
                    state.hasNavigated = true
                case .acceptEnter:
                    if !state.hasNavigated {
                        server.send(.noop(NoopMessage(seq: act.seq, fallback: .acceptLine)), to: connID)
                    } else if let first = state.suggestions.first, let parsed = state.lastParsed {
                        let patch = engine.makeInsertionPatch(for: first, parsed: parsed)
                        server.send(
                            .apply(ApplyMessage(
                                seq: act.seq,
                                replaceStart: patch.replaceStart,
                                replaceEnd: patch.replaceEnd,
                                insertText: patch.insertText,
                                newCursor: patch.newCursor,
                                keepOpen: patch.keepOpen
                            )),
                            to: connID
                        )
                    }
                case .acceptTab:
                    if let first = state.suggestions.first, let parsed = state.lastParsed {
                        let patch = engine.makeInsertionPatch(for: first, parsed: parsed)
                        server.send(
                            .apply(ApplyMessage(
                                seq: act.seq,
                                replaceStart: patch.replaceStart,
                                replaceEnd: patch.replaceEnd,
                                insertText: patch.insertText,
                                newCursor: patch.newCursor,
                                keepOpen: patch.keepOpen
                            )),
                            to: connID
                        )
                    }
                case .dismiss:
                    state.hasNavigated = false
                }
            default:
                break
            }
        }
        defer { server.stop() }

        let client = IPCClient()
        try client.connect(to: sockPath)
        defer { client.close() }

        // 1. Handshake
        try client.send(.hello(HelloMessage(sessionId: "s1", shell: "zsh", shellVersion: "5.9", pid: 123, tty: "/dev/ttys001")))
        let ack = try client.receive()
        #expect(ack == .helloAck(HelloAckMessage(appVersion: "0.1.0-test")))

        // 2. Buffer update (`git pu`) -> menu opens
        try client.send(.bufferUpdate(BufferUpdateMessage(sessionId: "s1", seq: 1, buffer: "git pu", cursor: 6, cwd: "/tmp")))
        let menuOpen = try client.receive()
        if case .menuState(let ms) = menuOpen {
            #expect(ms.open == true)
            #expect(ms.itemCount > 0)
        } else {
            Issue.record("Expected menuState, got \(menuOpen)")
        }

        // 3. Enter WITHOUT navigating with ↑/↓ -> noop fallback acceptLine
        try client.send(.keyAction(KeyActionMessage(sessionId: "s1", seq: 2, action: .acceptEnter)))
        let enterNoop = try client.receive()
        #expect(enterNoop == .noop(NoopMessage(seq: 2, fallback: .acceptLine)))

        // 4. Navigate down, then Enter -> apply text insertion
        try client.send(.keyAction(KeyActionMessage(sessionId: "s1", seq: 3, action: .down)))
        try client.send(.keyAction(KeyActionMessage(sessionId: "s1", seq: 4, action: .acceptEnter)))
        let enterApply = try client.receive()
        if case .apply(let apply) = enterApply {
            #expect(apply.seq == 4)
            #expect(apply.replaceStart == 4)
            #expect(apply.replaceEnd == 6)
            #expect(apply.insertText.hasPrefix("pu"))
        } else {
            Issue.record("Expected apply after navigation + Enter, got \(enterApply)")
        }

        // 5. Tab accepts directly even without prior navigation
        try client.send(.bufferUpdate(BufferUpdateMessage(sessionId: "s1", seq: 5, buffer: "git stat", cursor: 8, cwd: "/tmp")))
        _ = try client.receive()
        try client.send(.keyAction(KeyActionMessage(sessionId: "s1", seq: 6, action: .acceptTab)))
        let tabApply = try client.receive()
        if case .apply(let apply) = tabApply {
            #expect(apply.insertText == "status ")
            #expect(apply.newCursor == 11)
        } else {
            Issue.record("Expected apply on Tab, got \(tabApply)")
        }
    }

    @Test("Real init.zsh JSON helpers, buffer patching, and offline non-blocking guard work with special chars and Unicode")
    func realZshInitScriptHelpers() throws {
        let scriptURL = try #require(ShellIntegrationManager.bundledZshInitURL())
        let escapedInsert = ZshEscaper.escape(#"café "a" $b~1/"#)
        let applyLineData = try AppToShellMessage.apply(
            ApplyMessage(
                seq: 1,
                replaceStart: 3,
                replaceEnd: 6,
                insertText: escapedInsert,
                newCursor: 3 + escapedInsert.unicodeScalars.count,
                keepOpen: false
            )
        ).encodeLine()
        let jsonLine = try #require(String(data: applyLineData, encoding: .utf8))
            .trimmingCharacters(in: .newlines)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Pass the exact NDJSON line generated by Swift's JSONEncoder via env var so Zsh sees raw bytes.
        let testCode = """
        source "\(scriptURL.path)"
        BUFFER="cd old"
        CURSOR=6
        _caron_apply_patch_line "$TEST_APPLY_LINE"
        _caron_send_buffer_update
        print -rn -- "$BUFFER|$CURSOR"
        """
        proc.arguments = ["-f", "-c", testCode]
        proc.environment = [
            "CARON_FORCE_LOAD": "1",
            "CARON_SOCKET": "/tmp/caron-nonexistent-\(UUID().uuidString).sock",
            "TEST_APPLY_LINE": jsonLine,
            "TERM": "xterm-256color",
        ]
        proc.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        let start = CFAbsoluteTimeGetCurrent()
        try proc.run()
        proc.waitUntilExit()
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let expected = "cd \(escapedInsert)|\(3 + escapedInsert.unicodeScalars.count)"
        #expect(proc.terminationStatus == 0)
        #expect(output == expected)
        #expect(elapsedMs < 500.0, "Offline shell init/update should be fast and non-blocking, got \(elapsedMs)ms")
    }

    @Test("Real /bin/zsh init.zsh communicates over Unix socket with IPCServer and applies completion")
    func realZshOverUnixSocket() throws {
        let scriptURL = try #require(ShellIntegrationManager.bundledZshInitURL())
        let sockPath = makeTempSocketPath()
        defer { unlink(sockPath) }

        let server = IPCServer(socketPath: sockPath)
        let engine = CompletionEngine(frecency: FrecencyStore(fileURL: nil))

        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var lastParsed: ParsedCommand?
            var suggestions: [Suggestion] = []
        }
        let box = Box()

        try server.start { event in
            guard case .message(let connID, let msg) = event else { return }
            switch msg {
            case .hello:
                server.send(.helloAck(HelloAckMessage(appVersion: "0.1.0")), to: connID)
            case .bufferUpdate(let upd):
                let res = engine.complete(buffer: upd.buffer, cursor: upd.cursor, cwd: upd.cwd)
                box.lock.lock()
                box.lastParsed = res.parsed
                box.suggestions = res.suggestions
                box.lock.unlock()
                server.send(.menuState(MenuStateMessage(seq: upd.seq, open: !res.suggestions.isEmpty, itemCount: res.suggestions.count)), to: connID)
            case .keyAction(let act) where act.action == .acceptTab:
                box.lock.lock()
                let parsed = box.lastParsed
                let first = box.suggestions.first
                box.lock.unlock()
                if let parsed, let first {
                    let patch = engine.makeInsertionPatch(for: first, parsed: parsed)
                    server.send(
                        .apply(ApplyMessage(
                            seq: act.seq,
                            replaceStart: patch.replaceStart,
                            replaceEnd: patch.replaceEnd,
                            insertText: patch.insertText,
                            newCursor: patch.newCursor,
                            keepOpen: patch.keepOpen
                        )),
                        to: connID
                    )
                }
            default:
                break
            }
        }
        defer { server.stop() }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        let zshScript = """
        source "\(scriptURL.path)"
        BUFFER="git stat"
        CURSOR=8
        _caron_send_buffer_update
        # Brief wait for menuState, then simulate Tab accept over the real Unix socket.
        _caron_send_key_action "acceptTab"
        req_seq=$_CARON_SEQ
        if _caron_wait_for_reply "$req_seq"; then
          _caron_apply_patch_line "$REPLY"
        fi
        _caron_zshexit
        print -rn -- "$BUFFER|$CURSOR"
        """
        proc.arguments = ["-f", "-c", zshScript]
        proc.environment = [
            "CARON_FORCE_LOAD": "1",
            "CARON_SOCKET": sockPath,
            "TERM": "xterm-256color",
        ]
        proc.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()

        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0)
        #expect(output == "git status |11")
    }

    @Test("ShellIntegrationManager backs up ~/.zshrc, preserves ng completion, and uninstalls cleanly")
    func shellInstallerBackupAndUninstall() throws {
        let fakeHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("caron-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeHome) }

        let zshrc = ShellIntegrationManager.defaultZshrcURL(homeURL: fakeHome)
        let initTarget = ShellIntegrationManager.defaultInstalledZshScriptURL(homeURL: fakeHome)

        let originalZshrc = """
        autoload -Uz compinit && compinit
        source <(ng completion script)
        """
        try originalZshrc.write(to: zshrc, atomically: true, encoding: .utf8)

        let plan = ShellIntegrationManager.makeZshInstallPlan(zshrcURL: zshrc, targetScriptURL: initTarget)
        #expect(!plan.alreadyInstalled)
        #expect(plan.snippetToAdd.contains(ShellIntegrationManager.beginMarker))

        let installRes = try ShellIntegrationManager.installZsh(plan: plan)
        #expect(installRes.modifiedZshrc)
        #expect(installRes.backupURL != nil)
        #expect(FileManager.default.fileExists(atPath: initTarget.path))
        #expect(ShellIntegrationManager.isInstalled(zshrcURL: zshrc))

        let installedContent = try String(contentsOf: zshrc, encoding: .utf8)
        #expect(installedContent.contains("source <(ng completion script)"))
        // Caron block is appended AFTER existing completions so it wraps without clobbering them.
        let ngIdx = try #require(installedContent.range(of: "ng completion script")).lowerBound
        let caronIdx = try #require(installedContent.range(of: ShellIntegrationManager.beginMarker)).lowerBound
        #expect(caronIdx > ngIdx)

        // Uninstall restores cleanly and removes init.zsh
        let uninstallRes = try ShellIntegrationManager.uninstallZsh(zshrcURL: zshrc, installedScriptURL: initTarget)
        #expect(uninstallRes.removedBlockFromZshrc)
        #expect(uninstallRes.removedScriptFile)
        #expect(uninstallRes.backupURL != nil)
        #expect(!ShellIntegrationManager.isInstalled(zshrcURL: zshrc))
        #expect(!FileManager.default.fileExists(atPath: initTarget.path))

        let restored = try String(contentsOf: zshrc, encoding: .utf8)
        #expect(restored.trimmingCharacters(in: .whitespacesAndNewlines) == originalZshrc.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
