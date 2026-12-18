import Foundation

/// Supported interactive shell families with distinct quoting/escaping grammars.
public enum ShellKind: String, Codable, Sendable, Equatable, CaseIterable {
    case zsh
    case bash
    case fish

    public init(shellName: String?) {
        switch shellName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "bash":
            self = .bash
        case "fish":
            self = .fish
        default:
            self = .zsh
        }
    }
}

/// Escapes completion text safely for insertion into Zsh, Bash, or Fish command-line buffers.
///
/// Notable grammar differences:
/// - **Zsh & Bash (POSIX-like):** single quotes cannot contain `\'` (must use `'\''`); double quotes
///   escape `"`, `\`, `$`, `` ` ``, `!`; unquoted LF/CR/TAB use ANSI-C `$'\n'` / `$'\r'` / `$'\t'`.
/// - **Fish:** inside single quotes, `\` escapes `'` and `\` (`\'`, `\\`); inside double quotes,
///   ONLY `"`, `\`, and `$` are escaped (`` ` `` and `!` are literal in Fish!); unquoted LF/CR/TAB
///   use Fish's native `\n`, `\r`, `\t` escapes, and Fish-specific metacharacters (`%`, `,`, `^`)
///   are escaped outside quotes.
public enum ShellEscaper {
    private static let posixUnquotedMetacharacters: Set<UnicodeScalar> = Set(
        " '\"\\`$&;()*?~#[]<>|!={}".unicodeScalars
    )

    private static let posixDoubleQuotedMetacharacters: Set<UnicodeScalar> = Set(
        "\"\\$`!".unicodeScalars
    )

    private static let fishUnquotedMetacharacters: Set<UnicodeScalar> = Set(
        " '\"\\$&;()*?~#[]<>|{}%,^".unicodeScalars
    )

    private static let fishDoubleQuotedMetacharacters: Set<UnicodeScalar> = Set(
        "\"\\$".unicodeScalars
    )

    /// Escapes `text` according to `shell` and the active `quoteStyle` at the cursor.
    public static func escape(
        _ text: String,
        shell: ShellKind = .zsh,
        quoteStyle: QuoteStyle = .none,
        preserveLeadingTilde: Bool = false
    ) -> String {
        guard !text.isEmpty else { return "" }

        switch shell {
        case .zsh, .bash:
            switch quoteStyle {
            case .none:
                return escapePOSIXUnquoted(text, preserveLeadingTilde: preserveLeadingTilde)
            case .double:
                return escapeDoubleQuoted(text, metacharacters: posixDoubleQuotedMetacharacters)
            case .single:
                return escapePOSIXSingleQuoted(text)
            }
        case .fish:
            switch quoteStyle {
            case .none:
                return escapeFishUnquoted(text, preserveLeadingTilde: preserveLeadingTilde)
            case .double:
                return escapeDoubleQuoted(text, metacharacters: fishDoubleQuotedMetacharacters)
            case .single:
                return escapeFishSingleQuoted(text)
            }
        }
    }

    /// Formats a complete token replacement string for a suggestion, handling active quotes,
    /// shell-specific escaping, and trailing space.
    public static func formatInsertion(
        value: String,
        shell: ShellKind = .zsh,
        quoteStyle: QuoteStyle,
        appendSpace: Bool,
        preserveLeadingTilde: Bool = false
    ) -> String {
        switch quoteStyle {
        case .none:
            let escaped = escape(
                value,
                shell: shell,
                quoteStyle: .none,
                preserveLeadingTilde: preserveLeadingTilde
            )
            return appendSpace ? escaped + " " : escaped
        case .double:
            let escaped = escape(value, shell: shell, quoteStyle: .double)
            return appendSpace ? "\"\(escaped)\" " : "\"\(escaped)"
        case .single:
            let escaped = escape(value, shell: shell, quoteStyle: .single)
            return appendSpace ? "'\(escaped)' " : "'\(escaped)"
        }
    }

    // MARK: - POSIX (Zsh & Bash)

    private static func escapePOSIXUnquoted(_ text: String, preserveLeadingTilde: Bool) -> String {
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
                out.append(contentsOf: "$'\\n'".unicodeScalars)
            } else if scalar == "\r" {
                out.append(contentsOf: "$'\\r'".unicodeScalars)
            } else if scalar == "\t" {
                out.append(contentsOf: "$'\\t'".unicodeScalars)
            } else if posixUnquotedMetacharacters.contains(scalar) {
                out.append("\\")
                out.append(scalar)
            } else {
                out.append(scalar)
            }
        }

        return String(out)
    }

    private static func escapePOSIXSingleQuoted(_ text: String) -> String {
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

    // MARK: - Fish

    private static func escapeFishUnquoted(_ text: String, preserveLeadingTilde: Bool) -> String {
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
                out.append(contentsOf: "\\n".unicodeScalars)
            } else if scalar == "\r" {
                out.append(contentsOf: "\\r".unicodeScalars)
            } else if scalar == "\t" {
                out.append(contentsOf: "\\t".unicodeScalars)
            } else if fishUnquotedMetacharacters.contains(scalar) {
                out.append("\\")
                out.append(scalar)
            } else {
                out.append(scalar)
            }
        }

        return String(out)
    }

    private static func escapeFishSingleQuoted(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count + 4)

        for scalar in text.unicodeScalars {
            if scalar == "'" || scalar == "\\" {
                out.append("\\")
            }
            out.append(scalar)
        }
        return String(out)
    }

    // MARK: - Shared

    private static func escapeDoubleQuoted(
        _ text: String,
        metacharacters: Set<UnicodeScalar>
    ) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count + 4)

        for scalar in text.unicodeScalars {
            if metacharacters.contains(scalar) {
                out.append("\\")
            }
            out.append(scalar)
        }
        return String(out)
    }
}
