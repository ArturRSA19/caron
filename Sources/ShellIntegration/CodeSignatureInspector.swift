import Foundation
import Security

/// High-level code signature classification without exposing personal certificate emails/names.
public enum CodeSignatureKind: String, Codable, Sendable, Equatable {
    case developerID = "Developer ID Application"
    case appleDevelopment = "Apple Development"
    case adhoc = "Ad-hoc"
    case custom = "Self-signed / Custom"
    case unsigned = "Unsigned"
    case invalid = "Invalid"
}

/// Sanitized code-signing inspection result reusable by both the Setup Assistant and `caron doctor`.
public struct CodeSignatureReport: Codable, Sendable, Equatable {
    public let kind: CodeSignatureKind
    public let isValid: Bool
    /// Short lowercase hex CDHash (no PII), used to detect stale Accessibility entries after rebuilds.
    public let cdHashHex: String?
    public let summary: String

    public init(kind: CodeSignatureKind, isValid: Bool, cdHashHex: String?, summary: String) {
        self.kind = kind
        self.isValid = isValid
        self.cdHashHex = cdHashHex
        self.summary = summary
    }
}

/// Inspects macOS code signatures via `Security.framework` without shelling out or leaking PII.
public enum CodeSignatureInspector {
    /// Inspects the running process's main bundle (or executable if running outside `.app`).
    public static func inspectCurrentBundle() -> CodeSignatureReport {
        let targetURL = Bundle.main.bundleURL
        return inspect(url: targetURL)
    }

    /// Inspects any `.app` bundle or Mach-O binary on disk.
    public static func inspect(url: URL) -> CodeSignatureReport {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            return CodeSignatureReport(
                kind: .unsigned,
                isValid: false,
                cdHashHex: nil,
                summary: "Could not read code signature (status \(createStatus))"
            )
        }

        var infoCF: CFDictionary?
        let infoFlags = SecCSFlags(rawValue: kSecCSSigningInformation)
        let infoStatus = SecCodeCopySigningInformation(staticCode, infoFlags, &infoCF)
        guard infoStatus == errSecSuccess, let info = infoCF as? [String: Any] else {
            return CodeSignatureReport(
                kind: .unsigned,
                isValid: false,
                cdHashHex: nil,
                summary: "Unsigned binary"
            )
        }

        let cdHashHex: String? = (info[kSecCodeInfoUnique as String] as? Data).map { data in
            data.map { String(format: "%02x", $0) }.joined()
        }

        let flagsRaw = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let isAdhoc = (flagsRaw & SecCodeSignatureFlags.adhoc.rawValue) != 0

        let validityStatus = SecStaticCodeCheckValidity(staticCode, [], nil)
        let isValid = (validityStatus == errSecSuccess)

        if cdHashHex == nil && !isValid {
            return CodeSignatureReport(
                kind: .unsigned,
                isValid: false,
                cdHashHex: nil,
                summary: "Unsigned binary"
            )
        }

        if isAdhoc {
            return CodeSignatureReport(
                kind: .adhoc,
                isValid: isValid,
                cdHashHex: cdHashHex,
                summary: isValid ? "Valid ad-hoc signature" : "Invalid ad-hoc signature (status \(validityStatus))"
            )
        }

        // Classify signing certificate type without recording personal name/email strings.
        var kind: CodeSignatureKind = .custom
        if let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate],
           let leaf = certs.first,
           let subject = SecCertificateCopySubjectSummary(leaf) as String?
        {
            if subject.hasPrefix("Developer ID Application") {
                kind = .developerID
            } else if subject.hasPrefix("Apple Development") || subject.hasPrefix("Mac Developer") {
                kind = .appleDevelopment
            }
        }

        if !isValid {
            return CodeSignatureReport(
                kind: .invalid,
                isValid: false,
                cdHashHex: cdHashHex,
                summary: "\(kind.rawValue) signature failed verification (status \(validityStatus))"
            )
        }

        return CodeSignatureReport(
            kind: kind,
            isValid: true,
            cdHashHex: cdHashHex,
            summary: "Valid \(kind.rawValue) signature"
        )
    }
}
