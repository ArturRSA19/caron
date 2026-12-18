import Darwin
import Foundation
import IPC
import Parser
import ShellIntegration
import SpecEngine
import Testing

@Suite("Phase 3 Bash, Fish, DSR & Hook Compatibility Tests", .serialized)
struct Phase3ShellPTYTests {

    // MARK: - Helpers

    private static let bash5Path = "/opt/homebrew/bin/bash"
    private static let fishPath = "/opt/homebrew/bin/fish"
    private static let starshipPath = "/opt/homebrew/bin/starship"
    private static let bashPreexecPath = "/opt/homebrew/etc/profile.d/bash-preexec.sh"

    private func builtCaronCLIPath() throws -> String {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let repoRoot = testFileURL
            .deletingLastPathComponent() // IPCIntegrationTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let candidates = [
            repoRoot.appendingPathComponent(".build/debug/caron").path,
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/caron").path,
            repoRoot.appendingPathComponent(".build/release/caron").path,
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        throw NSError(domain: "CaronTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Built `caron` CLI not found in .build/debug/caron",
        ])
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTempSocketPath() -> String {
        "/tmp/caron-p3-\(UUID().uuidString.prefix(8)).sock"
    }

    /// Faithfully mirrors `AppCoordinator` behavior for headless PTY integration tests.
    private final class MockCaronDaemon: @unchecked Sendable {
        let socketPath: String
        let server: IPCServer
        let engine: CompletionEngine
        let lock = NSLock()

        var shellKind: ShellKind = .zsh
        var lastParsed: ParsedCommand?
        var suggestions: [Suggestion] = []
        var selectedIndex: Int = -1
        var isMenuOpen: Bool = false
        var lastBuffer: String = ""
        var bufferUpdateCount: Int = 0
        var receivedActions: [KeyActionKind] = []
        var lastCursorRow: Int?
        var lastCursorCol: Int?
        var sawPromptReady = false
        var sawCommandStart = false

        init(socketPath: String) {
            self.socketPath = socketPath
            self.server = IPCServer(socketPath: socketPath)
            self.engine = CompletionEngine(frecency: FrecencyStore(fileURL: nil))
        }

        func start() throws {
            try server.start { [weak self] event in
                guard let self, case .message(let connID, let msg) = event else { return }
                self.handle(msg, connID: connID)
            }
        }

        func stop() {
            server.stop()
            unlink(socketPath)
        }

        private func handle(_ msg: ShellToAppMessage, connID: IPCConnectionID) {
            switch msg {
            case .hello(let h):
                lock.lock()
                shellKind = ShellKind(shellName: h.shell)
                lock.unlock()
                server.send(.helloAck(HelloAckMessage(appVersion: "0.3.0-test")), to: connID)

            case .commandStart:
                lock.lock()
                sawCommandStart = true
                isMenuOpen = false
                selectedIndex = -1
                lock.unlock()

            case .promptReady:
                lock.lock()
                sawPromptReady = true
                isMenuOpen = false
                selectedIndex = -1
                lock.unlock()

            case .goodbye:
                lock.lock()
                isMenuOpen = false
                selectedIndex = -1
                lock.unlock()

            case .bufferUpdate(let upd):
                let trimmed = upd.buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    lock.lock()
                    bufferUpdateCount += 1
                    lastBuffer = ""
                    lastParsed = nil
                    suggestions = []
                    selectedIndex = -1
                    isMenuOpen = false
                    lock.unlock()
                    if upd.ephemeral != true {
                        server.send(.menuState(MenuStateMessage(seq: upd.seq, open: false, itemCount: 0)), to: connID)
                    }
                    return
                }

                let res = engine.complete(buffer: upd.buffer, cursor: upd.cursor, cwd: upd.cwd)
                let typedWord = res.parsed.activeOptionValue?.valuePrefix ?? res.parsed.currentWord
                let preselect = res.suggestions.first.map {
                    CompletionEngine.enterShouldComplete(word: typedWord, with: $0)
                } ?? false

                lock.lock()
                if let s = upd.shell { shellKind = ShellKind(shellName: s) }
                bufferUpdateCount += 1
                lastBuffer = upd.buffer
                lastParsed = res.parsed
                suggestions = res.suggestions
                selectedIndex = preselect ? 0 : -1
                isMenuOpen = !res.suggestions.isEmpty
                if let r = upd.cursorRow { lastCursorRow = r }
                if let c = upd.cursorCol { lastCursorCol = c }
                lock.unlock()

                if upd.ephemeral != true {
                    server.send(
                        .menuState(MenuStateMessage(seq: upd.seq, open: !res.suggestions.isEmpty, itemCount: res.suggestions.count)),
                        to: connID
                    )
                }

            case .keyAction(let act):
                let expectReply = act.expectReply ?? false
                if let b = act.buffer, b.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lock.lock()
                    isMenuOpen = false
                    selectedIndex = -1
                    lock.unlock()
                    if expectReply || act.action == .acceptTab || act.action == .acceptEnter {
                        let fb: FallbackAction
                        switch act.action {
                        case .up: fb = .historyUp
                        case .down: fb = .historyDown
                        case .acceptTab: fb = .completeWord
                        case .acceptEnter: fb = .acceptLine
                        case .dismiss: fb = .none
                        }
                        server.send(.noop(NoopMessage(seq: act.seq, fallback: fb)), to: connID)
                    }
                    return
                }

                lock.lock()
                if let s = act.shell { shellKind = ShellKind(shellName: s) }
                receivedActions.append(act.action)
                let open = isMenuOpen
                let parsed = lastParsed
                let list = suggestions
                var sel = selectedIndex
                let sk = shellKind
                lock.unlock()

                switch act.action {
                case .down:
                    if open && !list.isEmpty {
                        sel = (sel + 1) % list.count
                        lock.lock(); selectedIndex = sel; lock.unlock()
                        if expectReply {
                            server.send(.noop(NoopMessage(seq: act.seq, fallback: .none)), to: connID)
                        }
                    } else if expectReply {
                        server.send(.noop(NoopMessage(seq: act.seq, fallback: .historyDown)), to: connID)
                    }

                case .up:
                    if open && !list.isEmpty {
                        sel = sel > 0 ? sel - 1 : list.count - 1
                        lock.lock(); selectedIndex = sel; lock.unlock()
                        if expectReply {
                            server.send(.noop(NoopMessage(seq: act.seq, fallback: .none)), to: connID)
                        }
                    } else if expectReply {
                        server.send(.noop(NoopMessage(seq: act.seq, fallback: .historyUp)), to: connID)
                    }

                case .dismiss:
                    lock.lock()
                    isMenuOpen = false
                    selectedIndex = -1
                    lock.unlock()
                    if expectReply {
                        server.send(.noop(NoopMessage(seq: act.seq, fallback: .none)), to: connID)
                    }

                case .acceptTab:
                    let chosen = (open && sel >= 0 && sel < list.count) ? list[sel] : (open ? list.first : nil)
                    if let chosen, let parsed {
                        let patch = engine.makeInsertionPatch(for: chosen, parsed: parsed, shell: sk)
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
                        if !patch.keepOpen {
                            lock.lock(); isMenuOpen = false; selectedIndex = -1; lock.unlock()
                        }
                    } else {
                        server.send(.noop(NoopMessage(seq: act.seq, fallback: .completeWord)), to: connID)
                    }

                case .acceptEnter:
                    let chosen = (open && sel >= 0 && sel < list.count) ? list[sel] : nil
                    if let chosen, let parsed {
                        let patch = engine.makeInsertionPatch(for: chosen, parsed: parsed, shell: sk)
                        lock.lock(); isMenuOpen = false; selectedIndex = -1; lock.unlock()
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
                        lock.lock(); isMenuOpen = false; selectedIndex = -1; lock.unlock()
                        server.send(.noop(NoopMessage(seq: act.seq, fallback: .acceptLine)), to: connID)
                    }
                }
            }
        }
    }

    private final class PTYSession {
        private(set) var masterFD: Int32
        let process: Process
        var transcript: String = ""
        /// When non-nil, simulates a real terminal replying to `\e[6n` with e.g. `\e[12;15R`.
        var simulatedDSRReply: String? = nil
        var dsrQueriesObserved: Int = 0

        init(
            executable: String,
            arguments: [String],
            cwd: URL,
            environment: [String: String]
        ) throws {
            var mFD: Int32 = -1
            var sFD: Int32 = -1
            var ws = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
            guard openpty(&mFD, &sFD, nil, nil, &ws) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            let flags = fcntl(mFD, F_GETFL, 0)
            _ = fcntl(mFD, F_SETFL, flags | O_NONBLOCK)
            self.masterFD = mFD

            let slaveHandle = FileHandle(fileDescriptor: sFD, closeOnDealloc: true)
            let proc = Process()
            // Establish a genuine controlling terminal (`setsid` + `TIOCSCTTY`) before exec'ing the
            // shell so Bash job control, Fish interactive TTY, and `/dev/tty` DSR behave identically
            // to Terminal.app / iTerm2 / Ghostty.
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = [
                "-c",
                """
                import os, fcntl, termios, signal, sys
                pid = os.fork()
                if pid > 0:
                    signal.signal(signal.SIGTERM, lambda s, f: os.kill(pid, signal.SIGTERM))
                    _, st = os.waitpid(pid, 0)
                    os._exit(os.WEXITSTATUS(st) if os.WIFEXITED(st) else 1)
                os.setsid()
                fcntl.ioctl(0, termios.TIOCSCTTY, 0)
                os.execv(sys.argv[1], sys.argv[1:])
                """,
                executable,
            ] + arguments
            proc.currentDirectoryURL = cwd
            proc.environment = environment
            proc.standardInput = slaveHandle
            proc.standardOutput = slaveHandle
            proc.standardError = slaveHandle
            try proc.run()
            self.process = proc
        }

        deinit {
            closeSession()
        }

        func closeSession() {
            if process.isRunning {
                process.terminate()
                let deadline = Date().addingTimeInterval(0.5)
                while process.isRunning && Date() < deadline {
                    usleep(10_000)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            // Idempotent: closeSession() runs from both `defer` and `deinit`. Closing the same number
            // twice would close whatever another concurrently running test opened in between.
            if masterFD >= 0 {
                Darwin.close(masterFD)
                masterFD = -1
            }
        }

        func sendKeys(_ str: String) {
            let bytes = Array(str.utf8)
            _ = bytes.withUnsafeBytes { ptr in
                Darwin.write(masterFD, ptr.baseAddress, bytes.count)
            }
        }

        func pump(timeoutMs: Int32) {
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
            var buf = [UInt8](repeating: 0, count: 4096)
            while Date() < deadline {
                let rem = Int32(max(1, deadline.timeIntervalSinceNow * 1000.0))
                var pfd = pollfd(fd: masterFD, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, min(rem, 5)) > 0 {
                    let n = Darwin.read(masterFD, &buf, buf.count)
                    if n > 0, let chunk = String(bytes: buf[0..<n], encoding: .utf8) {
                        transcript.append(chunk)
                        // Reply to VT100 Primary Device Attributes (`\e[0c` / `\e[c`) just like a real
                        // macOS terminal emulator so Fish 4.x completes its startup capability probe immediately.
                        if chunk.contains("\u{1B}[0c") || chunk.contains("\u{1B}[c") {
                            sendKeys("\u{1B}[?1;2c")
                        }
                        if chunk.contains("\u{1B}[6n") {
                            dsrQueriesObserved += 1
                            if let reply = simulatedDSRReply {
                                sendKeys(reply)
                            }
                        }
                    }
                }
            }
        }

        func waitUntil(timeoutSec: Double = 3.0, _ predicate: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSec)
            while Date() < deadline {
                pump(timeoutMs: 25)
                if predicate() { return true }
            }
            return predicate()
        }
    }

    // MARK: - 1. Multi-Shell Installer / Uninstaller Tests

    @Test("ShellIntegrationManager backs up, installs, preserves config, and uninstalls cleanly for Bash and Fish")
    func bashAndFishInstallerBackupAndUninstall() throws {
        let fakeHome = try makeTempDir("caron-home-p3")
        defer { try? FileManager.default.removeItem(at: fakeHome) }

        // Bash (~/.bashrc)
        let bashrc = fakeHome.appendingPathComponent(".bashrc")
        let bashOriginal = """
        eval "$(starship init bash)"
        bind '" ": magic-space'
        """
        try bashOriginal.write(to: bashrc, atomically: true, encoding: .utf8)

        let bashPlan = ShellIntegrationManager.makeInstallPlan(
            for: .bash,
            cliBinaryPath: "/Applications/Caron.app/Contents/MacOS/caron",
            homeURL: fakeHome
        )
        #expect(bashPlan.shell == .bash)
        #expect(bashPlan.configFileURL.path == bashrc.path)
        #expect(!bashPlan.alreadyInstalled)
        #expect(bashPlan.snippetToAdd.contains("CARON_CLI"))
        #expect(bashPlan.snippetToAdd.contains("init.bash"))

        let bashRes = try ShellIntegrationManager.install(plan: bashPlan)
        #expect(bashRes.backupURL != nil)
        #expect(bashRes.modifiedConfigFile)
        #expect(FileManager.default.fileExists(atPath: bashPlan.installedScriptURL.path))
        #expect(ShellIntegrationManager.isInstalled(shell: .bash, homeURL: fakeHome))

        let bashInstalledContent = try String(contentsOf: bashrc, encoding: .utf8)
        #expect(bashInstalledContent.contains("starship init bash"))
        #expect(bashInstalledContent.contains("magic-space"))

        let bashUn = try ShellIntegrationManager.uninstall(shell: .bash, homeURL: fakeHome)
        #expect(bashUn.removedBlockFromConfig)
        #expect(bashUn.removedScriptFile)
        #expect(!ShellIntegrationManager.isInstalled(shell: .bash, homeURL: fakeHome))
        let bashRestored = try String(contentsOf: bashrc, encoding: .utf8)
        #expect(bashRestored.trimmingCharacters(in: .whitespacesAndNewlines) == bashOriginal.trimmingCharacters(in: .whitespacesAndNewlines))

        // Fish (~/.config/fish/config.fish)
        let fishConfig = ShellIntegrationManager.defaultFishConfigURL(homeURL: fakeHome)
        try FileManager.default.createDirectory(at: fishConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fishOriginal = """
        set -g fish_greeting ""
        starship init fish | source
        """
        try fishOriginal.write(to: fishConfig, atomically: true, encoding: .utf8)

        let fishPlan = ShellIntegrationManager.makeInstallPlan(
            for: .fish,
            cliBinaryPath: "/Applications/Caron.app/Contents/MacOS/caron",
            homeURL: fakeHome
        )
        #expect(fishPlan.shell == .fish)
        #expect(fishPlan.snippetToAdd.contains("init.fish"))
        #expect(fishPlan.snippetToAdd.contains("set -gx CARON_CLI"))

        let fishRes = try ShellIntegrationManager.install(plan: fishPlan)
        #expect(fishRes.backupURL != nil)
        #expect(ShellIntegrationManager.isInstalled(shell: .fish, homeURL: fakeHome))
        let fishInstalledContent = try String(contentsOf: fishConfig, encoding: .utf8)
        #expect(fishInstalledContent.contains("starship init fish | source"))

        let fishUn = try ShellIntegrationManager.uninstall(shell: .fish, homeURL: fakeHome)
        #expect(fishUn.removedBlockFromConfig)
        #expect(fishUn.removedScriptFile)
        #expect(!ShellIntegrationManager.isInstalled(shell: .fish, homeURL: fakeHome))
        let fishRestored = try String(contentsOf: fishConfig, encoding: .utf8)
        #expect(fishRestored.trimmingCharacters(in: .whitespacesAndNewlines) == fishOriginal.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - 2. Frozen Server Hard Timeout Guarantee (`caron ipc`)

    @Test("caron ipc enforces strict timeout when Caron daemon accepts a connection and hangs")
    func caronIPCHelperFrozenServerTimeout() throws {
        let cliPath = try builtCaronCLIPath()
        let sockPath = makeTempSocketPath()
        defer { unlink(sockPath) }

        // Open a frozen Unix socket that accepts connections and never sends any bytes.
        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { Darwin.close(listenFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(sockPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            bytes.withUnsafeBytes { src in dst.copyMemory(from: src) }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bound == 0)
        #expect(Darwin.listen(listenFD, 4) == 0)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: cliPath)
        proc.arguments = [
            "ipc", "--socket", sockPath, "--wait", "--timeout-ms", "50", "--seq", "1",
            "--payload", "{\"v\":1,\"type\":\"keyAction\",\"sessionId\":\"s\",\"seq\":1,\"action\":\"acceptTab\",\"expectReply\":true}",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        let t0 = CFAbsoluteTimeGetCurrent()
        try proc.run()
        proc.waitUntilExit()
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        #expect(proc.terminationStatus != 0)
        #expect(elapsedMs < 1000.0, "Frozen daemon must never hang caron ipc (50 ms timeout + process launch under load); got \(elapsedMs)ms")
    }

    // MARK: - 3. Zsh Auto-Reload Shortcut Preservation & DSR Safety

    @Test("Zsh preserves user shortcuts across auto-reload, skips DSR on Terminal.app, and protects DSR typeahead")
    func zshAutoReloadAndDSRSafetyPTYTest() throws {
        let cliPath = try builtCaronCLIPath()
        let bundledZsh = try #require(ShellIntegrationManager.bundledZshInitURL())
        let workDir = try makeTempDir("caron-zsh-p3")
        defer { try? FileManager.default.removeItem(at: workDir) }

        // Copy init.zsh so we can bump its mtime to trigger real auto-reload.
        let mutableInit = workDir.appendingPathComponent("init.zsh")
        try FileManager.default.copyItem(at: bundledZsh, to: mutableInit)

        let zdot = workDir.appendingPathComponent("zdot", isDirectory: true)
        try FileManager.default.createDirectory(at: zdot, withIntermediateDirectories: true)
        let zshrc = """
        PROMPT='ZREADY> '
        _my_custom_tab() { LBUFFER+="CUSTOM_TAB_OK"; }
        zle -N _my_custom_tab
        bindkey '^I' _my_custom_tab
        source "\(mutableInit.path)"
        """
        try zshrc.write(to: zdot.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)

        let pty = try PTYSession(
            executable: "/bin/zsh",
            arguments: ["-i"],
            cwd: workDir,
            environment: [
                "ZDOTDIR": zdot.path,
                "CARON_SOCKET": "/tmp/caron-offline-\(UUID().uuidString).sock",
                "CARON_CLI": cliPath,
                "TERM_PROGRAM": "Apple_Terminal",
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "PATH": "/usr/bin:/bin",
            ]
        )
        defer { pty.closeSession() }

        #expect(pty.waitUntil { pty.transcript.contains("ZREADY> ") })

        // Trigger auto-reload by modifying init.zsh's mtime in the future, then pressing Enter for a new precmd.
        let futureDate = Date().addingTimeInterval(10)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: mutableInit.path)
        pty.sendKeys("\r")
        pty.pump(timeoutMs: 150)

        // Press Tab on empty/closed menu -> user's custom widget MUST still fire after auto-reload!
        pty.sendKeys("\t")
        #expect(pty.waitUntil { pty.transcript.contains("CUSTOM_TAB_OK") },
                "User Tab widget was lost after init.zsh auto-reload: \(pty.transcript)")

        // Terminal.app MUST NEVER emit `\e[6n` DSR!
        pty.sendKeys("\u{15}echo hello\r")
        #expect(pty.waitUntil { pty.transcript.contains("hello") })
        #expect(pty.dsrQueriesObserved == 0, "Terminal.app must never receive DSR \\e[6n]")

        // Now verify DSR typeahead safety in Zsh with a LIVE daemon + CARON_FORCE_DSR=1.
        let dsrSock = makeTempSocketPath()
        let dsrDaemon = MockCaronDaemon(socketPath: dsrSock)
        try dsrDaemon.start()
        defer { dsrDaemon.stop() }

        let ptyDSR = try PTYSession(
            executable: "/bin/zsh",
            arguments: ["-i"],
            cwd: workDir,
            environment: [
                "ZDOTDIR": zdot.path,
                "CARON_SOCKET": dsrSock,
                "CARON_CLI": cliPath,
                "CARON_FORCE_DSR": "1",
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "PATH": "/usr/bin:/bin",
            ]
        )
        defer { ptyDSR.closeSession() }
        ptyDSR.simulatedDSRReply = "\u{1B}[8;12R"

        #expect(ptyDSR.waitUntil { ptyDSR.transcript.contains("ZREADY> ") })
        // Type immediately after prompt without pausing! Using `""` in command ensures
        // `"TYPEAHEAD_ZSH_OK"` only appears in transcript if Zsh actually executed the line intact.
        ptyDSR.sendKeys("echo TYPEAHEAD_\"\"ZSH_OK\r")
        #expect(ptyDSR.waitUntil { ptyDSR.transcript.contains("TYPEAHEAD_ZSH_OK") },
                "Zsh DSR lost typeahead: \(ptyDSR.transcript)")
        #expect(!ptyDSR.transcript.contains(";12R"), "DSR garbage leaked into Zsh output: \(ptyDSR.transcript)")
        // Also verify idle typing obtains real DSR coordinates cleanly without garbage.
        ptyDSR.sendKeys("git ")
        #expect(ptyDSR.waitUntil {
            dsrDaemon.lock.lock(); defer { dsrDaemon.lock.unlock() }
            return dsrDaemon.lastCursorRow == 8 && dsrDaemon.lastCursorCol != nil
        }, "Expected Zsh DSR to report cursorRow=8 on idle experimental terminal")
        #expect(!ptyDSR.transcript.contains(";12R"))
    }

    // MARK: - 4. Bash 5 Real PTY Tests (Full Flow, Bracketed Paste, coproc, vi mode, Auto-Reload)

    @Test("Interactive Bash 5 PTY: Tab, ↑/↓, Enter with/without highlight, fast Esc, bracketed paste, coproc, auto-reload")
    func interactiveBash5RealPTYTest() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.bash5Path) else {
            Issue.record("Homebrew bash 5 not installed at \(Self.bash5Path)")
            return
        }
        let cliPath = try builtCaronCLIPath()
        let bundledBash = try #require(ShellIntegrationManager.bundledBashInitURL())
        let workDir = try makeTempDir("caron-bash-p3")
        defer { try? FileManager.default.removeItem(at: workDir) }

        let subAlpha = workDir.appendingPathComponent("sub_alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: subAlpha, withIntermediateDirectories: true)

        let mutableInit = workDir.appendingPathComponent("init.bash")
        try FileManager.default.copyItem(at: bundledBash, to: mutableInit)

        let sockPath = makeTempSocketPath()
        let daemon = MockCaronDaemon(socketPath: sockPath)
        try daemon.start()
        defer { daemon.stop() }

        let rcFile = workDir.appendingPathComponent("bashrc")
        let rcContent = """
        PS1='BREADY> '
        bind 'set keyseq-timeout 500'
        _user_custom_tab() { READLINE_LINE="${READLINE_LINE}USER_TAB_OK"; READLINE_POINT=${#READLINE_LINE}; }
        bind -m emacs -x '"\\C-i": _user_custom_tab'
        source "\(mutableInit.path)"
        """
        try rcContent.write(to: rcFile, atomically: true, encoding: .utf8)

        let pty = try PTYSession(
            executable: Self.bash5Path,
            arguments: ["--rcfile", rcFile.path, "-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": sockPath,
                "CARON_CLI": cliPath,
                "TERM_PROGRAM": "Apple_Terminal",
                "TERM": "xterm-256color",
                "LC_ALL": "en_US.UTF-8",
                "HOME": workDir.path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { pty.closeSession() }

        #expect(pty.waitUntil { pty.transcript.contains("BREADY> ") }, "Bash 5 never reached prompt: \(pty.transcript)")

        // 1. Tab completion (`git st` + Tab -> `git status `)
        pty.sendKeys("git st")
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.lastBuffer == "git st" && daemon.isMenuOpen
        })
        pty.sendKeys("\t")
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.receivedActions.contains(.acceptTab)
        })
        pty.pump(timeoutMs: 120)
        #expect(pty.transcript.contains("git status"), "Expected Tab to complete `git status` in Bash: \(pty.transcript)")

        // 2. ↑ / ↓ navigation + fast Esc (< 250 ms via keyseq-timeout 10)
        pty.sendKeys("\u{15}") // Ctrl-U
        pty.pump(timeoutMs: 60)
        pty.sendKeys("git ")
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.lastBuffer == "git " && daemon.isMenuOpen
        })
        pty.sendKeys("\u{1B}[B") // Down arrow
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.receivedActions.contains(.down) && daemon.selectedIndex == 0
        })
        pty.sendKeys("\u{1B}[A") // Up arrow
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.receivedActions.contains(.up)
        })

        let escStart = CFAbsoluteTimeGetCurrent()
        pty.sendKeys("\u{1B}") // Lone Esc
        #expect(pty.waitUntil(timeoutSec: 0.4) {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.receivedActions.contains(.dismiss)
        })
        let escElapsedMs = (CFAbsoluteTimeGetCurrent() - escStart) * 1000.0
        #expect(escElapsedMs < 250.0, "Expected instant Esc in Bash with keyseq-timeout 10, got \(escElapsedMs)ms")

        // 3. Enter WITHOUT highlight runs command as typed (`echo AS_TYPED_BASH`)
        pty.sendKeys("\u{15}echo AS_TYPED_BASH\r")
        #expect(pty.waitUntil { pty.transcript.contains("AS_TYPED_BASH") })

        // 4. Enter WITH pre-selection (`cd sub` + Enter -> completes `sub_alpha/` AND executes `cd`!)
        pty.sendKeys("cd sub")
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.lastBuffer == "cd sub" && daemon.selectedIndex == 0
        })
        pty.sendKeys("\r")
        pty.pump(timeoutMs: 150)

        // Check PWD is now sub_alpha AND keyseq-timeout was restored to user's 500 during command execution!
        pty.sendKeys("echo BASH_PWD:$PWD:KT:$(bind -V | grep keyseq-timeout)\r")
        #expect(pty.waitUntil {
            pty.transcript.contains("/sub_alpha:KT:keyseq-timeout is set to `500'")
        }, "Expected cd sub + Enter to enter sub_alpha and restore keyseq-timeout=500; transcript:\n\(pty.transcript)")

        // 5. Empty-buffer Up arrow MUST NOT send `up` to Caron (history stays native)
        daemon.lock.lock()
        let upCountBefore = daemon.receivedActions.filter { $0 == .up }.count
        daemon.lock.unlock()
        pty.sendKeys("\u{1B}[A")
        pty.pump(timeoutMs: 100)
        daemon.lock.lock()
        let upCountAfter = daemon.receivedActions.filter { $0 == .up }.count
        daemon.lock.unlock()
        #expect(upCountAfter == upCountBefore, "Empty-buffer Up arrow must not call Caron in Bash")
        pty.sendKeys("\u{15}")
        pty.pump(timeoutMs: 60)

        // 6. Bracketed paste MUST NOT fire per-character bufferUpdate calls!
        daemon.lock.lock()
        let updatesBeforePaste = daemon.bufferUpdateCount
        daemon.lock.unlock()
        pty.sendKeys("\u{1B}[200~echo pasted_twenty_chars_ok\u{1B}[201~")
        pty.pump(timeoutMs: 150)
        daemon.lock.lock()
        let updatesAfterPaste = daemon.bufferUpdateCount
        daemon.lock.unlock()
        #expect(updatesAfterPaste - updatesBeforePaste <= 1,
                "Bracketed paste must not fire per-char IPC calls; fired \(updatesAfterPaste - updatesBeforePaste)")
        pty.sendKeys("\u{15}")
        pty.pump(timeoutMs: 60)

        // 7. User's own `coproc` MUST keep working alongside Caron's FIFO bridge!
        pty.sendKeys("coproc USER_CP { cat; }; echo CP_ALIVE >&${USER_CP[1]}; read -r cp_res <&${USER_CP[0]}; echo RES:$cp_res; exec {USER_CP[1]}>&-\r")
        #expect(pty.waitUntil { pty.transcript.contains("RES:CP_ALIVE") },
                "Caron must not interfere with user coproc in Bash: \(pty.transcript)")

        // 8. Auto-reload preserves user's custom Tab binding!
        let futureDate = Date().addingTimeInterval(15)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: mutableInit.path)
        pty.sendKeys("\r")
        pty.pump(timeoutMs: 150)
        // Menu is closed on empty buffer -> pressing Tab MUST invoke `_user_custom_tab`!
        pty.sendKeys("\t")
        #expect(pty.waitUntil { pty.transcript.contains("USER_TAB_OK") },
                "User custom Tab binding lost after Bash auto-reload: \(pty.transcript)")

        // Terminal.app never received DSR `\e[6n]`
        #expect(pty.dsrQueriesObserved == 0)
        #expect(daemon.lastCursorRow == nil && daemon.lastCursorCol == nil)
    }

    @Test("Bash 5 offline (app closed) and `set -o vi` disable cleanly without lag or error")
    func bash5OfflineAndViModeTest() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.bash5Path) else { return }
        let cliPath = try builtCaronCLIPath()
        let bundledBash = try #require(ShellIntegrationManager.bundledBashInitURL())
        let workDir = try makeTempDir("caron-bash-off")
        defer { try? FileManager.default.removeItem(at: workDir) }

        // Offline test
        let rcOffline = workDir.appendingPathComponent("bashrc_offline")
        try "PS1='BOFF> '\nsource \"\(bundledBash.path)\"\n".write(to: rcOffline, atomically: true, encoding: .utf8)

        let t0 = CFAbsoluteTimeGetCurrent()
        let ptyOff = try PTYSession(
            executable: Self.bash5Path,
            arguments: ["--rcfile", rcOffline.path, "-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": "/tmp/caron-absent-\(UUID().uuidString).sock",
                "CARON_CLI": cliPath,
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { ptyOff.closeSession() }
        #expect(ptyOff.waitUntil { ptyOff.transcript.contains("BOFF> ") })
        ptyOff.sendKeys("echo OFFLINE_BASH_OK\r")
        #expect(ptyOff.waitUntil { ptyOff.transcript.contains("OFFLINE_BASH_OK") })
        let elapsed = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        #expect(elapsed < 2000.0)

        // Vi mode test (`set -o vi` -> Caron disables itself cleanly)
        let rcVi = workDir.appendingPathComponent("bashrc_vi")
        try "PS1='BVI> '\nset -o vi\nsource \"\(bundledBash.path)\"\n".write(to: rcVi, atomically: true, encoding: .utf8)
        let ptyVi = try PTYSession(
            executable: Self.bash5Path,
            arguments: ["--rcfile", rcVi.path, "-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": "/tmp/caron-absent-\(UUID().uuidString).sock",
                "CARON_CLI": cliPath,
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { ptyVi.closeSession() }
        #expect(ptyVi.waitUntil { ptyVi.transcript.contains("BVI> ") })
        ptyVi.sendKeys("echo VI_LOADED:${CARON_BASH_LOADED:-NONE}\r")
        #expect(ptyVi.waitUntil { ptyVi.transcript.contains("VI_LOADED:NONE") },
                "Caron should cleanly disable under `set -o vi`: \(ptyVi.transcript)")
    }

    // MARK: - 5. Bash + Real Starship + Real bash-preexec Compatibility Tests

    @Test("Bash 5 cooperates non-destructively with real bash-preexec + Starship AND array PROMPT_COMMAND + DEBUG trap")
    func bashStarshipAndBashPreexecPTYTest() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.bash5Path),
              FileManager.default.isExecutableFile(atPath: Self.starshipPath),
              FileManager.default.fileExists(atPath: Self.bashPreexecPath)
        else {
            Issue.record("Expected bash 5, starship, and bash-preexec installed via Homebrew")
            return
        }
        let cliPath = try builtCaronCLIPath()
        let bundledBash = try #require(ShellIntegrationManager.bundledBashInitURL())
        let workDir = try makeTempDir("caron-bash-hooks")
        defer { try? FileManager.default.removeItem(at: workDir) }

        let sockPath = makeTempSocketPath()
        let daemon = MockCaronDaemon(socketPath: sockPath)
        try daemon.start()
        defer { daemon.stop() }

        // Minimal starship config so prompt contains predictable marker `STAR>`
        let starshipCfg = workDir.appendingPathComponent("starship.toml")
        try "format = 'STAR> '\nadd_newline = false\n".write(to: starshipCfg, atomically: true, encoding: .utf8)

        // Scenario A: bash-preexec + Starship + Caron
        let rcPreexec = workDir.appendingPathComponent("bashrc_preexec")
        let rcPreexecContent = """
        source "\(Self.bashPreexecPath)"
        eval "$("\(Self.starshipPath)" init bash)"
        _my_precmd_hits=0
        _my_preexec_hits=0
        _my_precmd() { (( _my_precmd_hits += 1 )); }
        _my_preexec() { (( _my_preexec_hits += 1 )); }
        precmd_functions+=(_my_precmd)
        preexec_functions+=(_my_preexec)
        source "\(bundledBash.path)"
        """
        try rcPreexecContent.write(to: rcPreexec, atomically: true, encoding: .utf8)

        let ptyA = try PTYSession(
            executable: Self.bash5Path,
            arguments: ["--rcfile", rcPreexec.path, "-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": sockPath,
                "CARON_CLI": cliPath,
                "STARSHIP_CONFIG": starshipCfg.path,
                "TERM_PROGRAM": "Apple_Terminal",
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { ptyA.closeSession() }

        #expect(ptyA.waitUntil(timeoutSec: 4.0) { ptyA.transcript.contains("STAR> ") },
                "Starship + bash-preexec prompt failed to render: \(ptyA.transcript)")

        // Run a command so both preexec & precmd hooks fire, then inspect all hooks!
        ptyA.sendKeys("true\r")
        ptyA.pump(timeoutMs: 150)
        ptyA.sendKeys("echo HOOKS:${precmd_functions[*]}::${preexec_functions[*]}::$_my_precmd_hits::$_my_preexec_hits\r")
        #expect(ptyA.waitUntil {
            ptyA.transcript.contains("starship_precmd")
                && ptyA.transcript.contains("_caron_precmd")
                && ptyA.transcript.contains("_caron_preexec")
                && ptyA.transcript.contains("_my_precmd")
                && ptyA.transcript.contains("_my_preexec")
        }, "Expected bash-preexec arrays to preserve starship, user, and caron hooks: \(ptyA.transcript)")

        // Verify Caron Tab completion still works with Starship + bash-preexec active!
        ptyA.sendKeys("git st")
        #expect(ptyA.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.lastBuffer == "git st" && daemon.isMenuOpen
        })
        ptyA.sendKeys("\t")
        #expect(ptyA.waitUntil { ptyA.transcript.contains("git status") })

        // Scenario B: Array PROMPT_COMMAND (Bash 5.1+) + existing DEBUG trap + Starship (NO bash-preexec)
        let rcChain = workDir.appendingPathComponent("bashrc_chain")
        let rcChainContent = """
        _orig_pc_count=0
        _orig_dbg_count=0
        _orig_pc() { _last_seen_rc=$?; (( _orig_pc_count += 1 )); return $_last_seen_rc; }
        PROMPT_COMMAND=(_orig_pc)
        trap '(( _orig_dbg_count += 1 ))' DEBUG
        PS1='CHAIN> '
        source "\(bundledBash.path)"
        """
        try rcChainContent.write(to: rcChain, atomically: true, encoding: .utf8)

        let ptyB = try PTYSession(
            executable: Self.bash5Path,
            arguments: ["--rcfile", rcChain.path, "-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": sockPath,
                "CARON_CLI": cliPath,
                "TERM_PROGRAM": "Apple_Terminal",
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { ptyB.closeSession() }

        #expect(ptyB.waitUntil { ptyB.transcript.contains("CHAIN> ") })
        // Execute a command returning exit status 7, verify $? and both existing hooks ran!
        ptyB.sendKeys("(exit 7)\r")
        ptyB.pump(timeoutMs: 120)
        ptyB.sendKeys("echo CHAIN_RES:RC=${_last_seen_rc}:PC=${_orig_pc_count}:DBG=${_orig_dbg_count}:ARR=$(declare -p PROMPT_COMMAND)\r")
        #expect(ptyB.waitUntil {
            ptyB.transcript.contains("CHAIN_RES:RC=7:")
                && ptyB.transcript.contains("declare -a PROMPT_COMMAND=")
                && ptyB.transcript.contains("_orig_pc")
                && ptyB.transcript.contains("_caron_precmd")
        }, "Expected array PROMPT_COMMAND, DEBUG trap chaining, and $? preservation: \(ptyB.transcript)")
        #expect(!ptyB.transcript.contains(":DBG=0:"), "Original DEBUG trap must continue firing: \(ptyB.transcript)")
    }

    // MARK: - 6. Bash DSR Typeahead Protection PTY Test

    @Test("Bash DSR protects immediate post-prompt typeahead and emits zero ^[[n;nR garbage")
    func bashDSRTypeaheadSafetyPTYTest() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.bash5Path) else { return }
        let cliPath = try builtCaronCLIPath()
        let bundledBash = try #require(ShellIntegrationManager.bundledBashInitURL())
        let workDir = try makeTempDir("caron-bash-dsr")
        defer { try? FileManager.default.removeItem(at: workDir) }

        let rcFile = workDir.appendingPathComponent("bashrc")
        try "PS1='BDSR> '\nsource \"\(bundledBash.path)\"\n".write(to: rcFile, atomically: true, encoding: .utf8)

        let dsrSock = makeTempSocketPath()
        let dsrDaemon = MockCaronDaemon(socketPath: dsrSock)
        try dsrDaemon.start()
        defer { dsrDaemon.stop() }

        let pty = try PTYSession(
            executable: Self.bash5Path,
            arguments: ["--rcfile", rcFile.path, "-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": dsrSock,
                "CARON_CLI": cliPath,
                "CARON_FORCE_DSR": "1",
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { pty.closeSession() }
        pty.simulatedDSRReply = "\u{1B}[9;14R"

        #expect(pty.waitUntil { pty.transcript.contains("BDSR> ") })
        // Type immediately after prompt without pausing! Using `""` ensures
        // `"TYPEAHEAD_BASH_OK"` only matches executed output (not echoed keystrokes).
        pty.sendKeys("echo TYPEAHEAD_\"\"BASH_OK\r")
        #expect(pty.waitUntil { pty.transcript.contains("TYPEAHEAD_BASH_OK") },
                "Bash DSR lost typeahead: \(pty.transcript)")
        #expect(!pty.transcript.contains(";14R"), "DSR garbage leaked into Bash output: \(pty.transcript)")
        // Idle typing receives DSR coordinates cleanly with zero garbage.
        pty.sendKeys("git ")
        #expect(pty.waitUntil {
            dsrDaemon.lock.lock(); defer { dsrDaemon.lock.unlock() }
            return dsrDaemon.lastCursorRow == 9 && dsrDaemon.lastCursorCol != nil
        }, "Expected Bash DSR to report cursorRow=9 on idle experimental terminal")
        #expect(!pty.transcript.contains(";14R"))
    }

    // MARK: - 7. Fish 4.9 Real PTY Tests + Fish 3.6 Compatibility Validation

    @Test("Interactive Fish 4.x PTY: Tab, ↑/↓, Enter with/without highlight, fast Esc, auto-reload, DSR typeahead")
    func interactiveFishRealPTYTest() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.fishPath) else {
            Issue.record("Homebrew fish not installed at \(Self.fishPath)")
            return
        }
        let cliPath = try builtCaronCLIPath()
        let bundledFish = try #require(ShellIntegrationManager.bundledFishInitURL())
        let workDir = try makeTempDir("caron-fish-p3")
        defer { try? FileManager.default.removeItem(at: workDir) }

        let subAlpha = workDir.appendingPathComponent("sub_alpha", isDirectory: true)
        try FileManager.default.createDirectory(at: subAlpha, withIntermediateDirectories: true)

        let mutableInit = workDir.appendingPathComponent("init.fish")
        try FileManager.default.copyItem(at: bundledFish, to: mutableInit)

        let sockPath = makeTempSocketPath()
        let daemon = MockCaronDaemon(socketPath: sockPath)
        try daemon.start()
        defer { daemon.stop() }

        let fishConfDir = workDir.appendingPathComponent(".config/fish", isDirectory: true)
        try FileManager.default.createDirectory(at: fishConfDir, withIntermediateDirectories: true)
        let configFish = """
        set -g fish_greeting ""
        set -g fish_escape_delay_ms 42
        function fish_prompt; printf 'FREADY> '; end
        function _my_fish_tab; commandline -i 'FISH_TAB_OK'; end
        bind tab _my_fish_tab
        source "\(mutableInit.path)"
        """
        try configFish.write(to: fishConfDir.appendingPathComponent("config.fish"), atomically: true, encoding: .utf8)

        let pty = try PTYSession(
            executable: Self.fishPath,
            arguments: ["-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": sockPath,
                "CARON_CLI": cliPath,
                "TERM_PROGRAM": "Apple_Terminal",
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "XDG_CONFIG_HOME": workDir.appendingPathComponent(".config").path,
                "XDG_DATA_HOME": workDir.appendingPathComponent(".local/share").path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { pty.closeSession() }

        #expect(pty.waitUntil(timeoutSec: 4.0) { pty.transcript.contains("FREADY> ") },
                "Fish never printed prompt: \(pty.transcript)")

        // 1. Tab completion (`git st` + Tab -> `git status `)
        pty.sendKeys("git st")
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.lastBuffer == "git st" && daemon.isMenuOpen
        })
        pty.sendKeys("\t")
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.receivedActions.contains(.acceptTab)
        })
        pty.pump(timeoutMs: 120)
        #expect(pty.transcript.contains("status"), "Expected Tab to complete `git status` in Fish: \(pty.transcript)")

        // 2. ↑ / ↓ navigation + fast Esc (fish_escape_delay_ms = 10 at prompt)
        pty.sendKeys("\u{15}") // Ctrl-U clear
        pty.pump(timeoutMs: 80)
        pty.sendKeys("git ")
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.lastBuffer == "git " && daemon.isMenuOpen
        }, "Unexpected Fish buffer after Ctrl-U + `git `: '\(daemon.lastBuffer)' open=\(daemon.isMenuOpen)")
        pty.sendKeys("\u{1B}[B") // Down arrow
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.receivedActions.contains(.down) && daemon.selectedIndex == 0
        })
        pty.sendKeys("\u{1B}[A") // Up arrow
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.receivedActions.contains(.up)
        })

        let escStart = CFAbsoluteTimeGetCurrent()
        pty.sendKeys("\u{1B}") // Lone Esc
        #expect(pty.waitUntil(timeoutSec: 0.4) {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.receivedActions.contains(.dismiss)
        })
        let escElapsedMs = (CFAbsoluteTimeGetCurrent() - escStart) * 1000.0
        #expect(escElapsedMs < 250.0, "Expected fast Esc in Fish, got \(escElapsedMs)ms")

        // 3. Enter WITHOUT highlight runs as typed (`echo AS_TYPED_FISH`)
        pty.sendKeys("\u{15}echo AS_TYPED_FISH\r")
        #expect(pty.waitUntil { pty.transcript.contains("AS_TYPED_FISH") })

        // 4. Enter WITH pre-selection (`cd sub` + Enter -> enters sub_alpha AND restores fish_escape_delay_ms=42!)
        pty.sendKeys("cd sub")
        #expect(pty.waitUntil {
            daemon.lock.lock(); defer { daemon.lock.unlock() }
            return daemon.lastBuffer == "cd sub" && daemon.selectedIndex == 0
        })
        pty.sendKeys("\r")
        pty.pump(timeoutMs: 150)

        pty.sendKeys("echo FISH_PWD:$PWD:ESC:$fish_escape_delay_ms\r")
        #expect(pty.waitUntil {
            pty.transcript.contains("/sub_alpha:ESC:42")
        }, "Expected cd sub + Enter to enter sub_alpha and restore fish_escape_delay_ms=42; transcript:\n\(pty.transcript)")

        // 5. Empty-buffer Up arrow MUST NOT call Caron `up`
        daemon.lock.lock()
        let upBefore = daemon.receivedActions.filter { $0 == .up }.count
        daemon.lock.unlock()
        pty.sendKeys("\u{1B}[A")
        pty.pump(timeoutMs: 120)
        daemon.lock.lock()
        let upAfter = daemon.receivedActions.filter { $0 == .up }.count
        daemon.lock.unlock()
        #expect(upAfter == upBefore, "Empty-buffer Up arrow must not call Caron in Fish")
        pty.sendKeys("\u{15}")
        pty.pump(timeoutMs: 60)

        // 6. Auto-reload preserves user's custom Tab binding!
        let futureDate = Date().addingTimeInterval(20)
        try FileManager.default.setAttributes([.modificationDate: futureDate], ofItemAtPath: mutableInit.path)
        pty.sendKeys("\r")
        pty.pump(timeoutMs: 150)
        pty.sendKeys("\t")
        #expect(pty.waitUntil { pty.transcript.contains("FISH_TAB_OK") },
                "User custom Tab binding lost after Fish auto-reload: \(pty.transcript)")

        // Terminal.app: Caron must NOT run `caron dsr` (Fish itself probes terminal natively,
        // so verify Caron never attached DSR cursorRow/cursorCol coordinates).
        #expect(daemon.lastCursorRow == nil && daemon.lastCursorCol == nil)
    }

    @Test("Fish offline (app closed), DSR typeahead safety, and Fish 3.6 bind syntax branch validation")
    func fishOfflineDSRAndV3BranchTest() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.fishPath) else { return }
        let cliPath = try builtCaronCLIPath()
        let bundledFish = try #require(ShellIntegrationManager.bundledFishInitURL())
        let workDir = try makeTempDir("caron-fish-v3")
        defer { try? FileManager.default.removeItem(at: workDir) }

        // A. Validate Fish 3.6 syntax branch & bind parser deterministically (`CARON_FORCE_FISH_V3=1`)
        let v3Check = Process()
        v3Check.executableURL = URL(fileURLWithPath: Self.fishPath)
        v3Check.arguments = [
            "--no-config", "-c",
            """
            source "\(bundledFish.path)"
            printf 'V4=%s\\n' "$_caron_fish_v4"
            printf 'TAB=%s\\n' (string join ' ' (_caron_bind_key_args tab))
            printf 'ENTER=%s\\n' (string join ' ' (_caron_bind_key_args enter))
            printf 'ESC=%s\\n' (string join ' ' (_caron_bind_key_args escape))
            printf 'UP=%s\\n' (string join ' ' (_caron_bind_key_args up))
            printf 'DOWN=%s\\n' (string join ' ' (_caron_bind_key_args down))
            printf 'DEL=%s\\n' (string join ' ' (_caron_bind_key_args delete))
            printf 'PARSE_V3_UP=%s\\n' (_caron_parse_bind_action "bind -k up my_v3_up")
            printf 'PARSE_V3_TAB=%s\\n' (_caron_parse_bind_action "bind \\\\t 'my_v3_tab --flag'")
            printf 'PARSE_V4_TAB=%s\\n' (_caron_parse_bind_action "bind --preset tab complete")
            """,
        ]
        v3Check.environment = [
            "CARON_FORCE_LOAD": "1",
            "CARON_FORCE_FISH_V3": "1",
            "CARON_CLI": cliPath,
            "HOME": workDir.path,
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
        ]
        let outPipe = Pipe()
        v3Check.standardOutput = outPipe
        v3Check.standardError = FileHandle.nullDevice
        try v3Check.run()
        v3Check.waitUntilExit()

        let v3Out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(v3Check.terminationStatus == 0)
        #expect(v3Out.contains("V4=0"))
        #expect(v3Out.contains("TAB=\\t"))
        #expect(v3Out.contains("ENTER=\\r"))
        #expect(v3Out.contains("ESC=\\e"))
        #expect(v3Out.contains("UP=-k up"))
        #expect(v3Out.contains("DOWN=-k down"))
        #expect(v3Out.contains("DEL=-k dc"))
        #expect(v3Out.contains("PARSE_V3_UP=my_v3_up"))
        #expect(v3Out.contains("PARSE_V3_TAB='my_v3_tab --flag'"))
        #expect(v3Out.contains("PARSE_V4_TAB=complete"))

        // B. Offline Fish PTY (app closed) -> zero lag, zero errors
        let fishConfDir = workDir.appendingPathComponent(".config/fish", isDirectory: true)
        try FileManager.default.createDirectory(at: fishConfDir, withIntermediateDirectories: true)
        let configFish = """
        set -g fish_greeting ""
        function fish_prompt; printf 'FDSR> '; end
        source "\(bundledFish.path)"
        """
        try configFish.write(to: fishConfDir.appendingPathComponent("config.fish"), atomically: true, encoding: .utf8)

        let ptyOff = try PTYSession(
            executable: Self.fishPath,
            arguments: ["-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": "/tmp/caron-offline-\(UUID().uuidString).sock",
                "CARON_CLI": cliPath,
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "XDG_CONFIG_HOME": workDir.appendingPathComponent(".config").path,
                "XDG_DATA_HOME": workDir.appendingPathComponent(".local/share").path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { ptyOff.closeSession() }
        #expect(ptyOff.waitUntil(timeoutSec: 4.0) { ptyOff.transcript.contains("FDSR> ") })
        ptyOff.sendKeys("echo OFFLINE_FISH_OK\r")
        #expect(ptyOff.waitUntil { ptyOff.transcript.contains("OFFLINE_FISH_OK") })

        // C. Live Fish DSR typeahead safety + coordinate reporting
        let dsrSock = makeTempSocketPath()
        let dsrDaemon = MockCaronDaemon(socketPath: dsrSock)
        try dsrDaemon.start()
        defer { dsrDaemon.stop() }

        let pty = try PTYSession(
            executable: Self.fishPath,
            arguments: ["-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": dsrSock,
                "CARON_CLI": cliPath,
                "CARON_FORCE_DSR": "1",
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "XDG_CONFIG_HOME": workDir.appendingPathComponent(".config").path,
                "XDG_DATA_HOME": workDir.appendingPathComponent(".local/share").path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { pty.closeSession() }
        pty.simulatedDSRReply = "\u{1B}[7;11R"

        #expect(pty.waitUntil(timeoutSec: 4.0) { pty.transcript.contains("FDSR> ") })
        pty.sendKeys("echo TYPEAHEAD_\"\"FISH_OK\r")
        #expect(pty.waitUntil { pty.transcript.contains("TYPEAHEAD_FISH_OK") },
                "Fish DSR lost typeahead: \(pty.transcript)")
        #expect(!pty.transcript.contains(";11R"), "DSR garbage leaked into Fish output: \(pty.transcript)")
        // Wait for next prompt to settle, then verify idle typing receives DSR coordinates cleanly.
        #expect(pty.waitUntil { pty.transcript.components(separatedBy: "FDSR> ").count >= 3 })
        pty.sendKeys("git ")
        #expect(pty.waitUntil {
            dsrDaemon.lock.lock(); defer { dsrDaemon.lock.unlock() }
            return dsrDaemon.lastCursorRow == 7 && dsrDaemon.lastCursorCol != nil
        }, "Expected Fish DSR to report cursorRow=7 on idle experimental terminal; got row=\(String(describing: dsrDaemon.lastCursorRow))")
        #expect(!pty.transcript.contains(";11R"))
    }

    // MARK: - 7. Phase 4: Bash Respects User's ~/.inputrc `enable-bracketed-paste off`

    @Test("Bash 5 respects explicit `set enable-bracketed-paste off` in ~/.inputrc and keeps default `on` otherwise")
    func bash5RespectsInputrcBracketedPasteTest() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.bash5Path) else {
            Issue.record("Homebrew bash 5 not installed at \(Self.bash5Path)")
            return
        }
        let cliPath = try builtCaronCLIPath()
        let bundledBash = try #require(ShellIntegrationManager.bundledBashInitURL())
        let workDir = try makeTempDir("caron-bash-bp")
        defer { try? FileManager.default.removeItem(at: workDir) }

        let rcFile = workDir.appendingPathComponent("bashrc")
        try "PS1='BBP> '\nsource \"\(bundledBash.path)\"\n".write(to: rcFile, atomically: true, encoding: .utf8)

        // Scenario A: User explicitly disables bracketed paste in ~/.inputrc -> must remain `off`
        let inputrcOff = workDir.appendingPathComponent(".inputrc")
        try "# user preference\nset enable-bracketed-paste off\n".write(to: inputrcOff, atomically: true, encoding: .utf8)

        let ptyOff = try PTYSession(
            executable: Self.bash5Path,
            arguments: ["--rcfile", rcFile.path, "-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": "/tmp/caron-absent-\(UUID().uuidString).sock",
                "CARON_CLI": cliPath,
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "INPUTRC": inputrcOff.path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { ptyOff.closeSession() }
        #expect(ptyOff.waitUntil { ptyOff.transcript.contains("BBP> ") })
        ptyOff.sendKeys("echo BP_STATE:$(bind -V | grep enable-bracketed-paste)\r")
        #expect(ptyOff.waitUntil {
            ptyOff.transcript.contains("BP_STATE:enable-bracketed-paste is set to `off'")
        }, "init.bash overrode explicit `set enable-bracketed-paste off` in ~/.inputrc:\n\(ptyOff.transcript)")

        // Scenario B: Commented-out directive (not disabled) -> remains `on`
        let inputrcCommented = workDir.appendingPathComponent("inputrc_commented")
        try "# set enable-bracketed-paste off\n".write(to: inputrcCommented, atomically: true, encoding: .utf8)

        let ptyOn = try PTYSession(
            executable: Self.bash5Path,
            arguments: ["--rcfile", rcFile.path, "-i"],
            cwd: workDir,
            environment: [
                "CARON_SOCKET": "/tmp/caron-absent-\(UUID().uuidString).sock",
                "CARON_CLI": cliPath,
                "TERM": "xterm-256color",
                "HOME": workDir.path,
                "INPUTRC": inputrcCommented.path,
                "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            ]
        )
        defer { ptyOn.closeSession() }
        #expect(ptyOn.waitUntil { ptyOn.transcript.contains("BBP> ") })
        ptyOn.sendKeys("echo BP_STATE:$(bind -V | grep enable-bracketed-paste)\r")
        #expect(ptyOn.waitUntil {
            ptyOn.transcript.contains("BP_STATE:enable-bracketed-paste is set to `on'")
        }, "Expected commented inputrc to keep enable-bracketed-paste on:\n\(ptyOn.transcript)")

        // Scenario C: Unit-verify `_caron_inputrc_disables_bracketed_paste` parser edge cases
        let inputrcCase = workDir.appendingPathComponent("inputrc_case")
        try "  SET\tEnable-Bracketed-Paste  Off  # keep off\n".write(to: inputrcCase, atomically: true, encoding: .utf8)
        let inputrcOverrideOn = workDir.appendingPathComponent("inputrc_override_on")
        try "set enable-bracketed-paste off\nset enable-bracketed-paste on\n".write(to: inputrcOverrideOn, atomically: true, encoding: .utf8)

        let parserCheck = Process()
        parserCheck.executableURL = URL(fileURLWithPath: Self.bash5Path)
        parserCheck.arguments = [
            "-c",
            """
            source "\(bundledBash.path)"
            INPUTRC="\(inputrcCase.path)" _caron_inputrc_disables_bracketed_paste && echo CASE_OFF=YES || echo CASE_OFF=NO
            INPUTRC="\(inputrcCommented.path)" _caron_inputrc_disables_bracketed_paste && echo COMMENT_OFF=YES || echo COMMENT_OFF=NO
            INPUTRC="\(inputrcOverrideOn.path)" _caron_inputrc_disables_bracketed_paste && echo OVERRIDE_ON_OFF=YES || echo OVERRIDE_ON_OFF=NO
            """,
        ]
        parserCheck.environment = [
            "CARON_FORCE_LOAD": "1",
            "CARON_CLI": cliPath,
            "HOME": workDir.path,
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
        ]
        let outPipe = Pipe()
        parserCheck.standardOutput = outPipe
        parserCheck.standardError = FileHandle.nullDevice
        try parserCheck.run()
        parserCheck.waitUntilExit()
        let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(parserCheck.terminationStatus == 0)
        #expect(out.contains("CASE_OFF=YES"), "Case-insensitive off not detected: \(out)")
        #expect(out.contains("COMMENT_OFF=NO"), "Commented off was misdetected: \(out)")
        #expect(out.contains("OVERRIDE_ON_OFF=NO"), "Last-directive-wins failed: \(out)")
    }

    // MARK: - 8. Phase 5: Real `install.sh` Fake-Home Isolation & Full Uninstall

    @Test("Real install.sh with real compiled caron CLI respects $HOME/CARON_HOME and never touches real home")
    func installScriptFakeHomeIsolationTest() throws {
        let fm = FileManager.default
        let cliPath = try builtCaronCLIPath()
        let cliBinDir = URL(fileURLWithPath: cliPath).deletingLastPathComponent()
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let installScript = repoRoot.appendingPathComponent("install.sh")
        #expect(fm.isExecutableFile(atPath: installScript.path))

        // Snapshot real home files so we prove NOTHING outside fakeHome changes.
        let realHome = fm.homeDirectoryForCurrentUser
        let realZshrc = realHome.appendingPathComponent(".zshrc")
        let realInitZsh = realHome.appendingPathComponent(".config/caron/init.zsh")
        let realZshrcMtimeBefore = (try? fm.attributesOfItem(atPath: realZshrc.path)[.modificationDate] as? Date)
        let realInitMtimeBefore = (try? fm.attributesOfItem(atPath: realInitZsh.path)[.modificationDate] as? Date)

        let workDir = try makeTempDir("caron-inst-iso")
        defer { try? fm.removeItem(at: workDir) }

        let fakeHome = workDir.appendingPathComponent("fake-home", isDirectory: true)
        let fakeApps = workDir.appendingPathComponent("fake-apps", isDirectory: true)
        let stageApp = workDir.appendingPathComponent("stage/Caron.app", isDirectory: true)
        let stageMacOS = stageApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let stageRes = stageApp.appendingPathComponent("Contents/Resources", isDirectory: true)
        for dir in [fakeHome, fakeApps, stageMacOS, stageRes] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // Package the REAL compiled `caron` CLI + SwiftPM resource bundles into a local zip
        try fm.copyItem(atPath: cliPath, toPath: stageMacOS.appendingPathComponent("caron").path)
        for item in try fm.contentsOfDirectory(atPath: cliBinDir.path) where item.hasPrefix("Caron_") && item.hasSuffix(".bundle") {
            try fm.copyItem(
                at: cliBinDir.appendingPathComponent(item),
                to: stageRes.appendingPathComponent(item)
            )
        }

        let zipURL = workDir.appendingPathComponent("Caron-0.5.0.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--keepParent", stageApp.path, zipURL.path]
        try ditto.run()
        ditto.waitUntilExit()
        #expect(ditto.terminationStatus == 0)

        let zipData = try Data(contentsOf: zipURL)
        let shaHex = ShellIntegrationManager.sha256Hex(of: zipData)
        let shaURL = workDir.appendingPathComponent("Caron-0.5.0.zip.sha256")
        try "\(shaHex)  Caron-0.5.0.zip\n".write(to: shaURL, atomically: true, encoding: .utf8)

        let fakeZshrc = fakeHome.appendingPathComponent(".zshrc")
        try "# existing user line\nexport FAKE_HOME_USER=1\n".write(to: fakeZshrc, atomically: true, encoding: .utf8)

        let env: [String: String] = [
            "HOME": fakeHome.path,
            "CARON_HOME": fakeHome.path,
            "CARON_INSTALL_DIR": fakeApps.path,
            "CARON_ARCHIVE_PATH": zipURL.path,
            "CARON_SHA256_PATH": shaURL.path,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]

        // 1. Run real install.sh
        let installProc = Process()
        installProc.executableURL = installScript
        installProc.arguments = ["--shell", "zsh", "--yes"]
        installProc.environment = env
        let outPipe = Pipe()
        installProc.standardOutput = outPipe
        installProc.standardError = outPipe
        try installProc.run()
        installProc.waitUntilExit()
        let installOut = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(installProc.terminationStatus == 0, "install.sh failed:\n\(installOut)")

        // Verify installed strictly inside fakeApps & fakeHome
        #expect(fm.fileExists(atPath: fakeApps.appendingPathComponent("Caron.app/Contents/MacOS/caron").path))
        #expect(fm.fileExists(atPath: fakeHome.appendingPathComponent(".config/caron/init.zsh").path))
        let fakeZshrcAfter = try String(contentsOf: fakeZshrc, encoding: .utf8)
        #expect(fakeZshrcAfter.contains("export FAKE_HOME_USER=1"))
        #expect(fakeZshrcAfter.contains(ShellIntegrationManager.beginMarker))
        #expect(fakeZshrcAfter.contains(fakeHome.path))
        #expect(!fakeZshrcAfter.contains(realHome.path), "install.sh leaked real home path into fake .zshrc!")

        // Real home must be 100% untouched
        let realZshrcMtimeMid = (try? fm.attributesOfItem(atPath: realZshrc.path)[.modificationDate] as? Date)
        let realInitMtimeMid = (try? fm.attributesOfItem(atPath: realInitZsh.path)[.modificationDate] as? Date)
        #expect(realZshrcMtimeMid == realZshrcMtimeBefore, "Real ~/.zshrc was modified during isolated install.sh test!")
        #expect(realInitMtimeMid == realInitMtimeBefore, "Real ~/.config/caron/init.zsh was modified during isolated install.sh test!")

        // 2. Run real install.sh --uninstall --yes
        let fakePrefsDir = fakeHome.appendingPathComponent("Library/Application Support/Caron", isDirectory: true)
        try fm.createDirectory(at: fakePrefsDir, withIntermediateDirectories: true)
        try "{}".write(to: fakePrefsDir.appendingPathComponent("preferences.json"), atomically: true, encoding: .utf8)

        let uninstallProc = Process()
        uninstallProc.executableURL = installScript
        uninstallProc.arguments = ["--uninstall", "--yes"]
        uninstallProc.environment = env
        let unPipe = Pipe()
        uninstallProc.standardOutput = unPipe
        uninstallProc.standardError = unPipe
        try uninstallProc.run()
        uninstallProc.waitUntilExit()
        let unOut = String(data: unPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(uninstallProc.terminationStatus == 0, "install.sh --uninstall failed:\n\(unOut)")

        #expect(!fm.fileExists(atPath: fakeApps.appendingPathComponent("Caron.app").path))
        #expect(!fm.fileExists(atPath: fakeHome.appendingPathComponent(".config/caron").path))
        #expect(!fm.fileExists(atPath: fakePrefsDir.path))
        let fakeZshrcFinal = try String(contentsOf: fakeZshrc, encoding: .utf8)
        #expect(fakeZshrcFinal.contains("export FAKE_HOME_USER=1"))
        #expect(!fakeZshrcFinal.contains(ShellIntegrationManager.beginMarker))

        // Real home still 100% untouched after uninstall
        let realZshrcMtimeAfter = (try? fm.attributesOfItem(atPath: realZshrc.path)[.modificationDate] as? Date)
        let realInitMtimeAfter = (try? fm.attributesOfItem(atPath: realInitZsh.path)[.modificationDate] as? Date)
        #expect(realZshrcMtimeAfter == realZshrcMtimeBefore)
        #expect(realInitMtimeAfter == realInitMtimeBefore)
    }

    // MARK: - 9. Phase 5: Shell Resilience When App Stops/Freezes & Auto-Reconnect When App Returns

    @Test("Zsh, Bash 5, and Fish 4.x stay responsive when Caron stops or freezes and auto-reconnect when Caron returns")
    func shellsSurviveAppStopFreezeAndReconnectPTYTest() throws {
        let cliPath = try builtCaronCLIPath()
        let workDir = try makeTempDir("caron-reconn")
        defer { try? FileManager.default.removeItem(at: workDir) }

        // --- A. Zsh stop -> offline -> restart -> auto-reconnect ---
        do {
            let bundledZsh = try #require(ShellIntegrationManager.bundledZshInitURL())
            let zdot = workDir.appendingPathComponent("zdot", isDirectory: true)
            try FileManager.default.createDirectory(at: zdot, withIntermediateDirectories: true)
            try "PROMPT='ZR> '\nsource \"\(bundledZsh.path)\"\n".write(
                to: zdot.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8
            )

            let sock = makeTempSocketPath()
            let d1 = MockCaronDaemon(socketPath: sock)
            try d1.start()

            let pty = try PTYSession(
                executable: "/bin/zsh",
                arguments: ["-i"],
                cwd: workDir,
                environment: [
                    "ZDOTDIR": zdot.path,
                    "CARON_SOCKET": sock,
                    "CARON_CLI": cliPath,
                    "TERM_PROGRAM": "Apple_Terminal",
                    "TERM": "xterm-256color",
                    "HOME": workDir.path,
                    "PATH": "/usr/bin:/bin",
                ]
            )
            defer { pty.closeSession(); d1.stop() }
            #expect(pty.waitUntil { pty.transcript.contains("ZR> ") })

            // Connected: Tab completes `git status`
            pty.sendKeys("git st")
            #expect(pty.waitUntil { d1.lock.lock(); defer { d1.lock.unlock() }; return d1.lastBuffer == "git st" && d1.isMenuOpen })
            pty.sendKeys("\t")
            #expect(pty.waitUntil { pty.transcript.contains("git status") })
            pty.sendKeys("\u{15}")
            pty.pump(timeoutMs: 80)

            // Stop daemon -> Zsh must remain completely usable
            d1.stop()
            pty.sendKeys("echo ZSH_OFFLINE_OK\r")
            #expect(pty.waitUntil { pty.transcript.contains("ZSH_OFFLINE_OK") })

            // Restart new daemon on same socket -> next prompt auto-reconnects!
            let d2 = MockCaronDaemon(socketPath: sock)
            try d2.start()
            defer { d2.stop() }
            pty.sendKeys("\r")
            pty.pump(timeoutMs: 120)
            pty.sendKeys("git ch")
            #expect(pty.waitUntil(timeoutSec: 3.0) {
                d2.lock.lock(); defer { d2.lock.unlock() }
                return d2.lastBuffer == "git ch" && d2.isMenuOpen
            }, "Zsh failed to auto-reconnect after Caron restarted:\n\(pty.transcript)")
            pty.sendKeys("\t")
            #expect(pty.waitUntil { pty.transcript.contains("git checkout") })
        }

        // --- B. Bash 5 stop -> offline -> restart -> auto-reconnect ---
        if FileManager.default.isExecutableFile(atPath: Self.bash5Path) {
            let bundledBash = try #require(ShellIntegrationManager.bundledBashInitURL())
            let rcFile = workDir.appendingPathComponent("bashrc_reconn")
            try "PS1='BR> '\nsource \"\(bundledBash.path)\"\n".write(to: rcFile, atomically: true, encoding: .utf8)

            let sock = makeTempSocketPath()
            let d1 = MockCaronDaemon(socketPath: sock)
            try d1.start()

            let pty = try PTYSession(
                executable: Self.bash5Path,
                arguments: ["--rcfile", rcFile.path, "-i"],
                cwd: workDir,
                environment: [
                    "CARON_SOCKET": sock,
                    "CARON_CLI": cliPath,
                    "TERM_PROGRAM": "Apple_Terminal",
                    "TERM": "xterm-256color",
                    "HOME": workDir.path,
                    "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
                ]
            )
            defer { pty.closeSession(); d1.stop() }
            #expect(pty.waitUntil { pty.transcript.contains("BR> ") })

            pty.sendKeys("git st")
            #expect(pty.waitUntil { d1.lock.lock(); defer { d1.lock.unlock() }; return d1.lastBuffer == "git st" && d1.isMenuOpen })
            pty.sendKeys("\t")
            #expect(pty.waitUntil { pty.transcript.contains("git status") })
            pty.sendKeys("\u{15}")
            pty.pump(timeoutMs: 80)

            d1.stop()
            pty.sendKeys("echo BASH_OFFLINE_OK\r")
            #expect(pty.waitUntil { pty.transcript.contains("BASH_OFFLINE_OK") })

            let d2 = MockCaronDaemon(socketPath: sock)
            try d2.start()
            defer { d2.stop() }
            pty.sendKeys("\r")
            pty.pump(timeoutMs: 150)
            pty.sendKeys("git ch")
            #expect(pty.waitUntil(timeoutSec: 3.0) {
                d2.lock.lock(); defer { d2.lock.unlock() }
                return d2.lastBuffer == "git ch" && d2.isMenuOpen
            }, "Bash 5 failed to auto-reconnect after Caron restarted:\n\(pty.transcript)")
            pty.sendKeys("\t")
            #expect(pty.waitUntil { pty.transcript.contains("git checkout") })
        }

        // --- C. Fish 4.x stop -> offline -> restart -> auto-reconnect ---
        if FileManager.default.isExecutableFile(atPath: Self.fishPath) {
            let bundledFish = try #require(ShellIntegrationManager.bundledFishInitURL())
            let fishConf = workDir.appendingPathComponent("fish-reconn/.config/fish", isDirectory: true)
            try FileManager.default.createDirectory(at: fishConf, withIntermediateDirectories: true)
            try """
            set -g fish_greeting ""
            function fish_prompt; printf 'FR> '; end
            source "\(bundledFish.path)"
            """.write(to: fishConf.appendingPathComponent("config.fish"), atomically: true, encoding: .utf8)

            let sock = makeTempSocketPath()
            let d1 = MockCaronDaemon(socketPath: sock)
            try d1.start()

            let pty = try PTYSession(
                executable: Self.fishPath,
                arguments: ["-i"],
                cwd: workDir,
                environment: [
                    "CARON_SOCKET": sock,
                    "CARON_CLI": cliPath,
                    "TERM_PROGRAM": "Apple_Terminal",
                    "TERM": "xterm-256color",
                    "HOME": workDir.appendingPathComponent("fish-reconn").path,
                    "XDG_CONFIG_HOME": workDir.appendingPathComponent("fish-reconn/.config").path,
                    "XDG_DATA_HOME": workDir.appendingPathComponent("fish-reconn/.local/share").path,
                    "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
                ]
            )
            defer { pty.closeSession(); d1.stop() }
            #expect(pty.waitUntil(timeoutSec: 4.0) { pty.transcript.contains("FR> ") })

            pty.sendKeys("git st")
            #expect(pty.waitUntil { d1.lock.lock(); defer { d1.lock.unlock() }; return d1.lastBuffer == "git st" && d1.isMenuOpen })
            pty.sendKeys("\t")
            #expect(pty.waitUntil { pty.transcript.contains("git status") })
            pty.sendKeys("\u{15}")
            pty.pump(timeoutMs: 80)

            d1.stop()
            pty.sendKeys("echo FISH_OFFLINE_OK\r")
            #expect(pty.waitUntil { pty.transcript.contains("FISH_OFFLINE_OK") })

            let d2 = MockCaronDaemon(socketPath: sock)
            try d2.start()
            defer { d2.stop() }
            pty.sendKeys("\r")
            pty.pump(timeoutMs: 120)
            pty.sendKeys("git ch")
            #expect(pty.waitUntil(timeoutSec: 3.0) {
                d2.lock.lock(); defer { d2.lock.unlock() }
                return d2.lastBuffer == "git ch" && d2.isMenuOpen
            }, "Fish failed to auto-reconnect after Caron restarted:\n\(pty.transcript)")
            pty.sendKeys("\t")
            #expect(pty.waitUntil { pty.transcript.contains("git checkout") })
        }

        // --- D. Frozen daemon (accepts connection, never replies) must NEVER hang Zsh PTY ---
        do {
            let freezeSock = makeTempSocketPath()
            let srvFD = socket(AF_UNIX, SOCK_STREAM, 0)
            #expect(srvFD >= 0)
            defer {
                Darwin.close(srvFD)
                unlink(freezeSock)
            }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(freezeSock.utf8CString)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                for i in 0..<min(bytes.count, raw.count - 1) {
                    raw[i] = UInt8(bitPattern: bytes[i])
                }
            }
            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(srvFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            #expect(bindRes == 0)
            #expect(listen(srvFD, 4) == 0)
            _ = fcntl(srvFD, F_SETFL, fcntl(srvFD, F_GETFL, 0) | O_NONBLOCK)

            // Accept incoming connections and intentionally hold them open without replying.
            // The loop polls a stop flag and must finish BEFORE srvFD is closed: a thread still blocked
            // in accept() on a closed number would grab connections from other tests that reuse it.
            let stopAccepting = ManagedAtomicFlag()
            let acceptDone = DispatchSemaphore(value: 0)
            DispatchQueue(label: "test.frozen.daemon").async {
                var held: [Int32] = []
                while !stopAccepting.isSet {
                    var pfd = pollfd(fd: srvFD, events: Int16(POLLIN), revents: 0)
                    guard poll(&pfd, 1, 20) > 0 else { continue }
                    let cfd = accept(srvFD, nil, nil)
                    if cfd >= 0 { held.append(cfd) }
                }
                for fd in held { Darwin.close(fd) }
                acceptDone.signal()
            }
            defer {
                stopAccepting.set()
                acceptDone.wait()
            }

            let bundledZsh = try #require(ShellIntegrationManager.bundledZshInitURL())
            let zdot = workDir.appendingPathComponent("zdot-freeze", isDirectory: true)
            try FileManager.default.createDirectory(at: zdot, withIntermediateDirectories: true)
            try "PROMPT='ZF> '\nsource \"\(bundledZsh.path)\"\n".write(
                to: zdot.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8
            )

            let t0 = CFAbsoluteTimeGetCurrent()
            let pty = try PTYSession(
                executable: "/bin/zsh",
                arguments: ["-i"],
                cwd: workDir,
                environment: [
                    "ZDOTDIR": zdot.path,
                    "CARON_SOCKET": freezeSock,
                    "CARON_CLI": cliPath,
                    "TERM_PROGRAM": "Apple_Terminal",
                    "TERM": "xterm-256color",
                    "HOME": workDir.path,
                    "PATH": "/usr/bin:/bin",
                ]
            )
            defer { pty.closeSession() }
            #expect(pty.waitUntil { pty.transcript.contains("ZF> ") })
            pty.sendKeys("git st\t\u{15}echo FROZEN_DAEMON_SURVIVED\r")
            #expect(pty.waitUntil(timeoutSec: 2.0) { pty.transcript.contains("FROZEN_DAEMON_SURVIVED") },
                    "Zsh hung against a frozen daemon:\n\(pty.transcript)")
            #expect((CFAbsoluteTimeGetCurrent() - t0) < 2.5)
        }
    }
}

/// Minimal thread-safe flag for test helper threads.
final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
