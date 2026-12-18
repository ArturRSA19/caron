import Darwin
import Foundation
import IPC
import Parser
import ShellIntegration
import SpecEngine
import Testing

@Suite("IPC Protocol & Zsh Integration Tests", .serialized)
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

    @Test("All AppToShellMessage payloads serialize as compact NDJSON without spaces after colons")
    func compactNDJSONEncoding() throws {
        let samples: [AppToShellMessage] = [
            .helloAck(HelloAckMessage(appVersion: "0.2.0")),
            .menuState(MenuStateMessage(seq: 1, open: true, itemCount: 5)),
            .apply(ApplyMessage(seq: 2, replaceStart: 0, replaceEnd: 3, insertText: "git ", newCursor: 4, keepOpen: false, acceptLine: true)),
            .noop(NoopMessage(seq: 3, fallback: .acceptLine)),
        ]
        for msg in samples {
            let line = try #require(String(data: try msg.encodeLine(), encoding: .utf8))
            #expect(line.hasSuffix("\n"))
            let body = line.trimmingCharacters(in: .newlines)
            #expect(!body.contains("\n"))
            #expect(!body.contains("\": "), "Compact JSON required by init.zsh parser: \(body)")
        }
    }

    @Test("Interactive /bin/zsh in a real PTY activates zle -F -w menu, Tab, instant Esc, and Enter rules")
    func interactiveZshRealPTYTest() throws {
        let scriptURL = try #require(ShellIntegrationManager.bundledZshInitURL())
        let sockPath = makeTempSocketPath()
        defer { unlink(sockPath) }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("caron-pty-\(UUID().uuidString)", isDirectory: true)
        let subAlpha = workDir.appendingPathComponent("sub_alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: subAlpha, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let server = IPCServer(socketPath: sockPath)
        let engine = CompletionEngine(frecency: FrecencyStore(fileURL: nil))

        final class PTYServerState: @unchecked Sendable {
            let lock = NSLock()
            var lastParsed: ParsedCommand?
            var suggestions: [Suggestion] = []
            var selectedIndex: Int = -1
            var receivedActions: [KeyActionKind] = []
            var lastBuffer: String = ""
            var sawMenuOpen = false
        }
        let state = PTYServerState()

        try server.start { event in
            guard case .message(let connID, let msg) = event else { return }
            switch msg {
            case .hello:
                server.send(.helloAck(HelloAckMessage(appVersion: "0.2.0")), to: connID)
            case .bufferUpdate(let upd):
                let res = engine.complete(buffer: upd.buffer, cursor: upd.cursor, cwd: upd.cwd)
                let typedWord = res.parsed.activeOptionValue?.valuePrefix ?? res.parsed.currentWord
                let preselect = res.suggestions.first.map {
                    CompletionEngine.enterShouldComplete(word: typedWord, with: $0)
                } ?? false

                state.lock.lock()
                state.lastBuffer = upd.buffer
                state.lastParsed = res.parsed
                state.suggestions = res.suggestions
                state.selectedIndex = preselect ? 0 : -1
                if !res.suggestions.isEmpty { state.sawMenuOpen = true }
                state.lock.unlock()

                server.send(
                    .menuState(MenuStateMessage(seq: upd.seq, open: !res.suggestions.isEmpty, itemCount: res.suggestions.count)),
                    to: connID
                )
            case .keyAction(let act):
                state.lock.lock()
                state.receivedActions.append(act.action)
                let parsed = state.lastParsed
                let suggestions = state.suggestions
                let selIdx = state.selectedIndex
                state.lock.unlock()

                switch act.action {
                case .down:
                    state.lock.lock()
                    if !state.suggestions.isEmpty {
                        state.selectedIndex = (state.selectedIndex + 1) % state.suggestions.count
                    }
                    state.lock.unlock()
                case .up:
                    state.lock.lock()
                    if !state.suggestions.isEmpty {
                        state.selectedIndex = state.selectedIndex > 0 ? state.selectedIndex - 1 : state.suggestions.count - 1
                    }
                    state.lock.unlock()
                case .dismiss:
                    state.lock.lock()
                    state.selectedIndex = -1
                    state.lock.unlock()
                case .acceptTab:
                    let chosen = (selIdx >= 0 && selIdx < suggestions.count) ? suggestions[selIdx] : suggestions.first
                    if let chosen, let parsed {
                        let patch = engine.makeInsertionPatch(for: chosen, parsed: parsed)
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
                    } else {
                        server.send(.noop(NoopMessage(seq: act.seq, fallback: .completeWord)), to: connID)
                    }
                case .acceptEnter:
                    let chosen = (selIdx >= 0 && selIdx < suggestions.count) ? suggestions[selIdx] : nil
                    if let chosen, let parsed {
                        let patch = engine.makeInsertionPatch(for: chosen, parsed: parsed)
                        server.send(
                            .apply(ApplyMessage(
                                seq: act.seq,
                                replaceStart: patch.replaceStart,
                                replaceEnd: patch.replaceEnd,
                                insertText: patch.insertText,
                                newCursor: patch.newCursor,
                                keepOpen: false,
                                acceptLine: true
                            )),
                            to: connID
                        )
                    } else {
                        server.send(.noop(NoopMessage(seq: act.seq, fallback: .acceptLine)), to: connID)
                    }
                }
            default:
                break
            }
        }
        defer { server.stop() }

        // Open a real POSIX PTY so ZLE and `zle -F -w` execute identically to Terminal.app / iTerm2.
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var winSize = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&masterFD, &slaveFD, nil, nil, &winSize) == 0 else {
            Issue.record("openpty failed with errno \(errno)")
            return
        }
        defer {
            close(masterFD)
        }
        let flags = fcntl(masterFD, F_GETFL, 0)
        _ = fcntl(masterFD, F_SETFL, flags | O_NONBLOCK)

        // Create a temporary ZDOTDIR with a minimal .zshrc loading Caron's init.zsh.
        let zdotdir = workDir.appendingPathComponent("zdot", isDirectory: true)
        try FileManager.default.createDirectory(at: zdotdir, withIntermediateDirectories: true)
        let zshrcContent = """
        PROMPT='READY> '
        KEYTIMEOUT=40
        source "\(scriptURL.path)"
        """
        try zshrcContent.write(to: zdotdir.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)

        let slaveHandle = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: true)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-i"]
        proc.currentDirectoryURL = workDir
        proc.environment = [
            "ZDOTDIR": zdotdir.path,
            "CARON_SOCKET": sockPath,
            "TERM": "xterm-256color",
            "HOME": workDir.path,
            "PATH": "/usr/bin:/bin",
        ]
        proc.standardInput = slaveHandle
        proc.standardOutput = slaveHandle
        proc.standardError = slaveHandle
        try proc.run()
        defer {
            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
        }

        // Helpers to read/write the real PTY master FD.
        var transcript = ""
        func pumpOutput(timeoutMs: Int32) {
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
            var buf = [UInt8](repeating: 0, count: 4096)
            while Date() < deadline {
                let rem = Int32(max(1, deadline.timeIntervalSinceNow * 1000.0))
                var pfd = pollfd(fd: masterFD, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, min(rem, 25)) > 0 {
                    let n = read(masterFD, &buf, buf.count)
                    if n > 0, let str = String(bytes: buf[0..<n], encoding: .utf8) {
                        transcript.append(str)
                    }
                }
            }
        }

        func waitUntil(timeoutSec: Double = 2.0, _ predicate: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSec)
            while Date() < deadline {
                pumpOutput(timeoutMs: 25)
                if predicate() { return true }
            }
            return predicate()
        }

        func sendKeys(_ str: String) {
            let bytes = Array(str.utf8)
            _ = bytes.withUnsafeBytes { ptr in
                write(masterFD, ptr.baseAddress, bytes.count)
            }
        }

        // Wait for initial interactive prompt (`READY> `).
        #expect(waitUntil { transcript.contains("READY> ") }, "Interactive zsh never printed prompt: \(transcript)")

        // 1. Type `git st`, wait for server to receive bufferUpdate & open menu via `zle -F -w`.
        sendKeys("git st")
        #expect(waitUntil {
            state.lock.lock()
            defer { state.lock.unlock() }
            return state.lastBuffer == "git st" && state.sawMenuOpen
        })
        pumpOutput(timeoutMs: 80)

        // 2. Press Tab -> `zle -F -w` switched keymap to `caron-menu`, so Caron intercepts Tab and completes `git status `.
        sendKeys("\t")
        #expect(waitUntil {
            state.lock.lock()
            defer { state.lock.unlock() }
            return state.receivedActions.contains(.acceptTab)
        })
        pumpOutput(timeoutMs: 80)

        // 3. Open menu again on `git `, then press lone Esc -> instant dismiss (< 200ms thanks to KEYTIMEOUT=1 in precmd).
        sendKeys("\u{15}") // Ctrl-U clear line
        pumpOutput(timeoutMs: 60)
        sendKeys("git ")
        #expect(waitUntil {
            state.lock.lock()
            defer { state.lock.unlock() }
            return state.lastBuffer == "git "
        })
        pumpOutput(timeoutMs: 80)
        let escStart = CFAbsoluteTimeGetCurrent()
        sendKeys("\u{1B}") // Esc
        #expect(waitUntil(timeoutSec: 0.35) {
            state.lock.lock()
            defer { state.lock.unlock() }
            return state.receivedActions.contains(.dismiss)
        })
        let escElapsedMs = (CFAbsoluteTimeGetCurrent() - escStart) * 1000.0
        #expect(escElapsedMs < 250.0, "Expected instant Esc with KEYTIMEOUT=1, got \(escElapsedMs)ms")

        // 4. Clear line, verify empty buffer + Up arrow does NOT send `up` to Caron (history stays native).
        sendKeys("\u{15}")
        pumpOutput(timeoutMs: 60)
        sendKeys("\u{1B}[A")
        pumpOutput(timeoutMs: 80)
        state.lock.lock()
        let sawSpuriousUp = state.receivedActions.contains(.up)
        state.lock.unlock()
        #expect(!sawSpuriousUp, "Up arrow on empty buffer must not be intercepted by Caron")

        // 5. Enter rule with pre-selection: type `cd sub` + Enter -> completes `sub_alpha/` AND executes `cd`!
        sendKeys("\u{15}cd sub")
        #expect(waitUntil {
            state.lock.lock()
            defer { state.lock.unlock() }
            return state.lastBuffer == "cd sub" && state.selectedIndex == 0
        })
        pumpOutput(timeoutMs: 80)
        sendKeys("\r")
        pumpOutput(timeoutMs: 120)

        // Verify shell's real PWD is now inside `sub_alpha`, and check KEYTIMEOUT restored during command execution.
        sendKeys("echo PWD_IS:$PWD:KT:$KEYTIMEOUT\r")
        #expect(waitUntil { transcript.contains("PWD_IS:") && transcript.contains("/sub_alpha:KT:40") },
                "Expected cd sub + Enter to enter sub_alpha and restore KEYTIMEOUT=40 in preexec; transcript:\n\(transcript)")

        sendKeys("exit\r")
        pumpOutput(timeoutMs: 100)
    }

    @Test("Helper CLI symlink: created, refreshed on move, never replaces a real file")
    func helperCLISymlink() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("caron-link-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let appA = root.appendingPathComponent("A/MacOS")
        let appB = root.appendingPathComponent("B/MacOS")
        for dir in [home, appA, appB] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for dir in [appA, appB] {
            let cli = dir.appendingPathComponent("caron")
            try Data("#!/bin/sh\n".utf8).write(to: cli)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        }
        let link = ShellIntegrationManager.stableCLILinkURL(homeURL: home)

        #expect(ShellIntegrationManager.linkHelperCLI(executableDirectory: appA, homeURL: home))
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == appA.appendingPathComponent("caron").path)

        #expect(ShellIntegrationManager.linkHelperCLI(executableDirectory: appB, homeURL: home))
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == appB.appendingPathComponent("caron").path)

        try fm.removeItem(at: link)
        try Data("user file".utf8).write(to: link)
        #expect(!ShellIntegrationManager.linkHelperCLI(executableDirectory: appA, homeURL: home))
        #expect(try String(contentsOf: link, encoding: .utf8) == "user file")
    }

    @Test("Managed shell script sync: skips equal version, auto-updates newer version without touching .zshrc, and refuses overwriting user-edited files")
    func managedShellScriptAutoUpdate() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("caron-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let fakeHome = root.appendingPathComponent("home", isDirectory: true)
        let bundleV1 = root.appendingPathComponent("bundle-v1", isDirectory: true)
        let bundleV2 = root.appendingPathComponent("bundle-v2", isDirectory: true)
        for dir in [fakeHome, bundleV1, bundleV2] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let v1Zsh = bundleV1.appendingPathComponent("init.zsh")
        let v2Zsh = bundleV2.appendingPathComponent("init.zsh")
        try "# Caron Zsh\n# caron-script-version: 0.4.9\necho v1\n".write(to: v1Zsh, atomically: true, encoding: .utf8)
        try "# Caron Zsh\n# caron-script-version: 0.5.0\necho v2\n".write(to: v2Zsh, atomically: true, encoding: .utf8)

        let zshrc = fakeHome.appendingPathComponent(".zshrc")
        try "export MY_USER_SETTING=42\n".write(to: zshrc, atomically: true, encoding: .utf8)

        // Install v1 via ShellIntegrationManager.install -> writes init.zsh, .zshrc block, and managed-scripts.json
        let plan = ShellIntegrationManager.makeInstallPlan(for: .zsh, homeURL: fakeHome)
        _ = try ShellIntegrationManager.install(plan: plan, sourceScriptURL: v1Zsh)

        let installedZsh = ShellIntegrationManager.defaultInstalledScriptURL(for: .zsh, homeURL: fakeHome)
        let zshrcAfterInstall = try String(contentsOf: zshrc, encoding: .utf8)
        let pastDate = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: pastDate], ofItemAtPath: installedZsh.path)
        try fm.setAttributes([.modificationDate: pastDate], ofItemAtPath: zshrc.path)

        // 1. Same version / identical bytes -> .upToDate, neither init.zsh nor .zshrc is touched!
        let sameOutcomes = try ShellIntegrationManager.syncInstalledScripts(
            shells: [.zsh],
            homeURL: fakeHome,
            bundledSources: [.zsh: v1Zsh]
        )
        #expect(sameOutcomes == [.upToDate(shell: .zsh, version: "0.4.9")])
        let mtimeAfterSame = (try fm.attributesOfItem(atPath: installedZsh.path)[.modificationDate] as? Date)
        #expect(mtimeAfterSame == pastDate, "Equal version must not rewrite init.zsh or trigger spurious reload")

        // 2. Newer bundled version on unmodified installed script -> updates ONLY init.zsh, NEVER touches .zshrc!
        let updateOutcomes = try ShellIntegrationManager.syncInstalledScripts(
            shells: [.zsh],
            homeURL: fakeHome,
            bundledSources: [.zsh: v2Zsh]
        )
        #expect(updateOutcomes == [.updated(shell: .zsh, fromVersion: "0.4.9", toVersion: "0.5.0", backupURL: nil)])
        #expect(try String(contentsOf: installedZsh, encoding: .utf8).contains("echo v2"))
        #expect(try String(contentsOf: zshrc, encoding: .utf8) == zshrcAfterInstall)
        let zshrcMtimeAfterUpdate = (try fm.attributesOfItem(atPath: zshrc.path)[.modificationDate] as? Date)
        #expect(zshrcMtimeAfterUpdate == pastDate, "Auto-updating init.zsh must NEVER modify .zshrc")

        // 3. User manually edits init.zsh -> sync detects hash mismatch and refuses to overwrite!
        let v3Zsh = bundleV2.appendingPathComponent("init-v3.zsh")
        try "# Caron Zsh\n# caron-script-version: 0.5.1\necho v3\n".write(to: v3Zsh, atomically: true, encoding: .utf8)
        try "# Caron Zsh\n# caron-script-version: 0.5.0\n# my custom tweak\necho v2\n".write(to: installedZsh, atomically: true, encoding: .utf8)

        let modifiedOutcomes = try ShellIntegrationManager.syncInstalledScripts(
            shells: [.zsh],
            homeURL: fakeHome,
            bundledSources: [.zsh: v3Zsh]
        )
        #expect(modifiedOutcomes == [.userModified(shell: .zsh, installedURL: installedZsh, installedVersion: "0.5.0", bundledVersion: "0.5.1")])
        #expect(try String(contentsOf: installedZsh, encoding: .utf8).contains("# my custom tweak"),
                "User-modified init.zsh must never be silently overwritten")

        // 4. After explicit confirmation (`forceOverwriteModified: true`), backs up edited file and updates!
        let forcedOutcomes = try ShellIntegrationManager.syncInstalledScripts(
            shells: [.zsh],
            homeURL: fakeHome,
            bundledSources: [.zsh: v3Zsh],
            forceOverwriteModified: true
        )
        if case .updated(let shell, let fromVer, let toVer, let backupURL) = forcedOutcomes.first {
            #expect(shell == .zsh)
            #expect(fromVer == "0.5.0")
            #expect(toVer == "0.5.1")
            let bk = try #require(backupURL)
            #expect(try String(contentsOf: bk, encoding: .utf8).contains("# my custom tweak"))
            #expect(try String(contentsOf: installedZsh, encoding: .utf8).contains("echo v3"))
        } else {
            Issue.record("Expected forced update with backup, got \(forcedOutcomes)")
        }
    }

    @Test("CaronDoctor produces sanitized text & JSON reports, verifies live ping/AX/symlinks/shells/VS Code, and never probes DSR on Terminal.app")
    func caronDoctorDiagnosticsAndSanitization() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("caron-doc-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }

        let fakeHome = root.appendingPathComponent("Users/secret_tester", isDirectory: true)
        let fakeApp = fakeHome.appendingPathComponent("Applications/Caron.app", isDirectory: true)
        let fakeMacOS = fakeApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let vscodeUserDir = fakeHome.appendingPathComponent("Library/Application Support/Code/User", isDirectory: true)
        let caronPrefsDir = fakeHome.appendingPathComponent("Library/Application Support/Caron", isDirectory: true)
        for dir in [fakeHome, fakeMacOS, vscodeUserDir, caronPrefsDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Write minimal fake Info.plist + executable caron binary + symlink
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleShortVersionString</key><string>0.5.0</string>
        </dict></plist>
        """.write(to: fakeApp.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        let fakeCLI = fakeMacOS.appendingPathComponent("caron")
        try Data("#!/bin/sh\n".utf8).write(to: fakeCLI)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCLI.path)
        #expect(ShellIntegrationManager.linkHelperCLI(executableDirectory: fakeMacOS, homeURL: fakeHome))

        // Install Zsh hook into fakeHome
        let zshPlan = ShellIntegrationManager.makeInstallPlan(for: .zsh, homeURL: fakeHome)
        _ = try ShellIntegrationManager.install(plan: zshPlan)

        // Enable Terminal.app + VS Code in fakeHome preferences, and leave VS Code suggest conflict ON
        try """
        {"isEnabled": true, "enabledTerminals": ["com.apple.Terminal", "com.microsoft.VSCode"]}
        """.write(to: caronPrefsDir.appendingPathComponent("preferences.json"), atomically: true, encoding: .utf8)
        try """
        {"editor.accessibilitySupport": "off"}
        """.write(to: vscodeUserDir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)

        // 1. Terminal.app + offline socket: must NEVER invoke DSR probe, reports Fix hint for offline socket, scrubs username!
        final class ProbeCounter: @unchecked Sendable { var count = 0 }
        let terminalProbe = ProbeCounter()
        let reportOffline = CaronDoctor.collect(options: DoctorOptions(
            homeURL: fakeHome,
            environment: [
                "HOME": fakeHome.path,
                "SHELL": "/bin/zsh",
                "TERM_PROGRAM": "Apple_Terminal",
                "CARON_SHELL_LOADED": "zsh",
            ],
            socketPath: "/tmp/caron-absent-\(UUID().uuidString.prefix(8)).sock",
            runningAppBundleURL: fakeApp,
            probeDSR: {
                terminalProbe.count += 1
                return true
            }
        ))

        #expect(terminalProbe.count == 0, "caron doctor must never run DSR on Terminal.app")
        #expect(reportOffline.daemonRunning == false)
        #expect(reportOffline.helperLinkValid == true)
        #expect(reportOffline.currentTerminal.bundleID == "com.apple.Terminal")
        #expect(reportOffline.currentTerminal.enabledInPreferences == true)
        #expect(reportOffline.vscode.hasSuggestConflict == true)

        let text = reportOffline.formattedText()
        let json = try reportOffline.formattedJSON()

        #expect(text.contains("✓"))
        #expect(text.contains("✗"))
        #expect(text.contains("Fix:"))
        #expect(!text.contains("secret_tester"), "Personal username leaked into doctor text:\n\(text)")
        #expect(!json.contains("secret_tester"), "Personal username leaked into doctor JSON:\n\(json)")
        #expect(!text.contains(FileManager.default.homeDirectoryForCurrentUser.path), "Real home path leaked into doctor text")
        #expect(!json.contains(FileManager.default.homeDirectoryForCurrentUser.path), "Real home path leaked into doctor JSON")

        // Decode JSON round-trip cleanly
        let decoded = try JSONDecoder().decode(DoctorReport.self, from: Data(json.utf8))
        #expect(decoded.schemaVersion == 1)
        #expect(decoded.appPath == "~/Applications/Caron.app")
        #expect(decoded.helperLinkPath == "~/.config/caron/bin/caron")

        // 2. VS Code terminal invokes DSR probe cleanly
        let vscodeProbe = ProbeCounter()
        let reportVSCode = CaronDoctor.collect(options: DoctorOptions(
            homeURL: fakeHome,
            environment: [
                "HOME": fakeHome.path,
                "SHELL": "/bin/zsh",
                "TERM_PROGRAM": "vscode",
                "VSCODE_INJECTION": "1",
                "CARON_SHELL_LOADED": "zsh",
            ],
            socketPath: "/tmp/caron-absent-\(UUID().uuidString.prefix(8)).sock",
            runningAppBundleURL: fakeApp,
            probeDSR: {
                vscodeProbe.count += 1
                return true
            }
        ))
        #expect(vscodeProbe.count == 1)
        #expect(reportVSCode.currentTerminal.usesDSR == true)
        #expect(reportVSCode.currentTerminal.dsrWorked == true)
        #expect(reportVSCode.updates.configured == false)

        // 3. Configured Sparkle updates in Info.plist + SULastCheckTime: reports configured, auto=on, lastCheckDate,
        //    and NEVER leaks SUPublicEDKey in text or JSON!
        let fakePubKey = Data(repeating: 0xAB, count: 32).base64EncodedString()
        let feedURL = "https://github.com/ArturRSA19/caron/releases/latest/download/appcast.xml"
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleShortVersionString</key><string>1.0.0</string>
            <key>SUFeedURL</key><string>\(feedURL)</string>
            <key>SUPublicEDKey</key><string>\(fakePubKey)</string>
        </dict></plist>
        """.write(to: fakeApp.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        try """
        {"isEnabled": true, "automaticallyChecksForUpdates": true, "enabledTerminals": ["com.apple.Terminal"]}
        """.write(to: caronPrefsDir.appendingPathComponent("preferences.json"), atomically: true, encoding: .utf8)

        let prefsDir = fakeHome.appendingPathComponent("Library/Preferences", isDirectory: true)
        try fm.createDirectory(at: prefsDir, withIntermediateDirectories: true)
        let lastCheck = Date(timeIntervalSince1970: 1_766_050_000)
        let plistBytes = try PropertyListSerialization.data(
            fromPropertyList: ["SULastCheckTime": lastCheck],
            format: .xml,
            options: 0
        )
        try plistBytes.write(to: prefsDir.appendingPathComponent("dev.caron.app.plist"))

        let reportConfigured = CaronDoctor.collect(options: DoctorOptions(
            homeURL: fakeHome,
            environment: ["HOME": fakeHome.path, "SHELL": "/bin/zsh", "TERM_PROGRAM": "Apple_Terminal"],
            socketPath: "/tmp/caron-absent-\(UUID().uuidString.prefix(8)).sock",
            runningAppBundleURL: fakeApp
        ))
        #expect(reportConfigured.updates.configured == true)
        #expect(reportConfigured.updates.automaticChecksEnabled == true)
        #expect(reportConfigured.updates.feedURL == feedURL)
        #expect(reportConfigured.updates.lastCheckDate != nil)

        let configuredText = reportConfigured.formattedText()
        let configuredJSON = try reportConfigured.formattedJSON()
        #expect(configuredText.contains("[Updates]"))
        #expect(configuredText.contains("Configured (automatic checks: on"))
        #expect(!configuredText.contains(fakePubKey), "SUPublicEDKey must NEVER appear in caron doctor text!")
        #expect(!configuredJSON.contains(fakePubKey), "SUPublicEDKey must NEVER appear in caron doctor JSON!")
    }

    @Test("Managed script sync never downgrades a newer installed script")
    func scriptSyncNeverDowngrades() throws {
        #expect(ShellIntegrationManager.isVersion("0.10.0", newerThan: "0.9.1"))
        #expect(!ShellIntegrationManager.isVersion("0.5.0", newerThan: "0.5.0"))
        #expect(!ShellIntegrationManager.isVersion("0.4.0", newerThan: "0.5.0"))

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("caron-downgrade-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let installed = ShellIntegrationManager.defaultInstalledScriptURL(for: .zsh, homeURL: home)
        try fm.createDirectory(at: installed.deletingLastPathComponent(), withIntermediateDirectories: true)
        let newer = "# caron-script-version: 0.9.0\necho newer\n"
        try Data(newer.utf8).write(to: installed)
        let bundled = root.appendingPathComponent("bundled-init.zsh")
        try Data("# caron-script-version: 0.5.0\necho older\n".utf8).write(to: bundled)

        let outcomes = try ShellIntegrationManager.syncInstalledScripts(
            shells: [.zsh], homeURL: home, bundledSources: [.zsh: bundled]
        )
        #expect(outcomes.count == 1)
        if case .upToDate = outcomes[0] {} else { Issue.record("expected upToDate, got \(outcomes[0])") }
        #expect(try String(contentsOf: installed, encoding: .utf8) == newer)
    }
}
