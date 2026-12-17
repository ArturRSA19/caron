import Foundation

public enum QuoteStyle: String, Sendable, Equatable {
    case none
    case single
    case double
}

public struct CommandToken: Sendable, Equatable {
    /// Exact raw slice from the original buffer.
    public let raw: String
    /// Unquoted, unescaped logical value of the token.
    public let value: String
    /// 0-based Unicode scalar index range in the full buffer.
    public let range: Range<Int>
    /// Quote style wrapping (or currently open on) this token.
    public let quoteStyle: QuoteStyle
    /// Whether the opening quote has been closed before the end of the token.
    public let isClosed: Bool

    public init(
        raw: String,
        value: String,
        range: Range<Int>,
        quoteStyle: QuoteStyle,
        isClosed: Bool
    ) {
        self.raw = raw
        self.value = value
        self.range = range
        self.quoteStyle = quoteStyle
        self.isClosed = isClosed
    }
}

public struct OptionValueContext: Sendable, Equatable {
    /// Option name before `=` (e.g. `"--message"`).
    public let option: String
    /// Prefix typed after `=`.
    public let valuePrefix: String
    /// 0-based Unicode scalar index where the value starts (right after `=`).
    public let valueStart: Int

    public init(option: String, valuePrefix: String, valueStart: Int) {
        self.option = option
        self.valuePrefix = valuePrefix
        self.valueStart = valueStart
    }
}

public struct ParsedCommand: Sendable, Equatable {
    /// Original shell buffer.
    public let rawBuffer: String
    /// Clamped 0-based Unicode scalar cursor position.
    public let cursor: Int
    /// True when the entire buffer is empty or whitespace-only (menu must never open).
    public let isBufferEmpty: Bool
    /// True when the active command segment (e.g. after `|`, `&&`, `;`) has no command yet.
    public let isActiveSegmentEmpty: Bool
    /// Leading command name in the active segment (skipping leading `VAR=val` assignments and wrappers).
    public let command: String?
    /// Index in `tokens` of `command` (nil when no command name is present).
    public let commandTokenIndex: Int?
    /// All tokens belonging to the active pipeline/list segment.
    public let tokens: [CommandToken]
    /// Index of the token being edited at the cursor (`tokens.count` when cursor follows whitespace).
    public let activeTokenIndex: Int
    /// Unquoted prefix of the active token up to the cursor.
    public let currentWord: String
    /// Raw prefix of the active token up to the cursor.
    public let currentRawPrefix: String
    /// Quote context active at the cursor.
    public let currentQuoteStyle: QuoteStyle
    /// Whether the active token's quote is already closed.
    public let isCurrentQuoteClosed: Bool
    /// 0-based Unicode scalar range in `rawBuffer` to replace when accepting a suggestion.
    public let replacementRange: Range<Int>
    /// True while the user is still typing the command name itself.
    public let isCompletingCommandName: Bool
    /// True if `--` appeared before the active token.
    public let hasDoubleDashSeparator: Bool
    /// Logical token values starting from `command` up to (not including) the active token.
    public let tokensBeforeCursor: [String]
    /// Non-nil when typing `--flag=value`.
    public let activeOptionValue: OptionValueContext?

    public init(
        rawBuffer: String,
        cursor: Int,
        isBufferEmpty: Bool,
        isActiveSegmentEmpty: Bool,
        command: String?,
        commandTokenIndex: Int?,
        tokens: [CommandToken],
        activeTokenIndex: Int,
        currentWord: String,
        currentRawPrefix: String,
        currentQuoteStyle: QuoteStyle,
        isCurrentQuoteClosed: Bool,
        replacementRange: Range<Int>,
        isCompletingCommandName: Bool,
        hasDoubleDashSeparator: Bool,
        tokensBeforeCursor: [String],
        activeOptionValue: OptionValueContext?
    ) {
        self.rawBuffer = rawBuffer
        self.cursor = cursor
        self.isBufferEmpty = isBufferEmpty
        self.isActiveSegmentEmpty = isActiveSegmentEmpty
        self.command = command
        self.commandTokenIndex = commandTokenIndex
        self.tokens = tokens
        self.activeTokenIndex = activeTokenIndex
        self.currentWord = currentWord
        self.currentRawPrefix = currentRawPrefix
        self.currentQuoteStyle = currentQuoteStyle
        self.isCurrentQuoteClosed = isCurrentQuoteClosed
        self.replacementRange = replacementRange
        self.isCompletingCommandName = isCompletingCommandName
        self.hasDoubleDashSeparator = hasDoubleDashSeparator
        self.tokensBeforeCursor = tokensBeforeCursor
        self.activeOptionValue = activeOptionValue
    }
}
