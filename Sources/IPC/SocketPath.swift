import Darwin
import Foundation

/// Resolves and validates the local Unix domain socket path for Caron.
///
/// Priority:
/// 1. `CARON_SOCKET` environment variable (useful for isolated tests).
/// 2. User-private `$TMPDIR/caron.sock` if its UTF-8 path fits within macOS `sockaddr_un.sun_path` limit (104 bytes).
/// 3. Fallback `/tmp/caron-<uid>/ipc.sock` inside a `0700` user-owned directory.
public enum SocketPath {
    /// macOS `sockaddr_un.sun_path` is 104 bytes including NUL terminator; leave a small safety margin.
    public static let maxSafePathBytes = 100

    public static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        uid: uid_t = getuid()
    ) -> String {
        if let override = environment["CARON_SOCKET"], !override.isEmpty {
            return override
        }

        let tmpCandidateDir: String?
        if let envTmp = environment["TMPDIR"], !envTmp.isEmpty {
            tmpCandidateDir = envTmp
        } else {
            let nsTmp = NSTemporaryDirectory()
            tmpCandidateDir = nsTmp.isEmpty ? nil : nsTmp
        }

        if let dir = tmpCandidateDir {
            let trimmed = dir.hasSuffix("/") ? String(dir.dropLast()) : dir
            let candidate = "\(trimmed)/caron.sock"
            if candidate.utf8.count <= maxSafePathBytes {
                return candidate
            }
        }

        return "/tmp/caron-\(uid)/ipc.sock"
    }

    /// Ensures the parent directory exists and is safe for creating a user-private socket.
    public static func prepareParentDirectory(for socketPath: String, uid: uid_t = getuid()) throws {
        guard socketPath.utf8.count < 104 else {
            throw IPCProtocolError.socketPathTooLong(socketPath)
        }

        let url = URL(fileURLWithPath: socketPath)
        let dirPath = url.deletingLastPathComponent().path
        let fm = FileManager.default

        if !fm.fileExists(atPath: dirPath) {
            try fm.createDirectory(
                atPath: dirPath,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        var st = stat()
        guard lstat(dirPath, &st) == 0 else {
            throw IPCProtocolError.systemCallFailed("lstat(\(dirPath))", errno)
        }

        // For dedicated /tmp/caron-<uid> directory, enforce strict ownership and 0700 mode.
        if dirPath.hasPrefix("/tmp/caron-") {
            if st.st_uid != uid || (st.st_mode & S_IFMT) != S_IFDIR {
                throw IPCProtocolError.insecureDirectory(dirPath)
            }
            _ = chmod(dirPath, 0o700)
        }
    }
}
