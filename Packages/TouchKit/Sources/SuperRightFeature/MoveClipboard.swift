import Darwin
import FileActionServiceProtocol
import Foundation

public enum MoveClipboardError: Error, Equatable, Sendable {
    case emptySelection
    case invalidSource(URL)
    case unsupportedVersion(Int)
    case expired
    case sourceMissing(URL)
    case sourceChanged(URL)
    /// 请求文件已被替换、属主异常或权限被放宽，不能作为破坏性操作的依据。
    case untrustedArtifact(URL)
}

/// SuperRight 共享目录里破坏性请求文件的读写硬化。
///
/// 与 `FileActionServiceRelay` 对中继请求的处理保持一致：写入时收紧为 0700 目录与
/// 0600 文件；读取时用 `O_NOFOLLOW` 打开，并校验「常规文件 + 归属当前用户 + 单硬链接 +
/// 大小上限 + 组/其他不可写」，同时带回设备号与 inode 供调用方在使用前复核，避免
/// 同用户进程用符号链接或替换文件的方式左右破坏性操作。
enum SuperRightProtectedFile {
    static let maxSize = 1_048_576

    struct Artifact {
        let data: Data
        let deviceID: UInt64
        let inode: UInt64
    }

    static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try setPermissions(at: directory, isDirectory: true)
        try data.write(to: url, options: .atomic)
        try setPermissions(at: url, isDirectory: false)
    }

    /// 是否真实存在（含符号链接本身），用于区分「文件缺失」与「文件不可信」。
    static func exists(at url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0
    }

    static func read(at url: URL) throws -> Artifact {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw MoveClipboardError.untrustedArtifact(url.standardizedFileURL) }

        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            close(descriptor)
            throw MoveClipboardError.untrustedArtifact(url.standardizedFileURL)
        }
        guard (status.st_mode & S_IFMT) == S_IFREG,
              status.st_uid == geteuid(),
              status.st_nlink == 1,
              status.st_size > 0,
              status.st_size <= maxSize,
              (status.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            close(descriptor)
            throw MoveClipboardError.untrustedArtifact(url.standardizedFileURL)
        }

        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let data = try handle.readToEnd() ?? Data()
        return .init(
            data: data,
            deviceID: UInt64(status.st_dev),
            inode: UInt64(status.st_ino)
        )
    }

    /// 复核文件仍是先前校验过的同一个 inode，防止校验与使用之间被替换。
    static func isUnchanged(deviceID: UInt64, inode: UInt64, at url: URL) -> Bool {
        var status = stat()
        guard lstat(url.path, &status) == 0 else { return false }
        return UInt64(status.st_dev) == deviceID && UInt64(status.st_ino) == inode
    }

    static func isUnchanged(_ artifact: Artifact, at url: URL) -> Bool {
        isUnchanged(deviceID: artifact.deviceID, inode: artifact.inode, at: url)
    }

    private static func setPermissions(at url: URL, isDirectory: Bool) throws {
        let permissions: mode_t = isDirectory ? 0o700 : 0o600
        guard chmod(url.path, permissions) == 0 else { throw CocoaError(.fileWriteNoPermission) }
    }
}

public struct MoveClipboardItem: Codable, Equatable, Sendable {
    public let url: URL
    public let resourceIdentifier: String
    public let isDirectory: Bool

    public init(url: URL, resourceIdentifier: String, isDirectory: Bool) {
        self.url = url.standardizedFileURL
        self.resourceIdentifier = resourceIdentifier
        self.isDirectory = isDirectory
    }
}

public struct MoveClipboardSnapshot: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let items: [MoveClipboardItem]
    public let createdAt: Date
    public let expiresAt: Date

    public init(
        version: Int = Self.currentVersion,
        items: [MoveClipboardItem],
        createdAt: Date,
        expiresAt: Date
    ) {
        self.version = version
        self.items = items
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public static func capture(
        urls: [URL],
        now: Date = .now,
        lifetime: TimeInterval = 3_600
    ) throws -> Self {
        let uniqueURLs = Array(Set(urls.map(\.standardizedFileURL))).sorted { $0.path < $1.path }
        guard !uniqueURLs.isEmpty else { throw MoveClipboardError.emptySelection }

        let items = try uniqueURLs.map { url in
            let values = try url.resourceValues(forKeys: [.fileResourceIdentifierKey, .isDirectoryKey])
            guard let identifier = values.fileResourceIdentifier else {
                throw MoveClipboardError.invalidSource(url)
            }
            return MoveClipboardItem(
                url: url,
                resourceIdentifier: String(describing: identifier),
                isDirectory: values.isDirectory ?? false
            )
        }
        return .init(items: items, createdAt: now, expiresAt: now.addingTimeInterval(lifetime))
    }
}

/// 破坏性操作依据的剪切快照凭据：携带读取时的设备号与 inode，供使用前复核。
public struct MoveClipboardArtifact: Equatable, Sendable {
    public let snapshot: MoveClipboardSnapshot
    public let deviceID: UInt64
    public let inode: UInt64
}

public struct MoveClipboardStore: Sendable {
    public let url: URL

    public init(url: URL = Self.defaultURL) {
        self.url = url
    }

    public func save(_ snapshot: MoveClipboardSnapshot) throws {
        try SuperRightProtectedFile.write(JSONEncoder().encode(snapshot), to: url)
    }

    /// 校验并读取快照，同时带回文件凭据；调用方在真正改动文件前应再复核一次。
    public func loadArtifact(now: Date = .now) throws -> MoveClipboardArtifact? {
        guard SuperRightProtectedFile.exists(at: url) else { return nil }
        let artifact = try SuperRightProtectedFile.read(at: url)
        let snapshot = try JSONDecoder().decode(MoveClipboardSnapshot.self, from: artifact.data)
        guard snapshot.version == MoveClipboardSnapshot.currentVersion else {
            throw MoveClipboardError.unsupportedVersion(snapshot.version)
        }
        guard !snapshot.items.isEmpty else { throw MoveClipboardError.emptySelection }
        guard now < snapshot.expiresAt else { throw MoveClipboardError.expired }

        for item in snapshot.items {
            let source = item.url.standardizedFileURL
            guard FileManager.default.fileExists(atPath: source.path) else {
                throw MoveClipboardError.sourceMissing(source)
            }
            let values = try source.resourceValues(forKeys: [.fileResourceIdentifierKey])
            guard let identifier = values.fileResourceIdentifier,
                  String(describing: identifier) == item.resourceIdentifier else {
                throw MoveClipboardError.sourceChanged(source)
            }
        }
        return .init(snapshot: snapshot, deviceID: artifact.deviceID, inode: artifact.inode)
    }

    public func loadValid(now: Date = .now) throws -> MoveClipboardSnapshot? {
        try loadArtifact(now: now)?.snapshot
    }

    /// 使用前复核：确认文件仍是校验过的同一 inode，未被替换或改写。
    public func isUnchanged(_ artifact: MoveClipboardArtifact) -> Bool {
        SuperRightProtectedFile.isUnchanged(deviceID: artifact.deviceID, inode: artifact.inode, at: url)
    }

    public func clear() throws {
        guard SuperRightProtectedFile.exists(at: url) else { return }
        try FileManager.default.removeItem(at: url)
    }

    public static var defaultURL: URL {
        SuperRightConfigurationSnapshotStore.defaultURL
            .deletingLastPathComponent()
            .appendingPathComponent("move-clipboard.json", isDirectory: false)
    }
}

/// Finder 扩展发现同名冲突后交给主应用展示决策窗口的持久化请求。
public struct MoveConflictRequest: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let id: UUID
    public let snapshot: MoveClipboardSnapshot
    public let destination: URL
    public let conflicts: [FileActionServiceMoveConflict]
    public let createdAt: Date
    public let expiresAt: Date

    public init(
        version: Int = Self.currentVersion,
        id: UUID = UUID(),
        snapshot: MoveClipboardSnapshot,
        destination: URL,
        conflicts: [FileActionServiceMoveConflict],
        createdAt: Date = .now,
        expiresAt: Date? = nil
    ) {
        self.version = version
        self.id = id
        self.snapshot = snapshot
        self.destination = destination.standardizedFileURL
        self.conflicts = conflicts
        self.createdAt = createdAt
        self.expiresAt = expiresAt ?? createdAt.addingTimeInterval(300)
    }
}

/// 破坏性操作依据的冲突请求凭据：携带读取时的设备号与 inode，供使用前复核。
public struct MoveConflictRequestArtifact: Equatable, Sendable {
    public let request: MoveConflictRequest
    public let deviceID: UInt64
    public let inode: UInt64
}

public struct MoveConflictRequestStore: Sendable {
    public let url: URL

    public init(url: URL = Self.defaultURL) {
        self.url = url
    }

    public func save(_ request: MoveConflictRequest) throws {
        try SuperRightProtectedFile.write(JSONEncoder().encode(request), to: url)
    }

    public func loadArtifact(now: Date = .now) throws -> MoveConflictRequestArtifact? {
        guard SuperRightProtectedFile.exists(at: url) else { return nil }
        let artifact = try SuperRightProtectedFile.read(at: url)
        let request = try JSONDecoder().decode(MoveConflictRequest.self, from: artifact.data)
        guard request.version == MoveConflictRequest.currentVersion else {
            throw MoveClipboardError.unsupportedVersion(request.version)
        }
        guard now < request.expiresAt else { throw MoveClipboardError.expired }
        guard !request.conflicts.isEmpty else { throw MoveClipboardError.emptySelection }
        return .init(request: request, deviceID: artifact.deviceID, inode: artifact.inode)
    }

    public func loadValid(now: Date = .now) throws -> MoveConflictRequest? {
        try loadArtifact(now: now)?.request
    }

    /// 使用前复核：确认文件仍是校验过的同一 inode，未被替换或改写。
    public func isUnchanged(_ artifact: MoveConflictRequestArtifact) -> Bool {
        SuperRightProtectedFile.isUnchanged(deviceID: artifact.deviceID, inode: artifact.inode, at: url)
    }

    public func clear() throws {
        guard SuperRightProtectedFile.exists(at: url) else { return }
        try FileManager.default.removeItem(at: url)
    }

    public static var defaultURL: URL {
        SuperRightConfigurationSnapshotStore.defaultURL
            .deletingLastPathComponent()
            .appendingPathComponent("move-conflict.json", isDirectory: false)
    }
}

public enum MoveConflictResolution: Sendable {
    case skipConflicts
    case keepBoth
}

public enum MoveConflictResolutionError: Error, Equatable, Sendable {
    case clipboardStateChanged
    /// 冲突请求文件在展示决策窗口之后被替换或改写，不能再作为破坏性操作的依据。
    case conflictRequestChanged
    case unexpectedResponse
}

/// 主应用的冲突窗口通过这个入口再次请求文件服务；不直接在 UI 进程改动文件。
public enum MoveConflictResolutionService {
    public static func resolve(
        _ request: MoveConflictRequest,
        resolution: MoveConflictResolution,
        clipboardStore: MoveClipboardStore = .init(),
        conflictStore: MoveConflictRequestStore = .init()
    ) async throws -> FileActionServiceMoveResult {
        // 破坏性操作只依据「仍属当前用户、未被替换」的两个文件：先校验内容，
        // 再在发起移动前复核 inode 未变，避免校验与使用之间被同用户进程掉包。
        let clipboardArtifact = try clipboardStore.loadArtifact()
        guard let clipboardArtifact, clipboardArtifact.snapshot == request.snapshot else {
            throw MoveConflictResolutionError.clipboardStateChanged
        }
        let requestArtifact = try conflictStore.loadArtifact()
        guard let requestArtifact, requestArtifact.request == request else {
            throw MoveConflictResolutionError.conflictRequestChanged
        }
        guard clipboardStore.isUnchanged(clipboardArtifact),
              conflictStore.isUnchanged(requestArtifact) else {
            throw MoveConflictResolutionError.conflictRequestChanged
        }
        let policy: FileActionServiceMoveConflictPolicy = switch resolution {
        case .skipConflicts: .skip
        case .keepBoth: .keepBoth
        }
        let actionResult = try await FileActionServiceRelay.perform(action: .move(
            sources: request.snapshot.items.map(\.url),
            destination: request.destination,
            conflictPolicy: policy
        ))
        guard let move = actionResult.move else {
            throw MoveConflictResolutionError.unexpectedResponse
        }

        let remaining = Set(move.skippedSourceURLs.map(\.standardizedFileURL))
            .union(move.failedItems.map(\.sourceURL).map(\.standardizedFileURL))
        let items = request.snapshot.items.filter { remaining.contains($0.url.standardizedFileURL) }
        if items.isEmpty {
            try clipboardStore.clear()
        } else {
            try clipboardStore.save(.init(
                items: items,
                createdAt: request.snapshot.createdAt,
                expiresAt: request.snapshot.expiresAt
            ))
        }
        try conflictStore.clear()
        return move
    }

    public static func cancel(
        conflictStore: MoveConflictRequestStore = .init()
    ) throws {
        try conflictStore.clear()
    }
}
