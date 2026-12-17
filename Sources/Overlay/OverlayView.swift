import AppKit
import Darwin
import Observation
import SpecEngine
import SwiftUI
import Themes

@MainActor
@Observable
public final class OverlayViewModel {
    public var suggestions: [Suggestion] = []
    public var selectedIndex: Int = 0
    public var hasUserNavigated: Bool = false
    public var theme: CaronTheme

    public init(theme: CaronTheme) {
        self.theme = theme
    }

    public var selectedSuggestion: Suggestion? {
        guard selectedIndex >= 0 && selectedIndex < suggestions.count else { return nil }
        return suggestions[selectedIndex]
    }
}

/// IDE-style floating suggestion list rendered inside the non-activating `OverlayPanel`.
public struct OverlayView: View {
    @Bindable var viewModel: OverlayViewModel
    let onSelectRow: (Int) -> Void

    public init(viewModel: OverlayViewModel, onSelectRow: @escaping (Int) -> Void) {
        self.viewModel = viewModel
        self.onSelectRow = onSelectRow
    }

    public var body: some View {
        let theme = viewModel.theme
        let rowHeight = CGFloat(theme.metrics.rowHeight)
        let visibleCount = min(viewModel.suggestions.count, theme.metrics.maxVisibleItems)
        let listHeight = CGFloat(max(1, visibleCount)) * rowHeight + 8

        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: viewModel.suggestions.count > theme.metrics.maxVisibleItems) {
                    // Plain VStack (max ~60 rows) + identity by suggestion id only: a second `.id(index)`
                    // overrode the ForEach identity and made SwiftUI keep stale rows from the previous query.
                    VStack(spacing: 2) {
                        ForEach(Array(viewModel.suggestions.enumerated()), id: \.element.id) { index, suggestion in
                            SuggestionRowView(
                                suggestion: suggestion,
                                isSelected: index == viewModel.selectedIndex,
                                theme: theme
                            )
                            .frame(height: rowHeight)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                onSelectRow(index)
                            }
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 4)
                }
                .frame(height: listHeight)
                .onChange(of: viewModel.selectedIndex) { _, newIndex in
                    guard newIndex >= 0 && newIndex < viewModel.suggestions.count else { return }
                    proxy.scrollTo(viewModel.suggestions[newIndex].id, anchor: nil)
                }
            }

            OverlayFooterView(
                suggestion: viewModel.selectedSuggestion,
                theme: theme
            )
        }
        .frame(width: CGFloat(theme.metrics.width))
        .background(Color(hex: theme.colors.background))
        .clipShape(RoundedRectangle(cornerRadius: CGFloat(theme.metrics.cornerRadius), style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: CGFloat(theme.metrics.cornerRadius), style: .continuous)
                .strokeBorder(Color(hex: theme.colors.border), lineWidth: 1)
        )
    }
}

private struct SuggestionRowView: View {
    let suggestion: Suggestion
    let isSelected: Bool
    let theme: CaronTheme

    var body: some View {
        HStack(spacing: 8) {
            SuggestionIconView(suggestion: suggestion, theme: theme)
                .frame(width: 18, height: 18)

            HStack(spacing: 6) {
                HighlightedLabel(
                    text: suggestion.displayName,
                    matchedRanges: suggestion.matchedRanges,
                    primaryColor: Color(hex: theme.colors.primaryText),
                    highlightColor: Color(hex: theme.colors.matchHighlight),
                    fontSize: CGFloat(theme.typography.fontSize)
                )
                .lineLimit(1)

                if let expectedArgs = suggestion.expectedArgs, !expectedArgs.isEmpty {
                    Text(expectedArgs)
                        .font(.system(size: CGFloat(theme.typography.secondaryFontSize), design: .monospaced))
                        .foregroundStyle(Color(hex: theme.colors.secondaryText))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 4)

            if !suggestion.finderTags.isEmpty {
                FinderTagsView(tags: suggestion.finderTags)
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? Color(hex: theme.colors.selection) : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            isSelected ? Color(hex: theme.colors.selectionBorder) : Color.clear,
                            lineWidth: 1
                        )
                )
        )
    }
}

private struct HighlightedLabel: View {
    let text: String
    let matchedRanges: [Range<Int>]
    let primaryColor: Color
    let highlightColor: Color
    let fontSize: CGFloat

    var body: some View {
        Text(buildAttributedString())
            .font(.system(size: fontSize, design: .monospaced))
    }

    private func buildAttributedString() -> AttributedString {
        var result = AttributedString()
        let scalars = Array(text.unicodeScalars)
        var highlightMask = [Bool](repeating: false, count: scalars.count)
        for range in matchedRanges {
            let lower = max(0, range.lowerBound)
            let upper = min(scalars.count, range.upperBound)
            if lower < upper {
                for i in lower..<upper {
                    highlightMask[i] = true
                }
            }
        }

        var idx = 0
        while idx < scalars.count {
            let isHL = highlightMask[idx]
            var end = idx + 1
            while end < scalars.count && highlightMask[end] == isHL {
                end += 1
            }
            let slice = String(String.UnicodeScalarView(scalars[idx..<end]))
            var part = AttributedString(slice)
            part.foregroundColor = isHL ? highlightColor : primaryColor
            if isHL {
                part.inlinePresentationIntent = .stronglyEmphasized
            }
            result.append(part)
            idx = end
        }
        return result
    }
}

private struct SuggestionIconView: View {
    let suggestion: Suggestion
    let theme: CaronTheme

    var body: some View {
        if let fileURL = suggestion.fileURL {
            // Uses NSWorkspace.shared.icon(forFile:) to preserve custom Finder folder colors and icons.
            let nsImage = FileIconCache.shared.icon(forFile: fileURL.path)
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 16, height: 16)
        } else {
            let (symbol, color) = sfSymbolAndColor(for: suggestion.kind, accent: Color(hex: theme.colors.accent))
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 16, height: 16)
        }
    }

    private func sfSymbolAndColor(for kind: SuggestionKind, accent: Color) -> (String, Color) {
        switch kind {
        case .subcommand:
            return ("terminal.fill", accent)
        case .option:
            return ("switch.2", Color(hex: "#F59E0B"))
        case .branch:
            return ("arrow.triangle.branch", Color(hex: "#34D399"))
        case .remote:
            return ("cloud.fill", Color(hex: "#60A5FA"))
        case .commit:
            return ("number.circle.fill", Color(hex: "#A78BFA"))
        case .tag:
            return ("tag.fill", Color(hex: "#FB7185"))
        case .script:
            return ("play.rectangle.fill", Color(hex: "#F472B6"))
        case .package:
            return ("shippingbox.fill", Color(hex: "#FB923C"))
        case .folder:
            return ("folder.fill", Color(hex: "#38BDF8"))
        case .file:
            return ("doc.text.fill", Color(hex: "#94A3B8"))
        case .command:
            return ("chevron.right.square.fill", Color(hex: "#2DD4BF"))
        case .argument:
            return ("sparkle", Color(hex: "#818CF8"))
        }
    }
}

private struct FinderTagsView: View {
    let tags: [FinderTag]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(tags.prefix(3).enumerated()), id: \.offset) { _, tag in
                Circle()
                    .fill(finderColor(index: tag.colorIndex))
                    .frame(width: 7, height: 7)
                    .help(tag.name)
            }
        }
    }

    private func finderColor(index: Int) -> Color {
        switch index {
        case 1: return Color(hex: "#9CA3AF") // Gray
        case 2: return Color(hex: "#22C55E") // Green
        case 3: return Color(hex: "#A855F7") // Purple
        case 4: return Color(hex: "#3B82F6") // Blue
        case 5: return Color(hex: "#EAB308") // Yellow
        case 6: return Color(hex: "#EF4444") // Red
        case 7: return Color(hex: "#F97316") // Orange
        default: return Color(hex: "#64748B")
        }
    }
}

private struct OverlayFooterView: View {
    /// `nil` when no row is highlighted: Enter then runs the line exactly as typed.
    let suggestion: Suggestion?
    let theme: CaronTheme

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(Color(hex: theme.colors.border).opacity(0.6))
                .frame(height: 1)

            HStack(spacing: 8) {
                Text(footerText)
                    .font(.system(size: CGFloat(theme.typography.descriptionFontSize)))
                    .foregroundStyle(Color(hex: theme.colors.descriptionText))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                // Spell out the keys so the behaviour is discoverable:
                // Tab completes and keeps exploring, Enter completes and runs, Esc closes.
                HStack(spacing: 6) {
                    KeyHint(key: "⇥", label: "complete", theme: theme)
                    KeyHint(key: "↵", label: suggestion == nil ? "run as typed" : "run", theme: theme)
                    KeyHint(key: "esc", label: "close", theme: theme)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(hex: theme.colors.footerBackground))
        }
    }

    private var footerText: String {
        guard let suggestion else { return "↑↓ to pick a suggestion" }
        let base = suggestion.description ?? defaultKindLabel(suggestion.kind)
        if !suggestion.finderTags.isEmpty {
            let tagList = suggestion.finderTags.prefix(3).map(\.name).joined(separator: ", ")
            return "\(base) · \(tagList)"
        }
        return base
    }

    private func defaultKindLabel(_ kind: SuggestionKind) -> String {
        switch kind {
        case .subcommand: return "Subcommand"
        case .option: return "Option"
        case .branch: return "Git branch"
        case .remote: return "Git remote"
        case .commit: return "Commit"
        case .tag: return "Git tag"
        case .script: return "npm script"
        case .package: return "Package"
        case .folder: return "Folder"
        case .file: return "File"
        case .command: return "Command"
        case .argument: return "Argument"
        }
    }
}

private struct KeyHint: View {
    let key: String
    let label: String
    let theme: CaronTheme

    var body: some View {
        HStack(spacing: 3) {
            Text(key)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color(hex: theme.colors.border).opacity(0.28))
                )
            Text(label)
                .font(.system(size: 10.5))
        }
        .foregroundStyle(Color(hex: theme.colors.secondaryText))
    }
}

@MainActor
public final class FileIconCache {
    public static let shared = FileIconCache()

    private final class CachedIcon {
        let image: NSImage
        let cachedAt: TimeInterval
        let mtimeSec: Int

        init(image: NSImage, cachedAt: TimeInterval, mtimeSec: Int) {
            self.image = image
            self.cachedAt = cachedAt
            self.mtimeSec = mtimeSec
        }
    }

    private let cache = NSCache<NSString, CachedIcon>()
    private static let ttlSeconds: TimeInterval = 5.0

    private init() {
        cache.countLimit = 256
    }

    public func clear() {
        cache.removeAllObjects()
    }

    public func icon(forFile path: String) -> NSImage {
        let key = path as NSString
        let now = Date().timeIntervalSince1970
        let mtime = fileMTime(path)

        if let cached = cache.object(forKey: key),
           cached.mtimeSec == mtime,
           (now - cached.cachedAt) < Self.ttlSeconds
        {
            return cached.image
        }

        // Request 32x32 representation so Finder custom folder colors/icons render crisply at 2x Retina.
        let img = NSWorkspace.shared.icon(forFile: path)
        img.size = NSSize(width: 32, height: 32)
        cache.setObject(CachedIcon(image: img, cachedAt: now, mtimeSec: mtime), forKey: key)
        return img
    }

    private func fileMTime(_ path: String) -> Int {
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        return st.st_mtimespec.tv_sec
    }
}
