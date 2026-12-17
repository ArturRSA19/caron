import Foundation

/// Local-only frecency store tracking how often the user selects suggestions per command context.
/// Privacy: stores only command/subcommand/option identifiers, never arbitrary arguments or secrets.
public final class FrecencyStore: @unchecked Sendable {
    public struct Entry: Codable, Sendable {
        public var count: Int
        public var lastUsed: TimeInterval
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let fileURL: URL?

    private static let sensitiveMarkers: [String] = [
        "pass", "secret", "token", "key", "auth", "cred", "bearer", "cookie", "pwd",
    ]

    public init(fileURL: URL? = FrecencyStore.defaultStoreURL()) {
        self.fileURL = fileURL
        if let fileURL,
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
        {
            self.entries = decoded
        }
    }

    public static func defaultStoreURL() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent("Caron/frecency.json")
    }

    public func record(command: String, suggestion: Suggestion) {
        // Privacy guard: only learn structured items (subcommands, options, scripts, commands, branches).
        guard [.subcommand, .option, .script, .command, .branch, .remote].contains(suggestion.kind) else {
            return
        }
        let lowered = suggestion.displayName.lowercased()
        for marker in Self.sensitiveMarkers where lowered.contains(marker) {
            return
        }

        let key = "\(command)::\(suggestion.kind.rawValue)::\(suggestion.displayName)"
        let now = Date().timeIntervalSince1970

        lock.lock()
        var entry = entries[key] ?? Entry(count: 0, lastUsed: now)
        entry.count += 1
        entry.lastUsed = now
        entries[key] = entry
        let snapshot = entries
        lock.unlock()

        persist(snapshot)
    }

    public func bonus(command: String, suggestion: Suggestion, now: TimeInterval = Date().timeIntervalSince1970) -> Double {
        let key = "\(command)::\(suggestion.kind.rawValue)::\(suggestion.displayName)"
        lock.lock()
        let entry = entries[key]
        lock.unlock()

        guard let entry else { return 0 }
        let ageHours = max(0, (now - entry.lastUsed) / 3600.0)
        let recencyMultiplier: Double
        if ageHours < 4 {
            recencyMultiplier = 4.0
        } else if ageHours < 24 {
            recencyMultiplier = 2.5
        } else if ageHours < 168 {
            recencyMultiplier = 1.5
        } else {
            recencyMultiplier = 0.8
        }
        return min(150.0, log2(Double(entry.count) + 1.0) * 25.0 * recencyMultiplier)
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
        if let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private func persist(_ snapshot: [String: Entry]) {
        guard let fileURL else { return }
        DispatchQueue.global(qos: .utility).async {
            do {
                let dir = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(snapshot)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                // Non-fatal: frecency is best-effort.
            }
        }
    }
}

/// Ranks suggestions by prefix match, fuzzy match, spec priority, and local usage frequency.
public enum SuggestionRanker {
    public struct MatchResult: Sendable {
        public let score: Double
        public let matchedRanges: [Range<Int>]
    }

    /// Curated relevance priorities for common `git` subcommands so `git ` surfaces everyday commands
    /// (status, commit, push, pull, checkout, add...) ahead of rarely used short names like `mv`/`rm`.
    public static let gitSubcommandPriorities: [String: Double] = [
        "status": 96,
        "commit": 95,
        "push": 94,
        "pull": 93,
        "checkout": 92,
        "add": 91,
        "diff": 90,
        "branch": 89,
        "log": 88,
        "switch": 87,
        "stash": 86,
        "merge": 85,
        "rebase": 84,
        "fetch": 83,
        "clone": 82,
        "restore": 81,
        "reset": 80,
        "tag": 79,
        "cherry-pick": 78,
        "show": 77,
        "remote": 76,
        "init": 75,
        "worktree": 74,
        "revert": 73,
        "bisect": 72,
        "clean": 71,
        "grep": 68,
        "blame": 67,
        "config": 66,
        "submodule": 65,
        "rm": 56,
        "mv": 55,
    ]

    public static func rank(
        suggestions: [Suggestion],
        query: String,
        command: String,
        frecency: FrecencyStore? = nil,
        limit: Int = 50
    ) -> [Suggestion] {
        let trimmedQuery = query
        let effectiveQueryIsEmpty: Bool
        if trimmedQuery.isEmpty {
            effectiveQueryIsEmpty = true
        } else if trimmedQuery.hasSuffix("/") {
            effectiveQueryIsEmpty = suggestions.allSatisfy { $0.kind == .file || $0.kind == .folder }
        } else {
            effectiveQueryIsEmpty = false
        }

        var ranked: [Suggestion] = []
        ranked.reserveCapacity(suggestions.count)

        for var item in suggestions {
            // Hidden suggestions only surface when the user begins typing them.
            if item.isHidden && trimmedQuery.isEmpty {
                continue
            }

            let effectiveBasePriority: Double
            if command == "git",
               item.kind == .subcommand,
               let curated = gitSubcommandPriorities[item.displayName]
            {
                effectiveBasePriority = max(item.basePriority, curated)
            } else {
                effectiveBasePriority = item.basePriority
            }

            let freqBonus = frecency?.bonus(command: command, suggestion: item) ?? 0

            if trimmedQuery.isEmpty {
                item.matchedRanges = []
                item.score = effectiveBasePriority * 2.0 + freqBonus
                ranked.append(item)
                continue
            }

            // For filesystem paths, match primarily against the final path component when query contains `/`.
            let effectiveQuery: String
            let target: String
            if (item.kind == .file || item.kind == .folder), let slash = trimmedQuery.lastIndex(of: "/") {
                effectiveQuery = String(trimmedQuery[trimmedQuery.index(after: slash)...])
                target = item.displayName
            } else {
                effectiveQuery = trimmedQuery
                target = item.displayName
            }

            if effectiveQuery.isEmpty {
                item.matchedRanges = []
                item.score = effectiveBasePriority * 2.0 + freqBonus
                ranked.append(item)
                continue
            }

            guard let match = matchScore(query: effectiveQuery, target: target) else {
                continue
            }

            item.matchedRanges = match.matchedRanges
            item.score = match.score + effectiveBasePriority + freqBonus
            ranked.append(item)
        }

        // Deduplicate by (displayName, kind) keeping the highest-scored candidate.
        var bestByKey: [String: Suggestion] = [:]
        for item in ranked {
            let key = "\(item.kind.rawValue)::\(item.displayName)"
            if let existing = bestByKey[key] {
                if item.score > existing.score {
                    bestByKey[key] = item
                }
            } else {
                bestByKey[key] = item
            }
        }

        let sorted = bestByKey.values.sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            // When nothing has been typed yet (e.g. `cd `, `ls `, `cd Documents/`, `git `),
            // preserve pure priority + alphabetical order instead of sorting shorter names first.
            if !effectiveQueryIsEmpty && lhs.displayName.count != rhs.displayName.count {
                return lhs.displayName.count < rhs.displayName.count
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }

        return Array(sorted.prefix(limit))
    }

    /// Computes prefix + fuzzy subsequence match score and highlight ranges in Unicode scalar indices.
    public static func matchScore(query: String, target: String) -> MatchResult? {
        let qOrig = Array(query.unicodeScalars)
        let tOrig = Array(target.unicodeScalars)
        guard !qOrig.isEmpty, qOrig.count <= tOrig.count else { return nil }

        let qLower = Array(query.lowercased().unicodeScalars)
        let tLower = Array(target.lowercased().unicodeScalars)
        guard qLower.count == qOrig.count, tLower.count == tOrig.count else {
            // Fallback for rare Unicode case-folding length expansion.
            let targetLow = target.lowercased()
            let queryLow = query.lowercased()
            if targetLow == queryLow {
                return MatchResult(score: 1000, matchedRanges: [0..<tOrig.count])
            }
            if targetLow.hasPrefix(queryLow) {
                return MatchResult(score: 600, matchedRanges: [0..<min(qOrig.count, tOrig.count)])
            }
            if targetLow.contains(queryLow) {
                return MatchResult(score: 300, matchedRanges: [])
            }
            return nil
        }

        // 1. Exact match
        if qLower == tLower {
            let caseBonus: Double = (qOrig == tOrig) ? 40 : 0
            return MatchResult(score: 1000 + caseBonus, matchedRanges: [0..<tOrig.count])
        }

        // 2. Prefix match (highest practical priority for terminal autocomplete)
        if tLower.starts(with: qLower) {
            let caseBonus: Double = tOrig.starts(with: qOrig) ? 25 : 0
            let compactness = max(0, 60.0 - Double(tOrig.count - qOrig.count) * 1.5)
            return MatchResult(
                score: 650 + caseBonus + compactness,
                matchedRanges: [0..<qOrig.count]
            )
        }

        // 3. Fuzzy subsequence match with word-boundary & consecutive-character bonuses
        var qi = 0
        var matchedIndices: [Int] = []
        matchedIndices.reserveCapacity(qLower.count)

        for ti in 0..<tLower.count {
            if tLower[ti] == qLower[qi] {
                matchedIndices.append(ti)
                qi += 1
                if qi == qLower.count { break }
            }
        }
        guard qi == qLower.count else { return nil }

        var score: Double = 220
        var consecutiveRun = 0
        for (idx, pos) in matchedIndices.enumerated() {
            // Consecutive match bonus
            if idx > 0 && pos == matchedIndices[idx - 1] + 1 {
                consecutiveRun += 1
                score += 24 + Double(consecutiveRun) * 6
            } else {
                consecutiveRun = 0
            }

            // Boundary bonus (start of string, after separator `- _ / . :`, or camelCase bump)
            if pos == 0 {
                score += 40
            } else {
                let prev = tOrig[pos - 1]
                let cur = tOrig[pos]
                if prev == "-" || prev == "_" || prev == "/" || prev == "." || prev == ":" || prev == " " {
                    score += 32
                } else if CharacterSet.lowercaseLetters.contains(prev) && CharacterSet.uppercaseLetters.contains(cur) {
                    score += 28
                }
            }

            // Case match bonus
            if tOrig[pos] == qOrig[idx] {
                score += 4
            }
        }

        // Penalize long gaps and extra trailing characters
        let span = (matchedIndices.last ?? 0) - (matchedIndices.first ?? 0) + 1
        score -= Double(span - qLower.count) * 4.0
        score -= Double(matchedIndices.first ?? 0) * 3.0
        score -= Double(tLower.count - qLower.count) * 0.8

        // Merge adjacent indices into ranges
        var ranges: [Range<Int>] = []
        for pos in matchedIndices {
            if let last = ranges.last, last.upperBound == pos {
                ranges[ranges.count - 1] = last.lowerBound..<(pos + 1)
            } else {
                ranges.append(pos..<(pos + 1))
            }
        }

        return MatchResult(score: max(10, score), matchedRanges: ranges)
    }
}
