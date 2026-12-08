import AppKit
import SwiftUI
import TouchCore

enum SearchResultHighlighting {
    static func matchedRanges(in result: SearchResult, query: String) -> [Range<String.Index>] {
        let title = result.title
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, !trimmedQuery.isEmpty else { return [] }

        if let range = title.range(
            of: trimmedQuery,
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        ) {
            return [range]
        }

        let needle = normalized(trimmedQuery)
        var needleIndex = needle.startIndex
        var ranges: [Range<String.Index>] = []
        var titleIndex = title.startIndex
        while titleIndex < title.endIndex, needleIndex < needle.endIndex {
            let nextTitleIndex = title.index(after: titleIndex)
            let character = normalized(String(title[titleIndex..<nextTitleIndex]))
            if character.contains(needle[needleIndex]) {
                ranges.append(titleIndex..<nextTitleIndex)
                needle.formIndex(after: &needleIndex)
            }
            titleIndex = nextTitleIndex
        }
        if needleIndex == needle.endIndex { return ranges }

        if SearchRanking.score(result, query: trimmedQuery) > 0 {
            return [title.startIndex..<title.endIndex]
        }
        return []
    }

    private static func normalized(_ value: String) -> String {
        value.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: .current
        )
        .replacingOccurrences(of: " ", with: "")
    }
}

private struct LoadedSearchIcon: @unchecked Sendable { let image: NSImage }

@MainActor
private final class SearchIconCache {
    static let shared = SearchIconCache()
    private let cache = NSCache<NSString, NSImage>()
    private static let queue = DispatchQueue(label: "me.touch.search-icons", qos: .utility)

    init() { cache.countLimit = 256 }

    func icon(for result: SearchResult) async -> NSImage {
        let key = "\(result.kind)-\(result.iconCacheKey)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let path = result.path
        let icon: LoadedSearchIcon = await withCheckedContinuation { continuation in
            Self.queue.async {
                continuation.resume(returning: LoadedSearchIcon(image: NSWorkspace.shared.icon(forFile: path)))
            }
        }
        icon.image.size = NSSize(width: 34, height: 34)
        if !Task.isCancelled { cache.setObject(icon.image, forKey: key) }
        return icon.image
    }
}

struct SearchResultRow: View {
    let result: SearchResult
    let query: String
    let isSelected: Bool
    let theme: ThemeDefinition
    let action: () -> Void

    @State private var isHovered = false
    @State private var loadedIcon: NSImage?

    var body: some View {
        HStack(spacing: 14) {
            resultIcon

            VStack(alignment: .leading, spacing: 3) {
                highlightedTitle
                    .font(.system(size: 15.5, weight: .semibold))
                    .lineLimit(1)
                Text(result.subtitle)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(theme.text.secondary.color)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            if isSelected {
                Text(result.kind == .action ? "↩ 执行" : "↩ 打开  ⌘↩ 显示")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.text.secondary.color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(theme.card.fill.color.opacity(0.6), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 56)
        .background(
            isSelected ? theme.card.selectedFill.color : (isHovered ? theme.card.fill.color.opacity(0.35) : .clear),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(theme.accent.color.opacity(0.32), lineWidth: 1)
            }
        }
        .overlay(alignment: .leading) {
            if isSelected {
                Capsule()
                    .fill(theme.accent.color)
                    .frame(width: 3, height: 26)
                    .padding(.leading, 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isSelected)
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityValue(isSelected ? "已选择" : "")
        .accessibilityAction(.default, action)
        .accessibilityIdentifier("search.result.\(result.id)")
    }

    @ViewBuilder
    private var resultIcon: some View {
        let featurePrefix = "action.feature."
        if result.kind == .action, result.id.hasPrefix(featurePrefix) {
            LauncherFeatureIcon(
                pluginID: String(result.id.dropFirst(featurePrefix.count)),
                fallbackSymbolName: "bolt.fill",
                size: 34,
                fallbackColor: theme.icon.primary.color,
                isActive: isSelected,
                neutralColor: theme.icon.neutral.color,
                tileColor: theme.card.fill.color
            )
        } else {
            Image(nsImage: loadedIcon ?? NSImage(systemSymbolName: result.kind == .application ? "app" : "doc", accessibilityDescription: nil) ?? NSImage())
                .resizable()
                .scaledToFit()
                .frame(width: 34, height: 34)
                .task(id: result.iconCacheKey) {
                    loadedIcon = nil
                    guard !result.path.isEmpty else { return }
                    let image = await SearchIconCache.shared.icon(for: result)
                    guard !Task.isCancelled else { return }
                    loadedIcon = image
                }
        }
    }

    private var highlightedTitle: Text {
        let ranges = SearchResultHighlighting.matchedRanges(in: result, query: query)
        guard !ranges.isEmpty else {
            return Text(result.title).foregroundColor(theme.text.primary.color)
        }

        var text = Text("")
        var cursor = result.title.startIndex
        for range in ranges {
            if cursor < range.lowerBound {
                text = text + Text(String(result.title[cursor..<range.lowerBound]))
                    .foregroundColor(theme.text.primary.color)
            }
            text = text + Text(String(result.title[range]))
                .foregroundColor(theme.accent.color)
                .bold()
            cursor = range.upperBound
        }
        if cursor < result.title.endIndex {
            text = text + Text(String(result.title[cursor...]))
                .foregroundColor(theme.text.primary.color)
        }
        return text
    }
}
