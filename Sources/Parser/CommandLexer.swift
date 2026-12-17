import Foundation

/// Lexes a POSIX/Zsh command line into segments and tokens with exact 0-based Unicode scalar ranges.
public enum CommandLexer {
    public struct Segment: Sendable, Equatable {
        public let range: Range<Int>
        public let tokens: [CommandToken]
    }

    /// Extracts the active command segment containing `cursor` and lexes its tokens.
    public static func lexActiveSegment(buffer: String, cursor: Int) -> Segment {
        let scalars = Array(buffer.unicodeScalars)
        let clampedCursor = max(0, min(cursor, scalars.count))

        // Locate segment boundaries around `clampedCursor`, accounting for quotes, escapes,
        // pipelines/lists (`|`, `||`, `&&`, `;`, `&`, `\n`) and command substitution `$(...)`.
        let segmentRange = findActiveSegmentRange(scalars: scalars, cursor: clampedCursor)
        let tokens = tokenize(scalars: scalars, in: segmentRange)
        return Segment(range: segmentRange, tokens: tokens)
    }

    private static func findActiveSegmentRange(scalars: [UnicodeScalar], cursor: Int) -> Range<Int> {
        let n = scalars.count
        var segStart = 0
        var i = 0
        var quote: QuoteStyle = .none
        var subshellStack: [Int] = []

        while i < n {
            let ch = scalars[i]

            if quote == .single {
                if ch == "'" { quote = .none }
                i += 1
                continue
            }

            if quote == .double {
                if ch == "\\" && i + 1 < n {
                    i += 2
                    continue
                }
                if ch == "\"" {
                    quote = .none
                    i += 1
                    continue
                }
                if ch == "$" && i + 1 < n && scalars[i + 1] == "(" {
                    // Inside double-quoted command substitution $(...)
                    if i + 2 <= cursor {
                        subshellStack.append(segStart)
                        segStart = i + 2
                    }
                    i += 2
                    continue
                }
                i += 1
                continue
            }

            // Unquoted state
            if ch == "\\" && i + 1 < n {
                i += 2
                continue
            }
            if ch == "'" {
                quote = .single
                i += 1
                continue
            }
            if ch == "\"" {
                quote = .double
                i += 1
                continue
            }

            if ch == "$" && i + 1 < n && scalars[i + 1] == "(" {
                if i + 2 <= cursor {
                    subshellStack.append(segStart)
                    segStart = i + 2
                }
                i += 2
                continue
            }

            if ch == ")" && !subshellStack.isEmpty {
                if i >= cursor {
                    // Cursor is inside this $(...), stop segment right before `)`.
                    return segStart..<i
                } else {
                    segStart = subshellStack.removeLast()
                    i += 1
                    continue
                }
            }

            // Command separators outside quotes
            let separatorLen: Int
            if ch == "|" && i + 1 < n && scalars[i + 1] == "|" {
                separatorLen = 2
            } else if ch == "&" && i + 1 < n && scalars[i + 1] == "&" {
                separatorLen = 2
            } else if ch == "|" || ch == ";" || ch == "\n" {
                separatorLen = 1
            } else if ch == "&" {
                // Ignore redirections like `2>&1` or `&>`
                let prevIsRedir = i > 0 && (scalars[i - 1] == ">" || scalars[i - 1] == "<")
                let nextIsRedir = i + 1 < n && scalars[i + 1] == ">"
                separatorLen = (prevIsRedir || nextIsRedir) ? 0 : 1
            } else {
                separatorLen = 0
            }

            if separatorLen > 0 {
                if i >= cursor {
                    return segStart..<i
                } else {
                    segStart = i + separatorLen
                    i += separatorLen
                    continue
                }
            }

            i += 1
        }

        return segStart..<n
    }

    private static func tokenize(scalars: [UnicodeScalar], in range: Range<Int>) -> [CommandToken] {
        var tokens: [CommandToken] = []
        var i = range.lowerBound
        let end = range.upperBound

        while i < end {
            // Skip horizontal whitespace
            while i < end && (scalars[i] == " " || scalars[i] == "\t") {
                i += 1
            }
            guard i < end else { break }

            let tokenStart = i
            var rawScalars: [UnicodeScalar] = []
            var valueScalars: [UnicodeScalar] = []
            var activeQuote: QuoteStyle = .none
            var dominantQuote: QuoteStyle = .none
            var isClosed = true

            while i < end {
                let ch = scalars[i]

                if activeQuote == .none {
                    if ch == " " || ch == "\t" {
                        break
                    }
                    if ch == "\\" {
                        rawScalars.append(ch)
                        if i + 1 < end {
                            let next = scalars[i + 1]
                            rawScalars.append(next)
                            if next != "\n" {
                                valueScalars.append(next)
                            }
                            i += 2
                        } else {
                            i += 1
                        }
                        continue
                    }
                    if ch == "'" {
                        activeQuote = .single
                        if tokenStart == i {
                            dominantQuote = .single
                        } else if dominantQuote == .none {
                            dominantQuote = .single
                        }
                        isClosed = false
                        rawScalars.append(ch)
                        i += 1
                        continue
                    }
                    if ch == "\"" {
                        activeQuote = .double
                        if tokenStart == i {
                            dominantQuote = .double
                        } else if dominantQuote == .none {
                            dominantQuote = .double
                        }
                        isClosed = false
                        rawScalars.append(ch)
                        i += 1
                        continue
                    }
                    rawScalars.append(ch)
                    valueScalars.append(ch)
                    i += 1
                } else if activeQuote == .single {
                    rawScalars.append(ch)
                    if ch == "'" {
                        activeQuote = .none
                        isClosed = true
                    } else {
                        valueScalars.append(ch)
                    }
                    i += 1
                } else {
                    // Double-quoted
                    if ch == "\\" && i + 1 < end {
                        let next = scalars[i + 1]
                        rawScalars.append(ch)
                        rawScalars.append(next)
                        if next == "\"" || next == "\\" || next == "$" || next == "`" {
                            valueScalars.append(next)
                        } else if next != "\n" {
                            valueScalars.append(ch)
                            valueScalars.append(next)
                        }
                        i += 2
                        continue
                    }
                    rawScalars.append(ch)
                    if ch == "\"" {
                        activeQuote = .none
                        isClosed = true
                    } else {
                        valueScalars.append(ch)
                    }
                    i += 1
                }
            }

            let rawStr = String(String.UnicodeScalarView(rawScalars))
            let valStr = String(String.UnicodeScalarView(valueScalars))
            tokens.append(
                CommandToken(
                    raw: rawStr,
                    value: valStr,
                    range: tokenStart..<i,
                    quoteStyle: dominantQuote,
                    isClosed: activeQuote == .none ? isClosed : false
                )
            )
        }

        return tokens
    }
}
