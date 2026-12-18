import Darwin
import Foundation

/// Lightweight POSIX Unix Domain Socket client with strict timeouts.
/// Used by integration tests and CLI health checks (`caron status`).
public final class IPCClient: @unchecked Sendable {
    private var fd: Int32 = -1
    private var readBuffer = Data()

    public init() {}

    deinit {
        close()
    }

    public func connect(to socketPath: String = SocketPath.resolve(), timeoutMs: Int32 = 200) throws {
        let sockFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sockFD >= 0 else {
            throw IPCProtocolError.systemCallFailed("socket", errno)
        }

        var noSigPipe: Int32 = 1
        setsockopt(sockFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(sockFD, F_GETFL, 0)
        _ = fcntl(sockFD, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(sockFD)
            throw IPCProtocolError.socketPathTooLong(socketPath)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
            bytes.withUnsafeBytes { srcPtr in
                rawPtr.copyMemory(from: srcPtr)
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(sockFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        if res < 0 && errno != EINPROGRESS {
            let err = errno
            Darwin.close(sockFD)
            throw IPCProtocolError.systemCallFailed("connect", err)
        }

        if res < 0 {
            var pfd = pollfd(fd: sockFD, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, timeoutMs)
            if ready <= 0 {
                Darwin.close(sockFD)
                throw IPCProtocolError.timeout
            }
            var soError: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(sockFD, SOL_SOCKET, SO_ERROR, &soError, &len)
            if soError != 0 {
                Darwin.close(sockFD)
                throw IPCProtocolError.systemCallFailed("connect", soError)
            }
        }

        self.fd = sockFD
    }

    public func send(_ message: ShellToAppMessage, timeoutMs: Int32 = 200) throws {
        var payload = try message.encode()
        payload.append(0x0A)
        try sendRawLine(payload, timeoutMs: timeoutMs)
    }

    /// Sends a pre-encoded NDJSON line (appending `\n` if missing) within an absolute deadline.
    public func sendRawLine(_ rawLine: Data, timeoutMs: Int32 = 50) throws {
        guard fd >= 0 else { throw IPCProtocolError.disconnected }
        var payload = rawLine
        if payload.last != 0x0A {
            payload.append(0x0A)
        }

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var offset = 0
        while offset < payload.count {
            let remainingMs = Int32(max(0, deadline.timeIntervalSinceNow * 1000.0))
            if remainingMs <= 0 { throw IPCProtocolError.timeout }

            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = poll(&pfd, 1, remainingMs)
            if ready == 0 { throw IPCProtocolError.timeout }
            if ready < 0 { throw IPCProtocolError.systemCallFailed("poll", errno) }

            let n = payload.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress!.advanced(by: offset), payload.count - offset)
            }
            if n > 0 {
                offset += n
            } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                continue
            } else {
                throw IPCProtocolError.disconnected
            }
        }
    }

    public func receive(timeoutMs: Int32 = 500) throws -> AppToShellMessage {
        let line = try receiveRawLine(timeoutMs: timeoutMs)
        return try AppToShellMessage.decode(from: line)
    }

    /// Reads one raw NDJSON line (without trailing `\n`) within an absolute deadline.
    public func receiveRawLine(timeoutMs: Int32 = 50) throws -> Data {
        guard fd >= 0 else { throw IPCProtocolError.disconnected }

        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        var tmp = [UInt8](repeating: 0, count: 4096)

        while true {
            if let nl = readBuffer.firstIndex(of: 0x0A) {
                let line = Data(readBuffer.prefix(upTo: nl))
                readBuffer.removeSubrange(...nl)
                return line
            }

            let remainingMs = Int32(max(0, deadline.timeIntervalSinceNow * 1000.0))
            if remainingMs <= 0 {
                throw IPCProtocolError.timeout
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, remainingMs)
            if ready == 0 { throw IPCProtocolError.timeout }
            if ready < 0 { throw IPCProtocolError.systemCallFailed("poll", errno) }

            let n = Darwin.read(fd, &tmp, tmp.count)
            if n > 0 {
                readBuffer.append(contentsOf: tmp[0..<n])
            } else if n == 0 {
                throw IPCProtocolError.disconnected
            } else if errno != EAGAIN && errno != EWOULDBLOCK {
                throw IPCProtocolError.systemCallFailed("read", errno)
            }
        }
    }

    /// Underlying socket file descriptor (for event-loop bridging in `caron bridge`).
    public var fileDescriptor: Int32 { fd }

    public func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        readBuffer.removeAll()
    }
}
