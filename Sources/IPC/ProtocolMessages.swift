import Foundation

public enum ProtocolVersion {
    public static let current = 1
}

// MARK: - Shell -> App Messages

public enum KeyActionKind: String, Codable, Sendable, Equatable {
    case up
    case down
    case acceptTab
    case acceptEnter
    case dismiss
}

public struct HelloMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let sessionId: String
    public let shell: String
    public let shellVersion: String
    public let pid: Int32
    public let tty: String
    public let termProgram: String?
    public let columns: Int?
    public let lines: Int?
    public let ephemeral: Bool?
    public let weztermPaneId: String?

    public init(
        v: Int = ProtocolVersion.current,
        sessionId: String,
        shell: String,
        shellVersion: String,
        pid: Int32,
        tty: String,
        termProgram: String? = nil,
        columns: Int? = nil,
        lines: Int? = nil,
        ephemeral: Bool? = nil,
        weztermPaneId: String? = nil
    ) {
        self.v = v
        self.type = "hello"
        self.sessionId = sessionId
        self.shell = shell
        self.shellVersion = shellVersion
        self.pid = pid
        self.tty = tty
        self.termProgram = termProgram
        self.columns = columns
        self.lines = lines
        self.ephemeral = ephemeral
        self.weztermPaneId = weztermPaneId
    }
}

public struct BufferUpdateMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let sessionId: String
    public let seq: Int
    public let buffer: String
    public let cursor: Int
    public let cwd: String
    public let columns: Int?
    public let lines: Int?
    public let cursorRow: Int?
    public let cursorCol: Int?
    public let ephemeral: Bool?
    public let shell: String?

    public init(
        v: Int = ProtocolVersion.current,
        sessionId: String,
        seq: Int,
        buffer: String,
        cursor: Int,
        cwd: String,
        columns: Int? = nil,
        lines: Int? = nil,
        cursorRow: Int? = nil,
        cursorCol: Int? = nil,
        ephemeral: Bool? = nil,
        shell: String? = nil
    ) {
        self.v = v
        self.type = "bufferUpdate"
        self.sessionId = sessionId
        self.seq = seq
        self.buffer = buffer
        self.cursor = cursor
        self.cwd = cwd
        self.columns = columns
        self.lines = lines
        self.cursorRow = cursorRow
        self.cursorCol = cursorCol
        self.ephemeral = ephemeral
        self.shell = shell
    }
}

public struct KeyActionMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let sessionId: String
    public let seq: Int
    public let action: KeyActionKind
    /// When `true`, the server always responds with `apply` or `noop` (including for `up`, `down`,
    /// and `dismiss`), allowing synchronous shells (Bash, Fish) to query open menu state cleanly.
    public let expectReply: Bool?
    public let buffer: String?
    public let cursor: Int?
    public let cwd: String?
    public let ephemeral: Bool?
    public let shell: String?

    public init(
        v: Int = ProtocolVersion.current,
        sessionId: String,
        seq: Int,
        action: KeyActionKind,
        expectReply: Bool? = nil,
        buffer: String? = nil,
        cursor: Int? = nil,
        cwd: String? = nil,
        ephemeral: Bool? = nil,
        shell: String? = nil
    ) {
        self.v = v
        self.type = "keyAction"
        self.sessionId = sessionId
        self.seq = seq
        self.action = action
        self.expectReply = expectReply
        self.buffer = buffer
        self.cursor = cursor
        self.cwd = cwd
        self.ephemeral = ephemeral
        self.shell = shell
    }
}

public struct CommandStartMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let sessionId: String
    public let seq: Int
    public let cwd: String
    public let ephemeral: Bool?

    public init(
        v: Int = ProtocolVersion.current,
        sessionId: String,
        seq: Int,
        cwd: String,
        ephemeral: Bool? = nil
    ) {
        self.v = v
        self.type = "commandStart"
        self.sessionId = sessionId
        self.seq = seq
        self.cwd = cwd
        self.ephemeral = ephemeral
    }
}

public struct PromptReadyMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let sessionId: String
    public let seq: Int
    public let cwd: String
    public let columns: Int?
    public let lines: Int?
    public let ephemeral: Bool?
    public let weztermPaneId: String?

    public init(
        v: Int = ProtocolVersion.current,
        sessionId: String,
        seq: Int,
        cwd: String,
        columns: Int? = nil,
        lines: Int? = nil,
        ephemeral: Bool? = nil,
        weztermPaneId: String? = nil
    ) {
        self.v = v
        self.type = "promptReady"
        self.sessionId = sessionId
        self.seq = seq
        self.cwd = cwd
        self.columns = columns
        self.lines = lines
        self.ephemeral = ephemeral
        self.weztermPaneId = weztermPaneId
    }
}

public struct GoodbyeMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let sessionId: String

    public init(v: Int = ProtocolVersion.current, sessionId: String) {
        self.v = v
        self.type = "goodbye"
        self.sessionId = sessionId
    }
}

public enum ShellToAppMessage: Sendable, Equatable {
    case hello(HelloMessage)
    case bufferUpdate(BufferUpdateMessage)
    case keyAction(KeyActionMessage)
    case commandStart(CommandStartMessage)
    case promptReady(PromptReadyMessage)
    case goodbye(GoodbyeMessage)

    public var sessionId: String {
        switch self {
        case .hello(let m): return m.sessionId
        case .bufferUpdate(let m): return m.sessionId
        case .keyAction(let m): return m.sessionId
        case .commandStart(let m): return m.sessionId
        case .promptReady(let m): return m.sessionId
        case .goodbye(let m): return m.sessionId
        }
    }

    private struct Envelope: Decodable {
        let type: String
    }

    public static func decode(from data: Data) throws -> ShellToAppMessage {
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(Envelope.self, from: data)
        switch envelope.type {
        case "hello":
            return .hello(try decoder.decode(HelloMessage.self, from: data))
        case "bufferUpdate":
            return .bufferUpdate(try decoder.decode(BufferUpdateMessage.self, from: data))
        case "keyAction":
            return .keyAction(try decoder.decode(KeyActionMessage.self, from: data))
        case "commandStart":
            return .commandStart(try decoder.decode(CommandStartMessage.self, from: data))
        case "promptReady":
            return .promptReady(try decoder.decode(PromptReadyMessage.self, from: data))
        case "goodbye":
            return .goodbye(try decoder.decode(GoodbyeMessage.self, from: data))
        default:
            throw IPCProtocolError.unknownMessageType(envelope.type)
        }
    }

    public func encode() throws -> Data {
        let encoder = JSONEncoder()
        switch self {
        case .hello(let m): return try encoder.encode(m)
        case .bufferUpdate(let m): return try encoder.encode(m)
        case .keyAction(let m): return try encoder.encode(m)
        case .commandStart(let m): return try encoder.encode(m)
        case .promptReady(let m): return try encoder.encode(m)
        case .goodbye(let m): return try encoder.encode(m)
        }
    }
}

// MARK: - App -> Shell Messages

public struct HelloAckMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let appVersion: String
    public let accessibilityTrusted: Bool?
    public let appBundlePath: String?

    public init(
        v: Int = ProtocolVersion.current,
        appVersion: String,
        accessibilityTrusted: Bool? = nil,
        appBundlePath: String? = nil
    ) {
        self.v = v
        self.type = "helloAck"
        self.appVersion = appVersion
        self.accessibilityTrusted = accessibilityTrusted
        self.appBundlePath = appBundlePath
    }
}

public struct MenuStateMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let seq: Int
    public let open: Bool
    public let itemCount: Int

    public init(
        v: Int = ProtocolVersion.current,
        seq: Int,
        open: Bool,
        itemCount: Int
    ) {
        self.v = v
        self.type = "menuState"
        self.seq = seq
        self.open = open
        self.itemCount = itemCount
    }
}

/// Inserts text into the shell's BUFFER. Caron never executes commands; there is intentionally no `execute` field.
public struct ApplyMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let seq: Int
    public let replaceStart: Int
    public let replaceEnd: Int
    public let insertText: String
    public let newCursor: Int
    public let keepOpen: Bool
    /// When `true` the shell runs the edited line itself (`zle accept-line`) right after applying it.
    /// Used for Enter on a completion (e.g. `cd doc` + Enter -> `cd Documents/` runs). The app still
    /// never executes anything: only the user's own shell does, on the user's Enter key.
    /// Optional so older messages without the key still decode; omitted from JSON when nil.
    public let acceptLine: Bool?

    public init(
        v: Int = ProtocolVersion.current,
        seq: Int,
        replaceStart: Int,
        replaceEnd: Int,
        insertText: String,
        newCursor: Int,
        keepOpen: Bool,
        acceptLine: Bool? = nil
    ) {
        self.v = v
        self.type = "apply"
        self.seq = seq
        self.replaceStart = replaceStart
        self.replaceEnd = replaceEnd
        self.insertText = insertText
        self.newCursor = newCursor
        self.keepOpen = keepOpen
        self.acceptLine = acceptLine
    }
}

public enum FallbackAction: String, Codable, Sendable, Equatable {
    case none
    case acceptLine
    case completeWord
    case historyUp
    case historyDown
}

public struct NoopMessage: Codable, Sendable, Equatable {
    public let v: Int
    public let type: String
    public let seq: Int
    public let fallback: FallbackAction

    public init(
        v: Int = ProtocolVersion.current,
        seq: Int,
        fallback: FallbackAction
    ) {
        self.v = v
        self.type = "noop"
        self.seq = seq
        self.fallback = fallback
    }
}

public enum AppToShellMessage: Sendable, Equatable {
    case helloAck(HelloAckMessage)
    case menuState(MenuStateMessage)
    case apply(ApplyMessage)
    case noop(NoopMessage)

    private struct Envelope: Decodable {
        let type: String
    }

    public static func decode(from data: Data) throws -> AppToShellMessage {
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(Envelope.self, from: data)
        switch envelope.type {
        case "helloAck":
            return .helloAck(try decoder.decode(HelloAckMessage.self, from: data))
        case "menuState":
            return .menuState(try decoder.decode(MenuStateMessage.self, from: data))
        case "apply":
            return .apply(try decoder.decode(ApplyMessage.self, from: data))
        case "noop":
            return .noop(try decoder.decode(NoopMessage.self, from: data))
        default:
            throw IPCProtocolError.unknownMessageType(envelope.type)
        }
    }

    public func encodeLine() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var data: Data
        switch self {
        case .helloAck(let m): data = try encoder.encode(m)
        case .menuState(let m): data = try encoder.encode(m)
        case .apply(let m): data = try encoder.encode(m)
        case .noop(let m): data = try encoder.encode(m)
        }
        data.append(0x0A) // '\n'
        return data
    }
}

public enum IPCProtocolError: Error, Sendable {
    case unknownMessageType(String)
    case frameTooLarge
    case socketPathTooLong(String)
    case insecureDirectory(String)
    case serverAlreadyRunning(String)
    case systemCallFailed(String, Int32)
    case disconnected
    case timeout
}
