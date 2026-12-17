import Darwin
import Dispatch
import Foundation

public struct IPCConnectionID: Hashable, Sendable {
    public let rawValue: UInt64
    public init(_ rawValue: UInt64) { self.rawValue = rawValue }
}

public enum IPCServerEvent: Sendable {
    case message(IPCConnectionID, ShellToAppMessage)
    case disconnected(IPCConnectionID, sessionId: String?)
}

/// Non-blocking POSIX Unix Domain Socket NDJSON server.
///
/// Privacy: never logs command buffers, paths, or suggestion payloads.
public final class IPCServer: @unchecked Sendable {
    public static let maxFrameBytes = 64 * 1024

    public let socketPath: String

    private let queue = DispatchQueue(label: "dev.caron.ipc.server", qos: .userInteractive)
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var nextConnID: UInt64 = 1
    private var clients: [IPCConnectionID: ClientState] = [:]
    private var sessionToConnection: [String: IPCConnectionID] = [:]
    private var eventHandler: (@Sendable (IPCServerEvent) -> Void)?
    private var isStopped = false

    private final class ClientState {
        let id: IPCConnectionID
        let fd: Int32
        var readSource: DispatchSourceRead?
        var readBuffer = Data()
        var sessionId: String?

        init(id: IPCConnectionID, fd: Int32) {
            self.id = id
            self.fd = fd
        }
    }

    public init(socketPath: String = SocketPath.resolve()) {
        self.socketPath = socketPath
    }

    deinit {
        stop()
    }

    public func start(onEvent: @escaping @Sendable (IPCServerEvent) -> Void) throws {
        try SocketPath.prepareParentDirectory(for: socketPath)

        // Check if another active instance is listening on the socket before unlinking.
        if FileManager.default.fileExists(atPath: socketPath) {
            if Self.isSocketAlive(at: socketPath) {
                throw IPCProtocolError.serverAlreadyRunning(socketPath)
            }
            unlink(socketPath)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IPCProtocolError.systemCallFailed("socket", errno)
        }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            Darwin.close(fd)
            throw IPCProtocolError.socketPathTooLong(socketPath)
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
            pathBytes.withUnsafeBytes { srcPtr in
                rawPtr.copyMemory(from: srcPtr)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw IPCProtocolError.systemCallFailed("bind", err)
        }

        // Restrict socket strictly to current user (0600).
        _ = chmod(socketPath, 0o600)

        guard Darwin.listen(fd, 64) == 0 else {
            let err = errno
            Darwin.close(fd)
            unlink(socketPath)
            throw IPCProtocolError.systemCallFailed("listen", err)
        }

        queue.sync {
            self.isStopped = false
            self.listenFD = fd
            self.eventHandler = onEvent

            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: self.queue)
            source.setEventHandler { [weak self] in
                self?.acceptPendingConnections()
            }
            source.setCancelHandler {
                Darwin.close(fd)
            }
            self.acceptSource = source
            source.resume()
        }
    }

    public func stop() {
        queue.sync {
            guard !isStopped else { return }
            isStopped = true

            for (_, client) in clients {
                client.readSource?.cancel()
            }
            clients.removeAll()
            sessionToConnection.removeAll()

            if let source = acceptSource {
                source.cancel()
                acceptSource = nil
            } else if listenFD >= 0 {
                Darwin.close(listenFD)
            }
            listenFD = -1
            eventHandler = nil
            unlink(socketPath)
        }
    }

    /// Sends a message to a specific connection asynchronously without blocking the caller.
    public func send(_ message: AppToShellMessage, to connectionID: IPCConnectionID) {
        guard let payload = try? message.encodeLine() else { return }
        queue.async { [weak self] in
            guard let self, let client = self.clients[connectionID] else { return }
            self.writeAll(payload, to: client)
        }
    }

    /// Sends a message to the connection currently owning `sessionId`.
    public func send(_ message: AppToShellMessage, toSession sessionId: String) {
        guard let payload = try? message.encodeLine() else { return }
        queue.async { [weak self] in
            guard let self,
                  let connID = self.sessionToConnection[sessionId],
                  let client = self.clients[connID]
            else { return }
            self.writeAll(payload, to: client)
        }
    }

    // MARK: - Private (runs on `queue`)

    private func acceptPendingConnections() {
        while listenFD >= 0 {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                }
                break
            }

            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(clientFD, F_GETFL, 0)
            _ = fcntl(clientFD, F_SETFL, flags | O_NONBLOCK)

            let id = IPCConnectionID(nextConnID)
            nextConnID += 1

            let state = ClientState(id: id, fd: clientFD)
            let readSource = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
            readSource.setEventHandler { [weak self] in
                self?.readAvailable(from: id)
            }
            readSource.setCancelHandler {
                Darwin.close(clientFD)
            }
            state.readSource = readSource
            clients[id] = state
            readSource.resume()
        }
    }

    private func readAvailable(from id: IPCConnectionID) {
        guard let client = clients[id] else { return }
        var buffer = [UInt8](repeating: 0, count: 4096)

        while true {
            let n = Darwin.read(client.fd, &buffer, buffer.count)
            if n > 0 {
                client.readBuffer.append(contentsOf: buffer[0..<n])
                if client.readBuffer.count > Self.maxFrameBytes * 2 {
                    disconnect(id)
                    return
                }
                processFrames(for: client)
            } else if n == 0 {
                disconnect(id)
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                disconnect(id)
                return
            }
        }
    }

    private func processFrames(for client: ClientState) {
        while let newlineIndex = client.readBuffer.firstIndex(of: 0x0A) {
            let lineData = client.readBuffer.prefix(upTo: newlineIndex)
            client.readBuffer.removeSubrange(...newlineIndex)

            guard !lineData.isEmpty, lineData.count <= Self.maxFrameBytes else { continue }
            guard let message = try? ShellToAppMessage.decode(from: Data(lineData)) else { continue }

            let sid = message.sessionId
            client.sessionId = sid
            sessionToConnection[sid] = client.id

            eventHandler?(.message(client.id, message))
        }
    }

    private func writeAll(_ data: Data, to client: ClientState) {
        var totalWritten = 0
        let count = data.count
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            while totalWritten < count {
                let n = Darwin.write(client.fd, base.advanced(by: totalWritten), count - totalWritten)
                if n > 0 {
                    totalWritten += n
                } else if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                    // Brief poll wait (max 20ms) so we never block the server queue on a stalled shell.
                    var pfd = pollfd(fd: client.fd, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&pfd, 1, 20)
                    if ready <= 0 {
                        disconnect(client.id)
                        return
                    }
                } else {
                    disconnect(client.id)
                    return
                }
            }
        }
    }

    private func disconnect(_ id: IPCConnectionID) {
        guard let client = clients.removeValue(forKey: id) else { return }
        let sid = client.sessionId
        if let sid, sessionToConnection[sid] == id {
            sessionToConnection.removeValue(forKey: sid)
        }
        client.readSource?.cancel()
        client.readSource = nil
        eventHandler?(.disconnected(id, sessionId: sid))
    }

    public static func isSocketAlive(at path: String) -> Bool {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPtr in
            bytes.withUnsafeBytes { srcPtr in
                rawPtr.copyMemory(from: srcPtr)
            }
        }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return res == 0
    }
}
