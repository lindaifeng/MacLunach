import Foundation
import ScreenshotFeature

public enum ScreenshotRetentionError: Error, Sendable {
    case recordNotFound(UUID)
    case recordIsNotDeleted(UUID)
    case invalidRelativePath(String)
    case fileOperationFailed(String)
}

public protocol ScreenshotHistoryFileOperating: Sendable {
    func createDirectory(at url: URL) throws
    func moveItem(at source: URL, to destination: URL) throws
    func removeItem(at url: URL) throws
    func fileExists(at url: URL) -> Bool
}

public struct LocalScreenshotHistoryFileOperations: ScreenshotHistoryFileOperating, @unchecked Sendable {
    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func createDirectory(at url: URL) throws {
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func moveItem(at source: URL, to destination: URL) throws {
        try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.moveItem(at: source, to: destination)
    }

    public func removeItem(at url: URL) throws {
        try fileManager.removeItem(at: url)
    }

    public func fileExists(at url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path)
    }
}

public actor ScreenshotRetentionController {
    private struct Move: Sendable {
        let source: URL
        let destination: URL
    }

    private let rootURL: URL
    private let store: ScreenshotHistoryStore
    private let fileOperations: any ScreenshotHistoryFileOperating
    private let now: @Sendable () -> Date
    private let operationLimit: Int

    public init(
        rootURL: URL,
        store: ScreenshotHistoryStore,
        fileOperations: any ScreenshotHistoryFileOperating = LocalScreenshotHistoryFileOperations(),
        now: @escaping @Sendable () -> Date = Date.init,
        operationLimit: Int = 100
    ) {
        self.rootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        self.store = store
        self.fileOperations = fileOperations
        self.now = now
        self.operationLimit = max(1, operationLimit)
    }

    public func recordCapture(
        _ artifact: ScreenshotArtifact,
        ocrSummary: String = "",
        configuration: ScreenshotHistoryConfiguration
    ) async throws {
        if configuration.isEnabled {
            // 同一产物可能先以临时身份存在（用户随后重新开启历史）。必须先撤销临时记录，
            // 否则 TTL 到期后会误删仍在历史里的截图。
            try await store.removeTransients(ids: [artifact.id])
            try await store.insert(artifact, ocrSummary: ocrSummary)
            _ = try await enforce(configuration)
        } else if !configuration.keepsFilesWhenDisabled {
            // 关闭历史且不保留文件时不能在 XPC 响应前删除：主进程可能仍要复制、标注或钉图。
            // 改为登记受 TTL 管理的临时产物，到期后统一清理，避免截图永久留在磁盘上。
            try await store.registerTransient(
                id: artifact.id,
                relativePath: artifact.relativePath,
                thumbnailRelativePath: artifact.thumbnailRelativePath,
                expiresAt: now().addingTimeInterval(transientLifetime(hours: configuration.trashRetentionHours))
            )
        }
        _ = try await sweepExpiredTransients()
    }

    public func recentArtifacts() async throws -> [ScreenshotArtifact] {
        try await store.search(.init(limit: 20)).map(\.artifact)
    }

    public func updateOCRSummary(artifactID: UUID, summary: String) async throws {
        try await store.updateOCRSummary(id: artifactID, summary: summary)
    }

    @discardableResult
    public func enforce(_ configuration: ScreenshotHistoryConfiguration) async throws -> [UUID] {
        guard configuration.isEnabled else { return [] }
        let cutoff = now().addingTimeInterval(-TimeInterval(max(0, configuration.retentionDays)) * 86_400)
        let candidates = try await store.retentionCandidates(
            olderThan: cutoff,
            maximumItemCount: max(0, configuration.maximumItemCount),
            limit: operationLimit
        )
        let ids = candidates.map(\.id)
        if !ids.isEmpty { try await delete(ids: ids) }
        _ = try await purgeExpiredTrash(retentionHours: configuration.trashRetentionHours)
        return ids
    }

    public func delete(ids: [UUID]) async throws {
        let uniqueIDs = Array(Set(ids))
        guard !uniqueIDs.isEmpty else { return }
        var items: [ScreenshotHistoryItem] = []
        for id in uniqueIDs {
            guard let item = try await store.item(id: id), item.deletedAt == nil else {
                throw ScreenshotRetentionError.recordNotFound(id)
            }
            items.append(item)
        }

        var moves: [Move] = []
        var trashPaths: [UUID: String] = [:]
        do {
            for item in items {
                let trashRelativePath = ".Trash/\(item.id.uuidString.lowercased())"
                let trashDirectory = try safeURL(for: trashRelativePath)
                try fileOperations.createDirectory(at: trashDirectory)
                let itemMoves = try movesToTrash(for: item, trashDirectory: trashDirectory)
                for move in itemMoves {
                    try fileOperations.moveItem(at: move.source, to: move.destination)
                    moves.append(move)
                }
                trashPaths[item.id] = trashRelativePath
            }
            try await store.markDeleted(trashPaths, at: now())
            // 已进入历史回收区，交由历史保留策略管理，不再重复登记为临时产物。
            try await store.removeTransients(ids: items.map(\.id))
        } catch {
            rollback(moves)
            throw ScreenshotRetentionError.fileOperationFailed(String(describing: error))
        }
    }

    /// 将捕获产物移入功能私有回收区。
    ///
    /// 开启历史时复用历史记录删除流程；关闭历史但仍保留文件时，也会将原图与缩略图
    /// 一起移动到回收区，而不是由主应用直接永久删除。
    public func discard(
        _ artifact: ScreenshotArtifact,
        transientRetentionHours: Int = ScreenshotHistoryConfiguration().trashRetentionHours
    ) async throws {
        if let item = try await store.item(id: artifact.id) {
            guard item.deletedAt == nil else { return }
            try await delete(ids: [artifact.id])
            return
        }

        let trashRelativePath = ".Trash/\(artifact.id.uuidString.lowercased())"
        let trashDirectory = try safeURL(for: trashRelativePath)
        var moves: [Move] = []
        do {
            try fileOperations.createDirectory(at: trashDirectory)
            for (relativePath, isThumbnail) in [
                (artifact.relativePath, false),
                (artifact.thumbnailRelativePath, true)
            ] {
                guard let relativePath else { continue }
                let source = try safeURL(for: relativePath)
                guard fileOperations.fileExists(at: source) else { continue }
                let destination = trashDirectory.appendingPathComponent(
                    trashFilename(for: artifact, isThumbnail: isThumbnail)
                )
                try fileOperations.moveItem(at: source, to: destination)
                moves.append(.init(source: source, destination: destination))
            }
        } catch {
            rollback(moves)
            throw ScreenshotRetentionError.fileOperationFailed(String(describing: error))
        }
        // 该产物没有历史记录，回收区目录缺少可依赖的数据库记录；必须登记为临时产物，
        // 否则 `.Trash/<id>` 会被永久遗漏（历史清理只处理有记录的删除项）。
        try await store.registerTransient(
            id: artifact.id,
            relativePath: trashRelativePath,
            expiresAt: now().addingTimeInterval(transientLifetime(hours: transientRetentionHours))
        )
    }

    /// 清理到期的临时产物与文件。
    ///
    /// 关闭历史且不保留文件时登记的产物、以及无历史记录的回收区目录都在此统一回收，
    /// 保证「不保留」的语义最终落实到磁盘，同时不给本次会话制造失效的中间态。
    @discardableResult
    public func sweepExpiredTransients() async throws -> [UUID] {
        let records = try await store.expiredTransients(before: now(), limit: operationLimit)
        guard !records.isEmpty else { return [] }
        for record in records {
            for relativePath in [record.relativePath, record.thumbnailRelativePath].compactMap({ $0 }) {
                guard let url = try? safeURL(for: relativePath),
                      fileOperations.fileExists(at: url) else { continue }
                try? fileOperations.removeItem(at: url)
            }
        }
        try await store.removeTransients(ids: records.map(\.id))
        return records.map(\.id)
    }

    public func restore(id: UUID) async throws {
        guard let item = try await store.item(id: id),
              item.deletedAt != nil,
              let trashRelativePath = item.trashRelativePath else {
            throw ScreenshotRetentionError.recordIsNotDeleted(id)
        }
        let trashDirectory = try safeURL(for: trashRelativePath)
        let restoreMoves = try movesFromTrash(for: item, trashDirectory: trashDirectory)
        var completed: [Move] = []
        do {
            for move in restoreMoves {
                try fileOperations.createDirectory(at: move.destination.deletingLastPathComponent())
                try fileOperations.moveItem(at: move.source, to: move.destination)
                completed.append(move)
            }
            try await store.restoreRecord(id: id)
            if fileOperations.fileExists(at: trashDirectory) {
                try? fileOperations.removeItem(at: trashDirectory)
            }
        } catch {
            rollback(completed)
            throw ScreenshotRetentionError.fileOperationFailed(String(describing: error))
        }
    }

    @discardableResult
    public func purgeExpiredTrash(retentionHours: Int) async throws -> [UUID] {
        let cutoff = now().addingTimeInterval(-TimeInterval(max(0, retentionHours)) * 3_600)
        let items = try await store.deletedItems(before: cutoff, limit: operationLimit)
        guard !items.isEmpty else { return [] }
        let purgeRoot = try safeURL(for: ".Trash/.Purge")
        try fileOperations.createDirectory(at: purgeRoot)
        var moves: [Move] = []
        do {
            for item in items {
                guard let trashRelativePath = item.trashRelativePath else {
                    throw ScreenshotRetentionError.recordIsNotDeleted(item.id)
                }
                let source = try safeURL(for: trashRelativePath)
                guard fileOperations.fileExists(at: source) else { continue }
                let destination = purgeRoot.appendingPathComponent(
                    "\(item.id.uuidString.lowercased())-\(UUID().uuidString.lowercased())",
                    isDirectory: true
                )
                try fileOperations.moveItem(at: source, to: destination)
                moves.append(.init(source: source, destination: destination))
            }
            try await store.removePermanently(ids: items.map(\.id))
        } catch {
            rollback(moves)
            throw ScreenshotRetentionError.fileOperationFailed(String(describing: error))
        }
        for move in moves where fileOperations.fileExists(at: move.destination) {
            try? fileOperations.removeItem(at: move.destination)
        }
        return items.map(\.id)
    }

    @discardableResult
    public func emptyHistory(preservingPinned: Bool) async throws -> [UUID] {
        let items = try await store.activeItems(
            preservingPinned: preservingPinned,
            limit: operationLimit
        )
        let ids = items.map(\.id)
        if !ids.isEmpty { try await delete(ids: ids) }
        return ids
    }

    private func movesToTrash(
        for item: ScreenshotHistoryItem,
        trashDirectory: URL
    ) throws -> [Move] {
        var moves: [Move] = []
        let source = try safeURL(for: item.artifact.relativePath)
        let primaryName = trashFilename(for: item.artifact, isThumbnail: false)
        moves.append(.init(source: source, destination: trashDirectory.appendingPathComponent(primaryName)))
        if let thumbnail = item.artifact.thumbnailRelativePath {
            moves.append(.init(
                source: try safeURL(for: thumbnail),
                destination: trashDirectory.appendingPathComponent(
                    trashFilename(for: item.artifact, isThumbnail: true)
                )
            ))
        }
        return moves
    }

    private func movesFromTrash(
        for item: ScreenshotHistoryItem,
        trashDirectory: URL
    ) throws -> [Move] {
        var moves: [Move] = [
            .init(
                source: trashDirectory.appendingPathComponent(trashFilename(for: item.artifact, isThumbnail: false)),
                destination: try safeURL(for: item.artifact.relativePath)
            )
        ]
        if let thumbnail = item.artifact.thumbnailRelativePath {
            moves.append(.init(
                source: trashDirectory.appendingPathComponent(trashFilename(for: item.artifact, isThumbnail: true)),
                destination: try safeURL(for: thumbnail)
            ))
        }
        return moves
    }

    private func trashFilename(for artifact: ScreenshotArtifact, isThumbnail: Bool) -> String {
        let sourcePath = isThumbnail ? artifact.thumbnailRelativePath ?? "" : artifact.relativePath
        let ext = URL(fileURLWithPath: sourcePath).pathExtension
        let base = isThumbnail
            ? "thumbnail-\(artifact.id.uuidString.lowercased())"
            : artifact.id.uuidString.lowercased()
        return ext.isEmpty ? base : "\(base).\(ext)"
    }

    /// 「不保留文件」时临时产物的存活时长：至少 1 小时，默认沿用回收区保留时长。
    private func transientLifetime(hours: Int) -> TimeInterval {
        TimeInterval(max(1, hours)) * 3_600
    }

    private func rollback(_ moves: [Move]) {
        for move in moves.reversed() where fileOperations.fileExists(at: move.destination) {
            try? fileOperations.createDirectory(at: move.source.deletingLastPathComponent())
            try? fileOperations.moveItem(at: move.destination, to: move.source)
        }
    }

    private func safeURL(for relativePath: String) throws -> URL {
        do {
            return try ScreenshotFeaturePaths(rootURL: rootURL).resolve(relativePath: relativePath)
        } catch {
            throw ScreenshotRetentionError.invalidRelativePath(relativePath)
        }
    }
}
