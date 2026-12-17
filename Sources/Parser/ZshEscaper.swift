import Foundation

/// Escapes completion text safely for insertion into a Zsh command line buffer.
public enum ZshEscaper {
    /// Zsh metacharacters that must be backslash-escaped when unquoted.
    private static let unquotedMetacharacters: Set<UnicodeScalar> = Set(
        " '\"\\`$&;()*?~#[]<>|!={}".unicodeScalars
    )

    /// Characters that must be escaped inside double quotes in Zsh.
    private static let doubleQuotedMetacharacters: Set<UnicodeScalar> = Set(
        "\"\\$`!".unicodeScalars
    )

    /// Escapes `text` according to the active Zsh quote context.
    ///
    /// - Parameters:
    ///   - text: Logical value to insert (file path, folder, git branch, argument, etc.).
    ///   - quoteStyle: Quote context currently active at the cursor.
    ///   - preserveLeadingTilde: When `true`, a leading `~/` (home expansion typed by the user)
    ///     is kept unescaped while any `~` inside a filename or later segment is still escaped.
    /// - Returns: Safely escaped text suitable for Zsh.
    public static func escape(
        _ text: String,
        quoteStyle: QuoteStyle = .none,
        preserveLeadingTilde: Bool = false
    ) -> String {
        guard !text.isEmpty else { return "" }

        switch quoteStyle {
        case .none:
            return escapeUnquoted(text, preserveLeadingTilde: preserveLeadingTilde)
        case .double:
            return escapeDoubleQuoted(text)
        case .single:
            return escapeSingleQuoted(text)
        }
    }

    /// Formats a complete token replacement string for a suggestion, handling active quotes and
    /// trailing space while escaping all shell metacharacters.
    public static func formatInsertion(
        value: String,
        quoteStyle: QuoteStyle,
        appendSpace: Bool,
        preserveLeadingTilde: Bool = false
    ) -> String {
        switch quoteStyle {
        case .none:
            let escaped = escapeUnquoted(value, preserveLeadingTilde: preserveLeadingTilde)
            return appendSpace ? escaped + " " : escaped
        case .double:
            let escaped = escapeDoubleQuoted(value)
            if appendSpace {
                return "\"\(escaped)\" "
            } else {
                // Keep quote open when continuing a path (e.g. directory completion `"My Dir/`).
                return "\"\(escaped)"
            }
        case .single:
            let escaped = escapeSingleQuoted(value)
            if appendSpace {
                return "'\(escaped)' "
            } else {
                return "'\(escaped)"
            }
        }
    }

    private static func escapeUnquoted(_ text: String, preserveLeadingTilde: Bool) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count + 8)

        let keepLeadingTilde = preserveLeadingTilde
            && scalars.first == "~"
            && (scalars.count == 1 || scalars[1] == "/")

        for (index, scalar) in scalars.enumerated() {
            if index == 0 && keepLeadingTilde {
                out.append(scalar)
                continue
            }

            if scalar == "\n" {
                // Backslash-newline is line continuation in Zsh; use ANSI-C quoting for literal LF.
                out.append(contentsOf: "$'\\n'".unicodeScalars)
            } else if scalar == "\r" {
                out.append(contentsOf: "$'\\r'".unicodeScalars)
            } else if scalar == "\t" {
                out.append(contentsOf: "$'\\t'".unicodeScalars)
            } else if unquotedMetacharacters.contains(scalar) {
                out.append("\\")
                out.append(scalar)
            } else {
                // Preserve Unicode (accents, CJK, emoji) and safe ASCII intact.
                out.append(scalar)
            }
        }

        return String(out)
    }

    private static func escapeDoubleQuoted(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count + 4)

        for scalar in text.unicodeScalars {
            if doubleQuotedMetacharacters.contains(scalar) {
                out.append("\\")
            }
            out.append(scalar)
        }
        return String(out)
    }

    private static func escapeSingleQuoted(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count + 4)

        for scalar in text.unicodeScalars {
            if scalar == "'" {
                out.append(contentsOf: "'\\''".unicodeScalars)
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }
}
