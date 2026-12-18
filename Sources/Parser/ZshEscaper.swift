import Foundation

/// Backward-compatible wrapper around `ShellEscaper` for Zsh escaping.
public enum ZshEscaper {
    public static func escape(
        _ text: String,
        quoteStyle: QuoteStyle = .none,
        preserveLeadingTilde: Bool = false
    ) -> String {
        ShellEscaper.escape(
            text,
            shell: .zsh,
            quoteStyle: quoteStyle,
            preserveLeadingTilde: preserveLeadingTilde
        )
    }

    public static func formatInsertion(
        value: String,
        quoteStyle: QuoteStyle,
        appendSpace: Bool,
        preserveLeadingTilde: Bool = false
    ) -> String {
        ShellEscaper.formatInsertion(
            value: value,
            shell: .zsh,
            quoteStyle: quoteStyle,
            appendSpace: appendSpace,
            preserveLeadingTilde: preserveLeadingTilde
        )
    }
}
