import Darwin
import Foundation
import IPC

/// Fast, non-GUI CLI helpers for Bash (`caron bridge`), Fish (`caron ipc`), and
/// typeahead-safe ANSI DSR queries on experimental terminals (`caron dsr`).
///
/// Design invariants:
/// - Zero AppKit / Accessibility initialization on hot paths.
/// - Hard absolute deadlines on every socket/TTY operation so a frozen daemon can never hang a shell.
/// - Privacy: never logs command buffers or keystroke contents.
enum CLIIPCHelpers {

    // MARK: - 1. `caron ipc` (Fish one-shot helper & Bash fallback)

    /// Usage: `caron ipc [--socket PATH] [--send-only | --wait] [--timeout-ms N] [--seq N] [--payload JSON]`
    static func runOneShotIPC(args: [String]) -> Int32 {
        var socketPath = SocketPath.resolve()
        var waitForReply = false
        var timeoutMs: Int32 = 35
        var targetSeq: Int? = nil
        var payloadArg: String? = nil

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--socket":
                if i + 1 < args.count { socketPath = args[i + 1]; i += 1 }
            case "--send-only":
                waitForReply = false
            case "--wait":
                waitForReply = true
                if timeoutMs == 35 { timeoutMs = 50 }
            case "--timeout-ms":
                if i + 1 < args.count, let ms = Int32(args[i + 1]), ms > 0 {
                    timeoutMs = min(ms, 500)
                    i += 1
                }
            case "--seq":
                if i + 1 < args.count, let s = Int(args[i + 1]) {
                    targetSeq = s
                    i += 1
                }
            case "--payload":
                if i + 1 < args.count { payloadArg = args[i + 1]; i += 1 }
            default:
                break
            }
            i += 1
        }

        let rawPayload: Data
        if let payloadArg {
            rawPayload = Data(payloadArg.utf8)
        } else {
            let stdinData = readAllStdinNonEmpty()
            guard !stdinData.isEmpty else { return 1 }
            rawPayload = stdinData
        }

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        func remainingMs() -> Int32 {
            Int32(max(1, deadline.timeIntervalSinceNow * 1000.0))
        }

        let client = IPCClient()
        defer { client.close() }

        do {
            try client.connect(to: socketPath, timeoutMs: remainingMs())
            if deadline.timeIntervalSinceNow <= 0 { return 1 }
            try client.sendRawLine(rawPayload, timeoutMs: remainingMs())

            guard waitForReply else {
                return 0
            }

            while deadline.timeIntervalSinceNow > 0 {
                let line = try client.receiveRawLine(timeoutMs: remainingMs())
                guard let lineStr = String(data: line, encoding: .utf8) else { continue }
                if isReplyMatching(line: lineStr, targetSeq: targetSeq) {
                    writeAllStdout(line)
                    writeAllStdout(Data([0x0A]))
                    return 0
                }
            }
            return 1
        } catch {
            return 1
        }
    }

    // MARK: - 2. `caron bridge` (Bash persistent FIFO <-> Unix socket bridge, zero coproc conflict)

    /// Usage: `caron bridge --in FIFO_IN --out FIFO_OUT [--socket PATH] [--timeout-ms 45] [--parent PID] [--unlink]`
    ///
    /// Wire format on `FIFO_IN` (from Bash):
    /// - `S <json>\n`       : fire-and-forget send to Caron socket (writes nothing to `FIFO_OUT`)
    /// - `Q <seq> <json>\n` : synchronous query; writes exactly 1 compact NDJSON reply line to `FIFO_OUT`
    /// - `P\n`              : liveness ping; writes `PONG\n` to `FIFO_OUT`
    /// - `X\n`              : clean shutdown
    static func runBridge(args: [String]) -> Int32 {
        // Ignore SIGPIPE so closed FIFOs or sockets never crash the bridge silently mid-write.
        signal(SIGPIPE, SIG_IGN)

        var socketPath = SocketPath.resolve()
        var inPath: String? = nil
        var outPath: String? = nil
        var timeoutMs: Int32 = 45
        var parentPID: pid_t = 0
        var shouldUnlink = false

        var i = 0
        while i < args.count {
            switch args[i] {
            case "--socket":
                if i + 1 < args.count { socketPath = args[i + 1]; i += 1 }
            case "--in":
                if i + 1 < args.count { inPath = args[i + 1]; i += 1 }
            case "--out":
                if i + 1 < args.count { outPath = args[i + 1]; i += 1 }
            case "--timeout-ms":
                if i + 1 < args.count, let ms = Int32(args[i + 1]), ms > 0 {
                    timeoutMs = min(ms, 500)
                    i += 1
                }
            case "--parent":
                if i + 1 < args.count, let pid = pid_t(args[i + 1]) {
                    parentPID = pid
                    i += 1
                }
            case "--unlink":
                shouldUnlink = true
            default:
                break
            }
            i += 1
        }

        let inFD: Int32
        let outFD: Int32
        if let inPath, let outPath {
            // Open O_RDWR on FIFO_IN and O_RDWR on FIFO_OUT? No: Bash opens O_RDWR on both so
            // open() here with O_RDONLY | O_NONBLOCK and O_WRONLY | O_NONBLOCK never deadlocks,
            // and we unlink the FIFO paths immediately so no temp files can ever leak.
            inFD = Darwin.open(inPath, O_RDONLY | O_NONBLOCK)
            guard inFD >= 0 else { return 1 }
            outFD = Darwin.open(outPath, O_WRONLY | O_NONBLOCK)
            guard outFD >= 0 else {
                Darwin.close(inFD)
                return 1
            }
            if shouldUnlink {
                Darwin.unlink(inPath)
                Darwin.unlink(outPath)
                let parentDir = (inPath as NSString).deletingLastPathComponent
                Darwin.rmdir(parentDir)
            }
        } else {
            inFD = STDIN_FILENO
            outFD = STDOUT_FILENO
            let flags = fcntl(inFD, F_GETFL, 0)
            _ = fcntl(inFD, F_SETFL, flags | O_NONBLOCK)
        }
        defer {
            if inPath != nil { Darwin.close(inFD) }
            if outPath != nil { Darwin.close(outFD) }
        }

        var client: IPCClient? = nil
        var retryAfter = Date.distantPast
        var inBuffer = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)

        func disconnectSocket() {
            client?.close()
            client = nil
        }

        func ensureConnected(maxWaitMs: Int32) -> IPCClient? {
            if let existing = client, existing.fileDescriptor >= 0 {
                return existing
            }
            if Date() < retryAfter {
                return nil
            }
            var st = stat()
            guard stat(socketPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else {
                retryAfter = Date().addingTimeInterval(1.0)
                return nil
            }
            let c = IPCClient()
            do {
                try c.connect(to: socketPath, timeoutMs: maxWaitMs)
                client = c
                return c
            } catch {
                c.close()
                retryAfter = Date().addingTimeInterval(1.0)
                return nil
            }
        }

        func drainSocket(maxBytes: Int = 65536) {
            guard let c = client, c.fileDescriptor >= 0 else { return }
            var drained = 0
            while drained < maxBytes {
                var pfd = pollfd(fd: c.fileDescriptor, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, 0) <= 0 { break }
                do {
                    _ = try c.receiveRawLine(timeoutMs: 1)
                    drained += 64
                } catch IPCProtocolError.timeout {
                    break
                } catch {
                    disconnectSocket()
                    break
                }
            }
        }

        func writeOutLine(_ line: String) {
            var data = Data(line.utf8)
            if data.last != 0x0A { data.append(0x0A) }
            var offset = 0
            let deadline = Date().addingTimeInterval(0.05)
            while offset < data.count {
                let rem = Int32(max(1, deadline.timeIntervalSinceNow * 1000.0))
                var pfd = pollfd(fd: outFD, events: Int16(POLLOUT), revents: 0)
                if poll(&pfd, 1, rem) <= 0 { break }
                let n = data.withUnsafeBytes { raw in
                    Darwin.write(outFD, raw.baseAddress!.advanced(by: offset), data.count - offset)
                }
                if n > 0 {
                    offset += n
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    continue
                } else {
                    break
                }
            }
        }

        func handleCommandLine(_ rawLine: Data) -> Bool {
            guard let line = String(data: rawLine, encoding: .utf8), !line.isEmpty else {
                return true
            }

            if line == "X" {
                return false
            }
            if line == "P" {
                writeOutLine("PONG")
                return true
            }

            if line.hasPrefix("S ") {
                let json = String(line.dropFirst(2))
                if json.contains("\"type\":\"promptReady\"") {
                    retryAfter = Date.distantPast
                }
                if let c = ensureConnected(maxWaitMs: 25) {
                    do {
                        try c.sendRawLine(Data(json.utf8), timeoutMs: 25)
                    } catch {
                        disconnectSocket()
                    }
                }
                return true
            }

            if line.hasPrefix("Q ") {
                // Format: Q <seq> <json>
                let rest = line.dropFirst(2)
                guard let sp = rest.firstIndex(of: " ") else {
                    writeOutLine("{\"v\":1,\"type\":\"noop\",\"seq\":0,\"fallback\":\"none\"}")
                    return true
                }
                let seqStr = String(rest[..<sp])
                let seqNum = Int(seqStr) ?? 0
                let json = String(rest[rest.index(after: sp)...])

                // Allow immediate reconnect attempt on explicit user control keypress.
                retryAfter = Date.distantPast
                let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
                func remMs() -> Int32 { Int32(max(1, deadline.timeIntervalSinceNow * 1000.0)) }

                guard let c = ensureConnected(maxWaitMs: min(remMs(), 25)) else {
                    writeOutLine("{\"v\":1,\"type\":\"noop\",\"seq\":\(seqNum),\"fallback\":\"offline\"}")
                    return true
                }

                // Drain stale push frames (`menuState`, `helloAck`) before waiting for our correlated reply.
                drainSocket()

                do {
                    try c.sendRawLine(Data(json.utf8), timeoutMs: remMs())
                    while deadline.timeIntervalSinceNow > 0 {
                        let replyData = try c.receiveRawLine(timeoutMs: remMs())
                        guard let replyStr = String(data: replyData, encoding: .utf8) else { continue }
                        if isReplyMatching(line: replyStr, targetSeq: seqNum) {
                            writeOutLine(replyStr)
                            return true
                        }
                    }
                    writeOutLine("{\"v\":1,\"type\":\"noop\",\"seq\":\(seqNum),\"fallback\":\"timeout\"}")
                } catch {
                    disconnectSocket()
                    writeOutLine("{\"v\":1,\"type\":\"noop\",\"seq\":\(seqNum),\"fallback\":\"offline\"}")
                }
                return true
            }

            return true
        }

        // Main event loop: multiplexes Bash FIFO commands and asynchronous Caron socket pushes.
        while true {
            if parentPID > 1 && Darwin.kill(parentPID, 0) != 0 && errno == ESRCH {
                break
            }

            var pfds: [pollfd] = [pollfd(fd: inFD, events: Int16(POLLIN), revents: 0)]
            if let c = client, c.fileDescriptor >= 0 {
                pfds.append(pollfd(fd: c.fileDescriptor, events: Int16(POLLIN), revents: 0))
            }

            let ready = pfds.withUnsafeMutableBufferPointer { buf in
                poll(buf.baseAddress, nfds_t(buf.count), 500)
            }
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                continue
            }

            // Drain unsolicited server push messages (`menuState`, `helloAck`) so socket recv buf never stalls.
            if pfds.count > 1 {
                if (pfds[1].revents & Int16(POLLHUP | POLLERR)) != 0 {
                    disconnectSocket()
                } else if (pfds[1].revents & Int16(POLLIN)) != 0 {
                    drainSocket()
                }
            }

            if (pfds[0].revents & Int16(POLLIN)) != 0 {
                let n = Darwin.read(inFD, &tmp, tmp.count)
                if n > 0 {
                    inBuffer.append(contentsOf: tmp[0..<n])
                    while let nl = inBuffer.firstIndex(of: 0x0A) {
                        let line = Data(inBuffer.prefix(upTo: nl))
                        inBuffer.removeSubrange(...nl)
                        if !handleCommandLine(line) {
                            disconnectSocket()
                            return 0
                        }
                    }
                } else if n == 0 {
                    // EOF: Bash closed the pipe.
                    break
                } else if errno != EAGAIN && errno != EWOULDBLOCK {
                    break
                }
            } else if (pfds[0].revents & Int16(POLLHUP | POLLERR)) != 0 {
                break
            }
        }

        disconnectSocket()
        return 0
    }

    // MARK: - 3. `caron dsr` (Typeahead-safe ANSI Cursor Position Report `\e[6n`)

    /// Queries the terminal cursor position via `\e[6n` ONLY when no user typeahead is already queued.
    /// Any keystrokes that arrive mid-flight before `\e[row;colR` are separated cleanly and emitted
    /// hex-encoded on line 2 so the calling shell can reinsert them without dropping a single key
    /// or echoing `^[[n;nR`.
    ///
    /// Output:
    /// - Exit 0: `<row> <col>\n` (+ optional `<hex_typeahead>\n` on line 2 if bytes arrived mid-flight)
    /// - Exit 2: skipped because user typeahead was already pending (`poll(0) > 0`), nothing written to TTY
    /// - Exit 3: terminal did not reply within timeout (still emits `0 0\n<hex_typeahead>\n` if bytes arrived)
    /// - Exit 1: `/dev/tty` unavailable
    static func runDSR(args: [String]) -> Int32 {
        var timeoutMs: Int32 = 35
        var i = 0
        while i < args.count {
            if args[i] == "--timeout-ms", i + 1 < args.count, let ms = Int32(args[i + 1]), ms > 0 {
                timeoutMs = min(ms, 200)
                i += 1
            }
            i += 1
        }

        let result = probeDSR(timeoutMs: timeoutMs)
        if let parsed = result.parsed {
            emitDSROutput(row: parsed.row, col: parsed.col, typeahead: parsed.typeahead)
            return 0
        }
        if !result.captured.isEmpty {
            emitDSROutput(row: 0, col: 0, typeahead: result.captured)
        }
        return result.status
    }

    /// Typeahead-safe ANSI DSR (`\e[6n`) probe shared by `caron dsr` and `caron doctor`.
    static func probeDSR(timeoutMs: Int32 = 80) -> (status: Int32, parsed: ParsedDSR?, captured: [UInt8]) {
        let ttyFD = Darwin.open("/dev/tty", O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard ttyFD >= 0 else { return (1, nil, []) }
        defer { Darwin.close(ttyFD) }

        func waitReadable(timeoutMs ms: Int32) -> Bool {
            var tv = timeval(
                tv_sec: Int(ms / 1000),
                tv_usec: __darwin_suseconds_t((ms % 1000) * 1000)
            )
            var readSet = fd_set()
            let intOffset = Int(ttyFD / 32)
            let bitMask = Int32(1 << (ttyFD % 32))
            withUnsafeMutableBytes(of: &readSet) { raw in
                raw.initializeMemory(as: UInt8.self, repeating: 0)
                let words = raw.bindMemory(to: Int32.self)
                if intOffset >= 0 && intOffset < words.count {
                    words[intOffset] |= bitMask
                }
            }
            let r = select(ttyFD + 1, &readSet, nil, nil, &tv)
            return r > 0
        }

        // First line of defense: if user already typed ahead, do NOT emit `\e[6n` at all!
        if waitReadable(timeoutMs: 0) {
            return (2, nil, [])
        }

        var origTerm = termios()
        guard tcgetattr(ttyFD, &origTerm) == 0 else { return (1, nil, []) }

        var rawTerm = origTerm
        rawTerm.c_lflag &= ~UInt(ICANON | ECHO)
        // CRITICAL on macOS/XNU: VMIN must be 1 (NOT 0). With VMIN=0, poll()/select() report a
        // TTY as immediately readable even when empty, causing read() to return 0 before DSR replies.
        withUnsafeMutableBytes(of: &rawTerm.c_cc) { ptr in
            ptr[Int(VMIN)] = 1
            ptr[Int(VTIME)] = 0
        }
        // TCSANOW (never TCSAFLUSH) preserves any bytes queued concurrently.
        guard tcsetattr(ttyFD, TCSANOW, &rawTerm) == 0 else { return (1, nil, []) }
        defer { _ = tcsetattr(ttyFD, TCSANOW, &origTerm) }

        // Re-check immediately after disabling echo in case a key arrived between open and tcsetattr.
        if waitReadable(timeoutMs: 0) {
            return (2, nil, [])
        }

        let query: [UInt8] = [0x1B, 0x5B, 0x36, 0x6E] // ESC [ 6 n
        let written = query.withUnsafeBytes { raw in
            Darwin.write(ttyFD, raw.baseAddress, query.count)
        }
        guard written == query.count else { return (1, nil, []) }

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var captured: [UInt8] = []
        var byte: UInt8 = 0

        while true {
            let remaining = Int32(max(0, deadline.timeIntervalSinceNow * 1000.0))
            if remaining <= 0 {
                break
            }
            if !waitReadable(timeoutMs: remaining) {
                break
            }
            let n = Darwin.read(ttyFD, &byte, 1)
            if n == 1 {
                captured.append(byte)
                if let parsed = extractDSRResponse(from: captured) {
                    return (0, parsed, captured)
                }
                if captured.count >= 256 {
                    break
                }
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                continue
            } else {
                break
            }
        }

        return (3, nil, captured)
    }

    struct ParsedDSR: Equatable {
        let row: Int
        let col: Int
        let typeahead: [UInt8]
    }

    /// Extracts `\x1B[<row>;<col>R` from `bytes` while preserving all surrounding typeahead bytes in order.
    static func extractDSRResponse(from bytes: [UInt8]) -> ParsedDSR? {
        let count = bytes.count
        var i = 0
        while i + 5 < count {
            if bytes[i] == 0x1B && bytes[i + 1] == 0x5B { // ESC [
                var j = i + 2
                var row = 0
                var rowDigits = 0
                while j < count && bytes[j] >= 0x30 && bytes[j] <= 0x39 {
                    row = row * 10 + Int(bytes[j] - 0x30)
                    rowDigits += 1
                    j += 1
                    if rowDigits > 5 { break }
                }
                if rowDigits > 0 && j < count && bytes[j] == 0x3B { // ';'
                    j += 1
                    var col = 0
                    var colDigits = 0
                    while j < count && bytes[j] >= 0x30 && bytes[j] <= 0x39 {
                        col = col * 10 + Int(bytes[j] - 0x30)
                        colDigits += 1
                        j += 1
                        if colDigits > 5 { break }
                    }
                    if colDigits > 0 && j < count && bytes[j] == 0x52 { // 'R'
                        var typeahead: [UInt8] = []
                        if i > 0 { typeahead.append(contentsOf: bytes[0..<i]) }
                        if j + 1 < count { typeahead.append(contentsOf: bytes[(j + 1)..<count]) }
                        return ParsedDSR(row: row, col: col, typeahead: typeahead)
                    }
                }
            }
            i += 1
        }
        return nil
    }

    private static func emitDSROutput(row: Int, col: Int, typeahead: [UInt8]) {
        var out = "\(row) \(col)\n"
        if !typeahead.isEmpty {
            out += typeahead.map { String(format: "%02x", $0) }.joined()
            out += "\n"
        }
        writeAllStdout(Data(out.utf8))
    }

    // MARK: - Private Utilities

    private static func isReplyMatching(line: String, targetSeq: Int?) -> Bool {
        let isApplyOrNoop = line.contains("\"type\":\"apply\"") || line.contains("\"type\":\"noop\"")
        guard isApplyOrNoop else { return false }
        guard let targetSeq else { return true }
        return line.contains("\"seq\":\(targetSeq),") || line.contains("\"seq\":\(targetSeq)}")
    }

    private static func readAllStdinNonEmpty() -> Data {
        var result = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(STDIN_FILENO, &buf, buf.count)
            if n > 0 {
                result.append(contentsOf: buf[0..<n])
                if let nl = result.firstIndex(of: 0x0A) {
                    return Data(result.prefix(upTo: nl))
                }
                if result.count > 65536 { break }
            } else {
                break
            }
        }
        return result
    }

    private static func writeAllStdout(_ data: Data) {
        var offset = 0
        while offset < data.count {
            let n = data.withUnsafeBytes { raw in
                Darwin.write(STDOUT_FILENO, raw.baseAddress!.advanced(by: offset), data.count - offset)
            }
            if n > 0 {
                offset += n
            } else {
                break
            }
        }
    }
}
