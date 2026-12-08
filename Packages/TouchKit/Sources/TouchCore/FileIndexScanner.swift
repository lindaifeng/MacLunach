import Foundation
import UniformTypeIdentifiers

public enum FileIndexScanner {
    public static func records(root: URL) async throws -> [FileIndexRecord] {
        var result: [FileIndexRecord] = []
        for try await batch in batches(root: root, batchSize: 500) {
            result.append(contentsOf: batch)
        }
        return result
    }

    public static func batches(
        root: URL,
        indexRoot: URL? = nil,
        includeRoot: Bool = false,
        exclusionRules: [String]? = nil,
        batchSize: Int = 500
    ) -> Batches {
        Batches(cursor: Cursor(root: root, indexRoot: indexRoot ?? root, includeRoot: includeRoot,
                               rules: exclusionRules ?? ["废纸篓", "Library/Caches", "node_modules", ".git", ".build", "DerivedData"],
                               batchSize: max(1, batchSize)))
    }

    /// 消费者请求 next 才枚举下一批；不会在 SQLite 写入期间积压后续记录。
    public struct Batches: AsyncSequence, Sendable {
        public typealias Element = [FileIndexRecord]
        fileprivate let cursor: Cursor
        public func makeAsyncIterator() -> AsyncIterator { AsyncIterator(cursor: cursor) }
        public struct AsyncIterator: AsyncIteratorProtocol {
            fileprivate let cursor: Cursor
            public mutating func next() async throws -> [FileIndexRecord]? { try await cursor.next() }
        }
    }

    fileprivate final class EnumerationFailure { var error: (any Error)? }

    fileprivate actor Cursor {
        let root: URL
        let indexRoot: URL
        let rules: [String]
        let batchSize: Int
        var includeRoot: Bool
        var enumerator: FileManager.DirectoryEnumerator?
        var initialized = false
        var finished = false
        let failure = EnumerationFailure()
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentTypeKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey]

        init(root: URL, indexRoot: URL, includeRoot: Bool, rules: [String], batchSize: Int) {
            self.root = root
            self.indexRoot = indexRoot.standardizedFileURL
            self.includeRoot = includeRoot
            self.rules = rules
            self.batchSize = batchSize
        }

        func next() throws -> [FileIndexRecord]? {
            try Task.checkCancellation()
            guard !finished else { return nil }
            if !initialized {
                guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                    throw CocoaError(.fileReadUnknown)
                }
                let failure = failure
                enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                    options: [.skipsPackageDescendants], errorHandler: { _, error in
                        failure.error = error
                        return false
                    })
                guard enumerator != nil else { throw CocoaError(.fileReadNoPermission) }
                initialized = true
            }
            var batch: [FileIndexRecord] = []
            if includeRoot {
                includeRoot = false
                if let record = makeRecord(for: root.standardizedFileURL, root: indexRoot, keys: keys) { batch.append(record) }
            }
            while batch.count < batchSize {
                try Task.checkCancellation()
                guard let url = enumerator?.nextObject() as? URL else {
                    finished = true
                    enumerator = nil
                    if let error = failure.error { throw error }
                    break
                }
                if let error = failure.error { throw error }
                let values = try? url.resourceValues(forKeys: keys)
                if values?.isSymbolicLink == true || isExcluded(url, root: root, rules: rules) {
                    if values?.isDirectory == true { enumerator?.skipDescendants() }
                    continue
                }
                if let record = makeRecord(for: url, root: indexRoot, values: values) { batch.append(record) }
            }
            return batch.isEmpty ? nil : batch
        }
    }

    private static func makeRecord(
        for url: URL,
        root: URL,
        keys: Set<URLResourceKey>
    ) -> FileIndexRecord? {
        makeRecord(for: url, root: root, values: try? url.resourceValues(forKeys: keys))
    }

    private static func makeRecord(
        for url: URL,
        root: URL,
        values: URLResourceValues?
    ) -> FileIndexRecord? {
        guard let values, values.isSymbolicLink != true else { return nil }
        return FileIndexRecord(
            path: url.path,
            rootPath: root.path,
            contentType: values.contentType?.identifier ?? "public.data",
            size: Int64(values.fileSize ?? 0),
            createdAt: values.creationDate ?? .distantPast,
            modifiedAt: values.contentModificationDate ?? .distantPast,
            isDirectory: values.isDirectory ?? false
        )
    }

    public static func isExcluded(_ url: URL, root: URL, rules: [String]) -> Bool {
        let rootComponents = root.standardizedFileURL.pathComponents
        let components = Array(url.standardizedFileURL.pathComponents.dropFirst(rootComponents.count))
        guard !components.isEmpty else { return false }

        return rules.contains { rawRule in
            let rule = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rule.isEmpty else { return false }

            if rule == "废纸篓" {
                return components.contains(".Trash") || components.contains("废纸篓")
            }
            if rule == "系统目录" {
                return components.first == "System"
            }
            if rule.hasPrefix("/") {
                let excludedPath = URL(fileURLWithPath: rule).standardizedFileURL.path
                let candidatePath = url.standardizedFileURL.path
                return candidatePath == excludedPath || candidatePath.hasPrefix(excludedPath + "/")
            }

            let ruleComponents = rule
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            guard !ruleComponents.isEmpty, ruleComponents.count <= components.count else { return false }

            for startIndex in 0...(components.count - ruleComponents.count) {
                if Array(components[startIndex..<(startIndex + ruleComponents.count)]) == ruleComponents {
                    return true
                }
            }
            return false
        }
    }
}
