import Darwin
import Foundation

public struct CommandExecutionResult: Sendable, Equatable {
    public let stdout: String
    public let stderr: String
    public let status: Int32

    public init(stdout: String, stderr: String, status: Int32) {
        self.stdout = stdout
        self.stderr = stderr
        self.status = status
    }
}

/// Executes completion spec generator commands locally inside the session's `cwd`,
/// enforcing strict offline-only security, timeouts, and mtime/TTL caching.
public final class GeneratorRunner: @unchecked Sendable {
    private static let maxOutputBytes = 512 * 1024

    /// Executables blocked to guarantee Caron never sends data over the network.
    private static let blockedNetworkCommands: Set<String> = [
        "curl", "wget", "http", "https", "nc", "ncat", "netcat", "socat",
        "ssh", "scp", "sftp", "rsync", "ftp", "telnet", "dig", "nslookup",
        "host", "ping", "traceroute", "whois", "fetch", "aria2c",
    ]

    private struct CacheKey: Hashable {
        let command: String
        let args: [String]
        let cwd: String
    }

    private struct CacheEntry {
        let result: CommandExecutionResult
        let storedAt: Date
        let fingerprint: String?
    }

    private let lock = NSLock()
    private var cache: [CacheKey: CacheEntry] = [:]
    private var executableCache: [String: String] = [:]
    private let defaultTimeoutSeconds: TimeInterval
    private let defaultTTLSeconds: TimeInterval
    private let searchPaths: [String]

    public init(
        defaultTimeoutSeconds: TimeInterval = 0.25,
        defaultTTLSeconds: TimeInterval = 3.0
    ) {
        self.defaultTimeoutSeconds = defaultTimeoutSeconds
        self.defaultTTLSeconds = defaultTTLSeconds
        self.searchPaths = Self.buildSearchPaths()
    }

    /// Clears the in-memory generator cache.
    public func clearCache() {
        lock.lock()
        cache.removeAll()
        lock.unlock()
    }

    /// Runs a generator command synchronously with caching, offline enforcement, and a strict timeout.
    public func run(
        command: String,
        args: [String],
        cwd: String,
        timeoutSeconds: TimeInterval? = nil,
        ttlSeconds: TimeInterval? = nil
    ) -> CommandExecutionResult {
        // Offline security check: block any direct network binary or shell snippet invoking one.
        if isBlockedNetworkInvocation(command: command, args: args) {
            return CommandExecutionResult(
                stdout: "",
                stderr: "blocked: local-only mode forbids network commands",
                status: 1
            )
        }

        let effectiveTTL = ttlSeconds ?? defaultTTLSeconds
        let key = CacheKey(command: command, args: args, cwd: cwd)
        let fingerprint = computeStateFingerprint(command: command, args: args, cwd: cwd)

        lock.lock()
        if let cached = cache[key] {
            let age = Date().timeIntervalSince(cached.storedAt)
            if let fp = fingerprint, let cachedFP = cached.fingerprint {
                // When backed by an exact filesystem fingerprint (e.g. .git/refs or package.json mtime),
                // cache remains valid across quick edits while instantly invalidating on repo changes.
                if fp == cachedFP && age < max(effectiveTTL, 30.0) {
                    lock.unlock()
                    return cached.result
                }
            } else if age < effectiveTTL {
                lock.unlock()
                return cached.result
            }
        }
        lock.unlock()

        let result: CommandExecutionResult
        if let fast = runInProcessFastPath(command: command, args: args, cwd: cwd) {
            result = fast
        } else {
            result = executeProcess(
                command: command,
                args: args,
                cwd: cwd,
                timeoutSeconds: timeoutSeconds ?? defaultTimeoutSeconds
            )
        }

        lock.lock()
        if cache.count > 256 {
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = CacheEntry(result: result, storedAt: Date(), fingerprint: fingerprint)
        lock.unlock()

        return result
    }

    private func isBlockedNetworkInvocation(command: String, args: [String]) -> Bool {
        let base = URL(fileURLWithPath: command).lastPathComponent.lowercased()
        if Self.blockedNetworkCommands.contains(base) {
            return true
        }
        if base == "sh" || base == "bash" || base == "zsh" {
            let joined = args.joined(separator: " ").lowercased()
            if joined.contains("http://") || joined.contains("https://") {
                return true
            }
            for blocked in Self.blockedNetworkCommands {
                if joined.range(of: "\\b\(blocked)\\b", options: .regularExpression) != nil {
                    return true
                }
            }
        }
        return false
    }

    private func executeProcess(
        command: String,
        args: [String],
        cwd: String,
        timeoutSeconds: TimeInterval
    ) -> CommandExecutionResult {
        guard let executablePath = resolveExecutable(command) else {
            return CommandExecutionResult(stdout: "", stderr: "command not found", status: 127)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = args

        if FileManager.default.fileExists(atPath: cwd) {
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        }

        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPaths.joined(separator: ":")
        env["GIT_OPTIONAL_LOCKS"] = "0"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = env["LC_ALL"] ?? "en_US.UTF-8"
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        final class PipeAccumulator: @unchecked Sendable {
            let lock = NSLock()
            var data = Data()
            func append(_ chunk: Data, limit: Int) {
                lock.lock()
                if data.count < limit {
                    let remaining = limit - data.count
                    data.append(chunk.prefix(remaining))
                }
                lock.unlock()
            }
            func snapshot() -> Data {
                lock.lock()
                defer { lock.unlock() }
                return data
            }
        }

        let outAcc = PipeAccumulator()
        let errAcc = PipeAccumulator()
        let outGroup = DispatchGroup()

        let outHandle = stdoutPipe.fileHandleForReading
        let errHandle = stderrPipe.fileHandleForReading

        outGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let chunk = outHandle.availableData
                if chunk.isEmpty { break }
                outAcc.append(chunk, limit: Self.maxOutputBytes)
            }
            outGroup.leave()
        }

        outGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let chunk = errHandle.availableData
                if chunk.isEmpty { break }
                errAcc.append(chunk, limit: 64 * 1024)
            }
            outGroup.leave()
        }

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            return CommandExecutionResult(stdout: "", stderr: error.localizedDescription, status: 1)
        }

        let waitResult = exitSemaphore.wait(timeout: .now() + timeoutSeconds)
        if waitResult == .timedOut {
            process.terminate()
            _ = exitSemaphore.wait(timeout: .now() + 0.05)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            return CommandExecutionResult(stdout: "", stderr: "generator timeout", status: 124)
        }

        _ = outGroup.wait(timeout: .now() + 0.05)

        let stdout = String(data: outAcc.snapshot(), encoding: .utf8) ?? ""
        let stderr = String(data: errAcc.snapshot(), encoding: .utf8) ?? ""
        return CommandExecutionResult(stdout: stdout, stderr: stderr, status: process.terminationStatus)
    }

    /// Zero-fork in-process fast path for trivial read-only file/cwd generators (`cat`, `pwd`)
    /// frequently invoked by `npm`, `make`, `yarn`, `pnpm`, and `cargo` specs.
    private func runInProcessFastPath(
        command: String,
        args: [String],
        cwd: String
    ) -> CommandExecutionResult? {
        let base = URL(fileURLWithPath: command).lastPathComponent
        if base == "pwd" && args.isEmpty {
            return CommandExecutionResult(stdout: cwd + "\n", stderr: "", status: 0)
        }
        if base == "cat" && !args.isEmpty && args.allSatisfy({ !$0.hasPrefix("-") }) {
            let cwdURL = URL(fileURLWithPath: cwd, isDirectory: true)
            var out = Data()
            var anyRead = false
            for arg in args {
                let fileURL = arg.hasPrefix("/")
                    ? URL(fileURLWithPath: arg)
                    : cwdURL.appendingPathComponent(arg)
                if let data = try? Data(contentsOf: fileURL) {
                    anyRead = true
                    let remaining = Self.maxOutputBytes - out.count
                    if remaining > 0 {
                        out.append(data.prefix(remaining))
                    }
                }
            }
            if anyRead {
                return CommandExecutionResult(
                    stdout: String(data: out, encoding: .utf8) ?? "",
                    stderr: "",
                    status: 0
                )
            }
            return CommandExecutionResult(stdout: "", stderr: "No such file or directory", status: 1)
        }
        return nil
    }

    private func resolveExecutable(_ command: String) -> String? {
        if command.contains("/") {
            return FileManager.default.isExecutableFile(atPath: command) ? command : nil
        }
        lock.lock()
        if let cached = executableCache[command] {
            lock.unlock()
            return cached.isEmpty ? nil : cached
        }
        lock.unlock()

        let fm = FileManager.default
        var found: String? = nil
        for dir in searchPaths {
            let candidate = (dir as NSString).appendingPathComponent(command)
            if fm.isExecutableFile(atPath: candidate) {
                found = candidate
                break
            }
        }

        lock.lock()
        executableCache[command] = found ?? ""
        lock.unlock()
        return found
    }

    private func computeStateFingerprint(command: String, args: [String], cwd: String) -> String? {
        let base = URL(fileURLWithPath: command).lastPathComponent
        if base == "git" {
            guard let gitDir = findGitDir(startingAt: cwd) else { return nil }
            let paths = [
                (gitDir as NSString).appendingPathComponent("HEAD"),
                (gitDir as NSString).appendingPathComponent("packed-refs"),
                (gitDir as NSString).appendingPathComponent("refs/heads"),
                (gitDir as NSString).appendingPathComponent("refs/remotes"),
                (gitDir as NSString).appendingPathComponent("config"),
                (gitDir as NSString).appendingPathComponent("index"),
            ]
            return paths.map { mtimeStamp($0) }.joined(separator: "|")
        }

        if base == "npm" || base == "yarn" || base == "pnpm" || base == "bun"
            || (base == "bash" && args.joined(separator: " ").contains("package.json"))
        {
            if let pkg = findUpwardFile("package.json", startingAt: cwd) {
                return mtimeStamp(pkg)
            }
        }

        if base == "make" {
            for candidate in ["GNUmakefile", "makefile", "Makefile"] {
                if let f = findUpwardFile(candidate, startingAt: cwd) {
                    return mtimeStamp(f)
                }
            }
        }

        if base == "cargo" {
            if let f = findUpwardFile("Cargo.toml", startingAt: cwd) {
                return mtimeStamp(f)
            }
        }

        if base == "docker-compose" || (base == "docker" && args.first == "compose") {
            for candidate in ["compose.yaml", "compose.yml", "docker-compose.yml", "docker-compose.yaml"] {
                if let f = findUpwardFile(candidate, startingAt: cwd) {
                    return mtimeStamp(f)
                }
            }
        }

        if base == "just" {
            for candidate in ["justfile", "Justfile", ".justfile"] {
                if let f = findUpwardFile(candidate, startingAt: cwd) {
                    return mtimeStamp(f)
                }
            }
        }

        return nil
    }

    private func findGitDir(startingAt cwd: String) -> String? {
        var current = URL(fileURLWithPath: cwd).standardizedFileURL
        let fm = FileManager.default
        for _ in 0..<32 {
            let dotGit = current.appendingPathComponent(".git").path
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit, isDirectory: &isDir) {
                if isDir.boolValue {
                    return dotGit
                }
                // Worktree / submodule `.git` file pointing to `gitdir: ...`
                if let content = try? String(contentsOfFile: dotGit, encoding: .utf8),
                   content.hasPrefix("gitdir:")
                {
                    let target = content.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                    if target.hasPrefix("/") {
                        return target
                    }
                    return current.appendingPathComponent(target).standardizedFileURL.path
                }
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    private func findUpwardFile(_ filename: String, startingAt cwd: String) -> String? {
        var current = URL(fileURLWithPath: cwd).standardizedFileURL
        let fm = FileManager.default
        for _ in 0..<32 {
            let candidate = current.appendingPathComponent(filename).path
            if fm.fileExists(atPath: candidate) {
                return candidate
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    private func mtimeStamp(_ path: String) -> String {
        var st = stat()
        guard stat(path, &st) == 0 else { return "0" }
        return "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)"
    }

    private static func buildSearchPaths() -> [String] {
        var dirs: [String] = []
        let fm = FileManager.default

        // Prefer real Developer toolchain binaries BEFORE `/usr/bin` xcrun shims (`make`, `git`, etc.)
        // because macOS `/usr/bin/make` invokes `xcrun` lookup on every call (can add 10–5000ms!).
        let directToolchainDirs = [
            "/Applications/Xcode.app/Contents/Developer/usr/bin",
            "/Library/Developer/CommandLineTools/usr/bin",
        ]
        for d in directToolchainDirs where fm.fileExists(atPath: d) {
            dirs.append(d)
        }

        let standardPrefix = ["/opt/homebrew/bin", "/usr/local/bin"]
        for d in standardPrefix where !dirs.contains(d) {
            dirs.append(d)
        }

        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for d in envPath.split(separator: ":").map(String.init) where !d.isEmpty && !dirs.contains(d) {
                dirs.append(d)
            }
        }

        let standardFallback = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        for d in standardFallback where !dirs.contains(d) {
            dirs.append(d)
        }
        return dirs
    }
}
