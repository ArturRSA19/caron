import AppKit
import SwiftUI

public struct ThemeColors: Codable, Sendable, Equatable {
    public var background: String
    public var footerBackground: String
    public var selection: String
    public var selectionBorder: String
    public var primaryText: String
    public var secondaryText: String
    public var descriptionText: String
    public var border: String
    public var accent: String
    public var matchHighlight: String

    public init(
        background: String,
        footerBackground: String,
        selection: String,
        selectionBorder: String,
        primaryText: String,
        secondaryText: String,
        descriptionText: String,
        border: String,
        accent: String,
        matchHighlight: String
    ) {
        self.background = background
        self.footerBackground = footerBackground
        self.selection = selection
        self.selectionBorder = selectionBorder
        self.primaryText = primaryText
        self.secondaryText = secondaryText
        self.descriptionText = descriptionText
        self.border = border
        self.accent = accent
        self.matchHighlight = matchHighlight
    }
}

public struct ThemeTypography: Codable, Sendable, Equatable {
    public var fontFamily: String
    public var fontSize: Double
    public var secondaryFontSize: Double
    public var descriptionFontSize: Double

    public init(
        fontFamily: String = "SF Mono",
        fontSize: Double = 13,
        secondaryFontSize: Double = 12,
        descriptionFontSize: Double = 11.5
    ) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.secondaryFontSize = secondaryFontSize
        self.descriptionFontSize = descriptionFontSize
    }
}

public struct ThemeMetrics: Codable, Sendable, Equatable {
    public var cornerRadius: Double
    public var width: Double
    public var rowHeight: Double
    public var maxVisibleItems: Int
    public var opacity: Double

    public init(
        cornerRadius: Double = 10,
        width: Double = 420,
        rowHeight: Double = 28,
        maxVisibleItems: Int = 8,
        opacity: Double = 0.94
    ) {
        self.cornerRadius = cornerRadius
        self.width = width
        self.rowHeight = rowHeight
        self.maxVisibleItems = maxVisibleItems
        self.opacity = opacity
    }
}

public struct CaronTheme: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var appearance: String // "light" or "dark"
    public var blurMaterial: String // "popover", "hudWindow", "menu", "sidebar"
    public var colors: ThemeColors
    public var typography: ThemeTypography
    public var metrics: ThemeMetrics

    public init(
        id: String,
        name: String,
        appearance: String,
        blurMaterial: String = "popover",
        colors: ThemeColors,
        typography: ThemeTypography = ThemeTypography(),
        metrics: ThemeMetrics = ThemeMetrics()
    ) {
        self.id = id
        self.name = name
        self.appearance = appearance
        self.blurMaterial = blurMaterial
        self.colors = colors
        self.typography = typography
        self.metrics = metrics
    }

    public var isDark: Bool {
        appearance.lowercased() == "dark"
    }

    public var nsVisualEffectMaterial: NSVisualEffectView.Material {
        switch blurMaterial {
        case "hudWindow": return .hudWindow
        case "menu": return .menu
        case "sidebar": return .sidebar
        default: return .popover
        }
    }

    /// Resolves the theme's configured font family to a SwiftUI `Font`.
    public func monoFont(size: CGFloat) -> Font {
        let family = typography.fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        if family.isEmpty || family.caseInsensitiveCompare("SF Mono") == .orderedSame {
            return .system(size: size, design: .monospaced)
        }
        if family.caseInsensitiveCompare("SF Pro") == .orderedSame || family.caseInsensitiveCompare("System") == .orderedSame {
            return .system(size: size, design: .default)
        }
        return .custom(family, size: size)
    }
}

public extension Color {
    /// Initializes a SwiftUI `Color` from `#RRGGBB` or `#RRGGBBAA` hex strings.
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)

        let r, g, b, a: Double
        switch cleaned.count {
        case 8:
            r = Double((value & 0xFF000000) >> 24) / 255.0
            g = Double((value & 0x00FF0000) >> 16) / 255.0
            b = Double((value & 0x0000FF00) >> 8) / 255.0
            a = Double(value & 0x000000FF) / 255.0
        default:
            r = Double((value & 0xFF0000) >> 16) / 255.0
            g = Double((value & 0x00FF00) >> 8) / 255.0
            b = Double(value & 0x0000FF) / 255.0
            a = 1.0
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    /// Converts a SwiftUI `Color` into a `#RRGGBB` or `#RRGGBBAA` hex string in sRGB.
    func toHexString(includeAlpha: Bool = true) -> String {
        let nsColor = NSColor(self).usingColorSpace(.sRGB) ?? NSColor.white
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 1
        nsColor.getRed(&r, green: &g, blue: &b, alpha: &a)

        let ri = Int(round(max(0, min(1, r)) * 255))
        let gi = Int(round(max(0, min(1, g)) * 255))
        let bi = Int(round(max(0, min(1, b)) * 255))
        let ai = Int(round(max(0, min(1, a)) * 255))

        if includeAlpha && ai < 255 {
            return String(format: "#%02X%02X%02X%02X", ri, gi, bi, ai)
        }
        return String(format: "#%02X%02X%02X", ri, gi, bi)
    }
}
