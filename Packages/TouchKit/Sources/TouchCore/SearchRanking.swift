import Foundation

public enum SearchRanking {
    public static func sort(_ results: [SearchResult], query: String) -> [SearchResult] {
        guard !normalized(query).isEmpty else { return [] }

        let needle = normalized(query)
        return results.map { ($0, score($0, normalizedQuery: needle)) }
            .filter { $0.1 > 0 }
            .sorted { lhs, rhs in
                if lhs.1 == rhs.1 { return lhs.0.title.localizedStandardCompare(rhs.0.title) == .orderedAscending }
                return lhs.1 > rhs.1
            }.map { $0.0 }
    }

    public static func score(_ result: SearchResult, query: String) -> Double {
        score(result, normalizedQuery: normalized(query))
    }

    private static func score(_ result: SearchResult, normalizedQuery needle: String) -> Double {
        guard !needle.isEmpty else { return 0 }
        let fields = [normalized(result.title), normalized(result.pinyin), normalized(result.initials)]
        let fuzzyMatchScore = fields.map { score(field: $0, needle: needle) }.max() ?? 0
        let strictMatchScore = result.strictSearchTerms.map { strictScore(field: normalized($0), needle: needle) }.max() ?? 0
        let matchScore = max(fuzzyMatchScore, strictMatchScore)
        // 使用习惯不能跨越匹配层级，也不能压过同名精确匹配。
        return matchScore == 0 ? 0 : matchScore + min(20, max(0, result.baseScore))
    }

    private static func score(field: String, needle: String) -> Double {
        guard !field.isEmpty else { return 0 }
        if field == needle { return 1_000 }
        if field.hasPrefix(needle) { return 800 - min(99, Double(field.count - needle.count)) }
        if let range = field.range(of: needle) { return 600 - min(99, Double(field.distance(from: field.startIndex, to: range.lowerBound))) }
        return isSubsequence(needle, of: field) ? 300 : 0
    }

    private static func strictScore(field: String, needle: String) -> Double {
        guard !field.isEmpty else { return 0 }
        if field == needle { return 1_000 }
        if field.hasPrefix(needle) { return 800 - min(99, Double(field.count - needle.count)) }
        if let range = field.range(of: needle) {
            return 600 - min(99, Double(field.distance(from: field.startIndex, to: range.lowerBound)))
        }
        return 0
    }

    private static func normalized(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
            .replacingOccurrences(of: " ", with: "")
    }

    private static func isSubsequence(_ needle: String, of field: String) -> Bool {
        var fieldIndex = field.startIndex
        for character in needle {
            guard let match = field[fieldIndex...].firstIndex(of: character) else { return false }
            fieldIndex = field.index(after: match)
        }
        return true
    }

}
