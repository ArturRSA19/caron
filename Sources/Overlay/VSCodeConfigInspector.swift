import AppKit
import Foundation

/// Read-only, 100% local inspection of VS Code's `settings.json` to detect configuration
/// conflicts with Caron (such as VS Code's built-in `terminal.integrated.suggest.enabled`).
public struct VSCodeConfigReport: Sendable, Equatable {
    public let settingsFileExists: Bool
    /// In VS Code 1.151+, `terminal.integrated.suggest.enabled` defaults to `true`.
    public let terminalSuggestEnabled: Bool
    /// `"auto"`, `"on"`, or `"off"` (defaults to `"auto"`).
    public let accessibilitySupport: String
    public let sendKeybindingsToShell: Bool

    public var hasDoublePopupConflict: Bool { terminalSuggestEnabled }
    public var recommendsAccessibilityOff: Bool { accessibilitySupport.lowercased() != "off" }

    public static let recommendedSettingsSnippet = """
    "terminal.integrated.suggest.enabled": false,
    "editor.accessibilitySupport": "off"
    """

    public init(
        settingsFileExists: Bool,
        terminalSuggestEnabled: Bool,
        accessibilitySupport: String,
        sendKeybindingsToShell: Bool
    ) {
        self.settingsFileExists = settingsFileExists
        self.terminalSuggestEnabled = terminalSuggestEnabled
        self.accessibilitySupport = accessibilitySupport
        self.sendKeybindingsToShell = sendKeybindingsToShell
    }
}

public enum VSCodeConfigInspector {
    public static func defaultSettingsURL(
        homeURL: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeURL.appendingPathComponent("Library/Application Support/Code/User/settings.json")
    }

    public static func inspect(settingsURL: URL = defaultSettingsURL()) -> VSCodeConfigReport {
        guard FileManager.default.fileExists(atPath: settingsURL.path),
              let raw = try? String(contentsOf: settingsURL, encoding: .utf8)
        else {
            return VSCodeConfigReport(
                settingsFileExists: false,
                terminalSuggestEnabled: true,
                accessibilitySupport: "auto",
                sendKeybindingsToShell: false
            )
        }
        return parse(jsonc: raw, fileExists: true)
    }

    /// Parses VS Code JSONC (`//` comments, `/* */` comments, trailing commas) cleanly without external deps.
    public static func parse(jsonc: String, fileExists: Bool = true) -> VSCodeConfigReport {
        let stripped = stripJSONC(jsonc)
        guard let data = stripped.data(using: .utf8),
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            return VSCodeConfigReport(
                settingsFileExists: fileExists,
                terminalSuggestEnabled: true,
                accessibilitySupport: "auto",
                sendKeybindingsToShell: false
            )
        }

        let suggestEnabled = (dict["terminal.integrated.suggest.enabled"] as? Bool) ?? true
        let accessibility = (dict["editor.accessibilitySupport"] as? String) ?? "auto"
        let sendKeys = (dict["terminal.integrated.sendKeybindingsToShell"] as? Bool) ?? false

        return VSCodeConfigReport(
            settingsFileExists: fileExists,
            terminalSuggestEnabled: suggestEnabled,
            accessibilitySupport: accessibility,
            sendKeybindingsToShell: sendKeys
        )
    }

    /// Removes `//` and `/* ... */` comments and trailing commas before `}` or `]` outside quoted strings.
    public static func stripJSONC(_ input: String) -> String {
        let chars = Array(input)
        let n = chars.count
        var out: [Character] = []
        out.reserveCapacity(n)

        var i = 0
        var inString = false
        var escaped = false

        while i < n {
            let c = chars[i]
            if inString {
                out.append(c)
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    inString = false
                }
                i += 1
                continue
            }

            if c == "\"" {
                inString = true
                out.append(c)
                i += 1
                continue
            }

            if c == "/" && i + 1 < n {
                if chars[i + 1] == "/" {
                    i += 2
                    while i < n && chars[i] != "\n" { i += 1 }
                    continue
                }
                if chars[i + 1] == "*" {
                    i += 2
                    while i + 1 < n && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                    i = min(n, i + 2)
                    continue
                }
            }

            out.append(c)
            i += 1
        }

        // Second pass: drop trailing commas before `}` or `]` outside strings.
        let pass1 = out
        var finalOut: [Character] = []
        finalOut.reserveCapacity(pass1.count)
        inString = false
        escaped = false
        var j = 0
        while j < pass1.count {
            let c = pass1[j]
            if inString {
                finalOut.append(c)
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    inString = false
                }
                j += 1
                continue
            }
            if c == "\"" {
                inString = true
                finalOut.append(c)
                j += 1
                continue
            }
            if c == "," {
                var k = j + 1
                while k < pass1.count && (pass1[k] == " " || pass1[k] == "\t" || pass1[k] == "\n" || pass1[k] == "\r") {
                    k += 1
                }
                if k < pass1.count && (pass1[k] == "}" || pass1[k] == "]") {
                    j += 1
                    continue
                }
            }
            finalOut.append(c)
            j += 1
        }

        return String(finalOut)
    }
}
