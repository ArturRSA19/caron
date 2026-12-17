import Foundation

public enum SuggestionKind: String, Codable, Sendable, Equatable {
    case subcommand
    case option
    case argument
    case branch
    case remote
    case commit
    case tag
    case file
    case folder
    case script
    case package
    case command
}

/// Finder tag attached to a local file or folder.
public struct FinderTag: Codable, Sendable, Equatable, Hashable {
    /// Human-readable tag name (e.g., "Work", "Red").
    public let name: String
    /// macOS Finder color index (0 = none, 1 = gray, 2 = green, 3 = purple, 4 = blue, 5 = yellow, 6 = red, 7 = orange).
    public let colorIndex: Int

    public init(name: String, colorIndex: Int) {
        self.name = name
        self.colorIndex = colorIndex
    }
}

public struct Suggestion: Sendable, Equatable, Identifiable {
    public let id: String
    /// Text shown in the primary column of the overlay.
    public let displayName: String
    /// Logical value to escape and insert into the shell buffer.
    public let insertValue: String
    /// Optional secondary hint showing expected arguments (e.g. `[remote] [branch]`).
    public let expectedArgs: String?
    /// Short description displayed in the overlay footer when selected.
    public let description: String?
    /// Semantic kind used to pick native SF Symbols and accent colors.
    public let kind: SuggestionKind
    /// Local file URL when representing a filesystem entry (enables `NSWorkspace.shared.icon(forFile:)`).
    public let fileURL: URL?
    /// Finder color tags for local filesystem entries.
    public let finderTags: [FinderTag]
    /// Priority from the completion spec (0...100, default 50).
    public let basePriority: Double
    /// Whether accepting this suggestion appends a trailing space.
    public let appendSpace: Bool
    /// Whether the popup should stay open immediately after inserting (e.g. directory ending with `/`).
    public let keepMenuOpenAfterInsert: Bool
    /// When true, the suggestion is only surfaced if the user explicitly started typing its prefix.
    public let isHidden: Bool
    /// When true, a leading `~/` is preserved unescaped for Zsh home expansion.
    public let preserveLeadingTilde: Bool
    /// When true, `insertValue` is a pre-formatted option prefix or composite insertion (e.g., `--flag=`).
    public let isRawInsertValue: Bool
    /// Highlighted scalar index ranges inside `displayName` for fuzzy/prefix matches.
    public var matchedRanges: [Range<Int>]
    /// Final computed ranking score.
    public var score: Double

    public init(
        id: String? = nil,
        displayName: String,
        insertValue: String? = nil,
        expectedArgs: String? = nil,
        description: String? = nil,
        kind: SuggestionKind,
        fileURL: URL? = nil,
        finderTags: [FinderTag] = [],
        basePriority: Double = 50,
        appendSpace: Bool = true,
        keepMenuOpenAfterInsert: Bool = false,
        isHidden: Bool = false,
        preserveLeadingTilde: Bool = false,
        isRawInsertValue: Bool = false,
        matchedRanges: [Range<Int>] = [],
        score: Double = 0
    ) {
        self.displayName = displayName
        self.insertValue = insertValue ?? displayName
        self.id = id ?? "\(kind.rawValue):\(self.insertValue):\(displayName)"
        self.expectedArgs = expectedArgs
        self.description = description
        self.kind = kind
        self.fileURL = fileURL
        self.finderTags = finderTags
        self.basePriority = basePriority
        self.appendSpace = appendSpace
        self.keepMenuOpenAfterInsert = keepMenuOpenAfterInsert
        self.isHidden = isHidden
        self.preserveLeadingTilde = preserveLeadingTilde
        self.isRawInsertValue = isRawInsertValue
        self.matchedRanges = matchedRanges
        self.score = score
    }
}
