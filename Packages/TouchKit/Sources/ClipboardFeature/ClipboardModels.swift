import Foundation
import CryptoKit
import TouchFeatureAPI

public enum ClipboardContent: Equatable, Sendable {
    case text(String)
    case image(Data)

    public var kind: ClipboardEntry.Kind { switch self { case .text: .text; case .image: .image } }
    var data: Data { switch self { case let .text(value): Data(value.utf8); case let .image(value): value } }
}

public struct ClipboardEntry: Identifiable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case text, image }
    public let id: UUID
    public let createdAt: Date
    public let kind: Kind
    public var isFavorite: Bool
    public init(id: UUID = UUID(), createdAt: Date = Date(), kind: Kind, isFavorite: Bool = false) {
        self.id = id; self.createdAt = createdAt; self.kind = kind; self.isFavorite = isFavorite
    }
}

public struct ClipboardHistoryItem: Equatable, Sendable {
    public let entry: ClipboardEntry
    public let content: ClipboardContent

    public init(entry: ClipboardEntry, content: ClipboardContent) {
        self.entry = entry
        self.content = content
    }
}

public struct ClipboardHistorySummary: Equatable, Sendable {
    public let entry: ClipboardEntry
    /// 文字仅保留前 240 个字符；图片不读取内容，预览为 nil。
    public let textPreview: String?

    public init(entry: ClipboardEntry, textPreview: String?) {
        self.entry = entry
        self.textPreview = textPreview
    }
}

public struct ClipboardHistoryPage: Equatable, Sendable {
    public let items: [ClipboardHistorySummary]
    /// 下次读取的元数据偏移，包含本页扫描过的不匹配项和不可读项。
    public let nextOffset: Int?
    public let skippedUnreadableCount: Int
    public let isKeyMissingWithRetainedHistory: Bool

    public init(
        items: [ClipboardHistorySummary],
        nextOffset: Int?,
        skippedUnreadableCount: Int,
        isKeyMissingWithRetainedHistory: Bool = false
    ) {
        self.items = items
        self.nextOffset = nextOffset
        self.skippedUnreadableCount = skippedUnreadableCount
        self.isKeyMissingWithRetainedHistory = isKeyMissingWithRetainedHistory
    }
}

public struct ClipboardReadableHistory: Equatable, Sendable {
    public let entries: [ClipboardHistoryItem]
    /// 当前密钥读不出、因而已隔离保留的记录条数；这些记录不会被自动删除。
    public let skippedUnreadableCount: Int
    /// 密钥缺失但库中仍有历史：记录已隔离保留、不会被自动删除，等待用户恢复密钥。
    public let isKeyMissingWithRetainedHistory: Bool

    public init(
        entries: [ClipboardHistoryItem],
        skippedUnreadableCount: Int,
        isKeyMissingWithRetainedHistory: Bool = false
    ) {
        self.entries = entries
        self.skippedUnreadableCount = skippedUnreadableCount
        self.isKeyMissingWithRetainedHistory = isKeyMissingWithRetainedHistory
    }
}

public enum ClipboardRepositoryError: Error, Equatable, Sendable {
    case keyUnavailable
    case invalidCiphertext
    case corruptStore(String)
}

public protocol ClipboardKeyProviding: Sendable {
    func loadOrCreateKey() throws -> SymmetricKey
    /// 只读取已有密钥；密钥不存在时返回 `nil`，绝不新建。
    func existingKey() throws -> SymmetricKey?
    func deleteKey() throws
}

public extension ClipboardKeyProviding {
    /// 默认沿用 `loadOrCreateKey()`，用于始终持有固定密钥的实现。
    func existingKey() throws -> SymmetricKey? { try loadOrCreateKey() }
}

public struct ClipboardCrypto: Sendable {
    public init() {}
    public func seal(_ data: Data, using key: SymmetricKey) throws -> Data {
        guard let combined = try AES.GCM.seal(data, using: key).combined else { throw ClipboardRepositoryError.invalidCiphertext }
        return combined
    }
    public func open(_ data: Data, using key: SymmetricKey) throws -> Data {
        do { return try AES.GCM.open(try AES.GCM.SealedBox(combined: data), using: key) }
        catch { throw ClipboardRepositoryError.invalidCiphertext }
    }
    public func fingerprint(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

public actor ClipboardWritebackGate {
    private var fingerprint: String?
    public init() {}
    public func markWriteback(fingerprint: String) { self.fingerprint = fingerprint }
    public func shouldIgnore(fingerprint: String) -> Bool {
        guard self.fingerprint == fingerprint else { return false }
        self.fingerprint = nil
        return true
    }
}

public struct ClipboardFeaturePlugin: FeaturePlugin {
    public static let id = "me.touch.clipboard"
    public init() {}
    public let manifest = FeatureManifest(
        id: Self.id, name: "剪贴板", summary: "加密保存文本与图片历史", symbolName: "clipboard",
        defaultOrder: 8, defaultShortcut: .init(modifiers: [], key: "9"),
        capabilities: .init(required: [.pasteboardWrite]), executionMode: .inProcess,
        primaryAction: .perform, settingsPresentation: .firstPartyProvider
    )
    public func initialState() async -> FeatureState { .available }
    public func perform() async throws -> FeatureActionResult { .presentPanel(featureID: Self.id) }
}
