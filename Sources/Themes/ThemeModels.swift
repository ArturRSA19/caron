import AppKit
import SwiftUI

public struct ThemeColors: Codable, Sendable, Equatable {
    public let background: String
    public let footerBackground: String
    public let selection: String
    public let selectionBorder: String
    public let primaryText: String
    public let secondaryText: String
    public let descriptionText: String
    public let border: String
    public let accent: String
    public let matchHighlight: String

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
    public let fontFamily: String
    public let fontSize: Double
    public let secondaryFontSize: Double
    public let descriptionFontSize: Double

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
    public let cornerRadius: Double
    public let width: Double
    public let rowHeight: Double
    public let maxVisibleItems: Int
    public let opacity: Double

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
    public let id: String
    public let name: String
    public let appearance: String // "light" or "dark"
    public let blurMaterial: String // "popover", "hudWindow", "menu", "sidebar"
    public let colors: ThemeColors
    public let typography: ThemeTypography
    public let metrics: ThemeMetrics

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
}
