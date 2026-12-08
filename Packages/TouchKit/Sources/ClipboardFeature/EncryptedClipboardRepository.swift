import Foundation
import CryptoKit
import SQLite3
#if canImport(Security)
import Security
#endif

public final class KeychainClipboardKeyProvider: ClipboardKeyProviding, @unchecked Sendable {
    private let service: String
    private let account: String
    private let lock = NSLock()
    private var cachedKey: SymmetricKey?

    public init(service: String = "me.touch.launcher.clipboard", account: String = "encryption-key-v1") {
        self.service = service
        self.account = account
    }

    /// 只读取已有密钥；钥匙串中没有条目时返回 `nil`，不新建。
    public func existingKey() throws -> SymmetricKey? {
        lock.lock()
        if let cached = cachedKey {
            lock.unlock()
            return cached
        }
        lock.unlock()

        #if canImport(Security)
        var query = Self.baseQuery(service: service, account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data, data.count == 32 {
            let key = SymmetricKey(data: data)
            lock.lock()
            cachedKey = key
            lock.unlock()
            return key
        }
        guard status == errSecItemNotFound else { throw ClipboardRepositoryError.keyUnavailable }
        return nil
        #else
        throw ClipboardRepositoryError.keyUnavailable
        #endif
    }

    public func loadOrCreateKey() throws -> SymmetricKey {
        if let existing = try existingKey() { return existing }

        #if canImport(Security)
        let data = Data((0..<32).map { _ in UInt8.random(in: .min ... .max) })
        var add = Self.baseQuery(service: service, account: account)
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw ClipboardRepositoryError.keyUnavailable }
        let key = SymmetricKey(data: data)
        lock.lock()
        cachedKey = key
        lock.unlock()
        return key
        #else
        throw ClipboardRepositoryError.keyUnavailable
        #endif
    }

    #if canImport(Security)
    private static func baseQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }
    #endif

    public func deleteKey() throws {
        lock.lock()
        cachedKey = nil
        lock.unlock()
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ClipboardRepositoryError.keyUnavailable }
        #endif
    }
}

public actor EncryptedClipboardRepository {
    public static let ordinaryLimit = 100
    nonisolated(unsafe) private var database: OpaquePointer?
    private let keyProvider: any ClipboardKeyProviding
    private let crypto = ClipboardCrypto()

    public init(databaseURL: URL, keyProvider: any ClipboardKeyProviding) throws {
        self.keyProvider = keyProvider
        try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK else { throw ClipboardRepositoryError.corruptStore("无法打开数据库") }
        guard sqlite3_exec(database, "PRAGMA secure_delete=ON; PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS entries(id TEXT PRIMARY KEY, created REAL NOT NULL, favorite INTEGER NOT NULL, kind TEXT NOT NULL, fingerprint TEXT NOT NULL UNIQUE, payload BLOB NOT NULL);", nil, nil, nil) == SQLITE_OK else {
            sqlite3_close(database); database = nil; throw ClipboardRepositoryError.corruptStore("无法初始化数据库")
        }
    }

    deinit { if let database { sqlite3_close(database) } }

    @discardableResult
    public func record(_ content: ClipboardContent, at date: Date = Date()) throws -> ClipboardEntry {
        let data = content.data
        let fingerprint = crypto.fingerprint(data)
        if let existing = try entry(fingerprint: fingerprint) {
            try updateCreatedDate(date, id: existing.id)
            return .init(
                id: existing.id,
                createdAt: date,
                kind: existing.kind,
                isFavorite: existing.isFavorite
            )
        }
        let key = try usableKeyForRecording()
        let sealed = try crypto.seal(data, using: key)
        let entry = ClipboardEntry(createdAt: date, kind: content.kind)
        let sql = "INSERT INTO entries(id,created,favorite,kind,fingerprint,payload) VALUES(?,?,?,?,?,?)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw storeError() }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, entry.id.uuidString, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(statement, 2, date.timeIntervalSince1970)
        sqlite3_bind_int(statement, 3, 0)
        sqlite3_bind_text(statement, 4, entry.kind.rawValue, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 5, fingerprint, -1, SQLITE_TRANSIENT)
        _ = sealed.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, 6, bytes.baseAddress, Int32(bytes.count), SQLITE_TRANSIENT)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
        try trimOrdinaryHistory()
        return entry
    }

    public func entries() throws -> [ClipboardEntry] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT id,created,favorite,kind FROM entries ORDER BY created DESC,id DESC", -1, &statement, nil) == SQLITE_OK else { throw storeError() }
        defer { sqlite3_finalize(statement) }
        var result: [ClipboardEntry] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let idText = sqlite3_column_text(statement, 0), let id = UUID(uuidString: String(cString: idText)), let kindText = sqlite3_column_text(statement, 3), let kind = ClipboardEntry.Kind(rawValue: String(cString: kindText)) else { continue }
            result.append(.init(id: id, createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)), kind: kind, isFavorite: sqlite3_column_int(statement, 2) != 0))
        }
        return result
    }

    /// 读取单条内容。密钥缺失时抛错，绝不为读出旧内容而新建密钥。
    public func content(for id: UUID) throws -> ClipboardContent? {
        guard let key = try keyProvider.existingKey() else { throw ClipboardRepositoryError.keyUnavailable }
        return try content(for: id, using: key)
    }

    /// 读取所有仍可由当前应用专属密钥解密的历史。
    ///
    /// 历史记录一律「隔离保留」，任一读取路径都不会删除数据：
    /// - 密钥缺失（钥匙串被重置、换机、签名身份变更）时绝不新建密钥，全部历史原样保留，
    ///   仅以 `isKeyMissingWithRetainedHistory` 告知调用方，由界面显式提示用户恢复密钥
    ///   或主动清空；
    /// - 密钥可用但个别记录认证失败时，只跳过该条并计入 `skippedUnreadableCount`，
    ///   避免把「一次读不出」直接当成「可以丢弃」。
    /// 若钥匙串整体不可访问（如被锁定），错误原样抛出，调用方可提示用户解锁后重试。
    public func readableHistory() throws -> ClipboardReadableHistory {
        try Task.checkCancellation()
        let allEntries = try entries()
        guard !allEntries.isEmpty else {
            return .init(entries: [], skippedUnreadableCount: 0)
        }
        guard let key = try keyProvider.existingKey() else {
            return .init(
                entries: [],
                skippedUnreadableCount: allEntries.count,
                isKeyMissingWithRetainedHistory: true
            )
        }

        var readable: [ClipboardHistoryItem] = []
        var skippedCount = 0
        for entry in allEntries {
            try Task.checkCancellation()
            do {
                guard let content = try content(for: entry.id, using: key) else { continue }
                readable.append(.init(entry: entry, content: content))
            } catch ClipboardRepositoryError.invalidCiphertext {
                skippedCount += 1
            }
        }
        return .init(entries: readable, skippedUnreadableCount: skippedCount)
    }

    /// 分批读取元数据；只为文字解密和匹配全文，返回的摘要不持有完整内容。
    public func historyPage(
        query: String = "",
        favoritesOnly: Bool = false,
        offset: Int = 0,
        limit: Int = 40
    ) async throws -> ClipboardHistoryPage {
        try Task.checkCancellation()
        guard limit > 0 else {
            return .init(items: [], nextOffset: nil, skippedUnreadableCount: 0)
        }
        let startOffset = max(0, offset)
        guard try hasHistoryMetadata(favoritesOnly: favoritesOnly, offset: startOffset) else {
            return .init(items: [], nextOffset: nil, skippedUnreadableCount: 0)
        }
        guard let key = try keyProvider.existingKey() else {
            let metadataCount = try historyMetadataCount(favoritesOnly: favoritesOnly)
            return .init(
                items: [],
                nextOffset: nil,
                skippedUnreadableCount: metadataCount - startOffset,
                isKeyMissingWithRetainedHistory: true
            )
        }

        let needle = query.localizedLowercase
        var items: [ClipboardHistorySummary] = []
        var scannedOffset = startOffset
        var skippedCount = 0
        while items.count < limit {
            try Task.checkCancellation()
            let batch = try historyMetadataBatch(favoritesOnly: favoritesOnly, offset: scannedOffset, limit: 64)
            guard !batch.isEmpty else { break }
            for entry in batch {
                try Task.checkCancellation()
                scannedOffset += 1
                guard let entry else {
                    skippedCount += 1
                    continue
                }
                switch entry.kind {
                case .text:
                    do {
                        guard let content = try content(for: entry.id, using: key),
                              case let .text(value) = content else {
                            skippedCount += 1
                            continue
                        }
                        if needle.isEmpty || value.localizedLowercase.contains(needle) {
                            items.append(.init(entry: entry, textPreview: String(value.prefix(240))))
                        }
                    } catch ClipboardRepositoryError.invalidCiphertext {
                        skippedCount += 1
                    }
                case .image:
                    if needle.isEmpty || "图片 image".contains(needle) {
                        items.append(.init(entry: entry, textPreview: nil))
                    }
                }
                if items.count == limit { break }
            }
            // 释放仓库 actor，让新查询可以进入；旧任务在下一批或返回前响应取消。
            await Task.yield()
            try Task.checkCancellation()
        }
        let hasMore = try hasHistoryMetadata(favoritesOnly: favoritesOnly, offset: scannedOffset)
        return .init(
            items: items,
            nextOffset: hasMore ? scannedOffset : nil,
            skippedUnreadableCount: skippedCount
        )
    }

    public func setFavorite(_ favorite: Bool, id: UUID) throws {
        try execute("UPDATE entries SET favorite=? WHERE id=?", int: favorite ? 1 : 0, text: id.uuidString)
        if !favorite {
            try trimOrdinaryHistory()
        }
    }
    public func delete(id: UUID) throws { try execute("DELETE FROM entries WHERE id=?", textOnly: id.uuidString) }
    public func clearOrdinaryHistory() throws { try executeRaw("DELETE FROM entries WHERE favorite=0") }
    public func clearFavorites() throws { try executeRaw("DELETE FROM entries WHERE favorite=1") }
    public func clearAll() throws { try executeRaw("DELETE FROM entries") }
    public func resetPluginData() throws { try clearAll(); try keyProvider.deleteKey(); try executeRaw("VACUUM") }

    public func search(text query: String, limit: Int = 100) async throws -> [(ClipboardEntry, String)] {
        try Task.checkCancellation()
        guard limit > 0 else { return [] }
        var result: [(ClipboardEntry, String)] = []
        var offset = 0
        while result.count < limit {
            let page = try await historyPage(query: query, offset: offset, limit: min(40, limit - result.count))
            for item in page.items where item.entry.kind == .text {
                try Task.checkCancellation()
                do {
                    if let content = try content(for: item.entry.id), case let .text(value) = content {
                        result.append((item.entry, value))
                    }
                } catch ClipboardRepositoryError.invalidCiphertext {
                    continue
                }
            }
            guard let nextOffset = page.nextOffset else { break }
            offset = nextOffset
        }
        return result
    }

    private func historyMetadataCount(favoritesOnly: Bool) throws -> Int {
        let sql = "SELECT COUNT(*) FROM entries" + (favoritesOnly ? " WHERE favorite=1" : "")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw storeError() }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw storeError() }
        return Int(sqlite3_column_int64(statement, 0))
    }

    private func historyMetadataBatch(favoritesOnly: Bool, offset: Int, limit: Int) throws -> [ClipboardEntry?] {
        let sql = "SELECT id,created,favorite,kind FROM entries"
            + (favoritesOnly ? " WHERE favorite=1" : "")
            + " ORDER BY created DESC,id DESC LIMIT ? OFFSET ?"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw storeError() }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(limit))
        sqlite3_bind_int64(statement, 2, Int64(offset))
        var rows: [ClipboardEntry?] = []
        while true {
            try Task.checkCancellation()
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return rows }
            guard step == SQLITE_ROW else { throw storeError() }
            guard let idText = sqlite3_column_text(statement, 0),
                  let id = UUID(uuidString: String(cString: idText)),
                  let kindText = sqlite3_column_text(statement, 3),
                  let kind = ClipboardEntry.Kind(rawValue: String(cString: kindText)) else {
                rows.append(nil)
                continue
            }
            rows.append(.init(
                id: id,
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)),
                kind: kind,
                isFavorite: sqlite3_column_int(statement, 2) != 0
            ))
        }
    }

    private func hasHistoryMetadata(favoritesOnly: Bool, offset: Int) throws -> Bool {
        let sql = "SELECT EXISTS(SELECT 1 FROM entries"
            + (favoritesOnly ? " WHERE favorite=1" : "")
            + " LIMIT 1 OFFSET ?)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw storeError() }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_int64(statement, 1, Int64(offset))
        guard sqlite3_step(statement) == SQLITE_ROW else { throw storeError() }
        return sqlite3_column_int(statement, 0) != 0
    }

    private func content(for id: UUID, using key: SymmetricKey) throws -> ClipboardContent? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT kind,payload FROM entries WHERE id=?", -1, &statement, nil) == SQLITE_OK else { throw storeError() }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_ROW, let kindText = sqlite3_column_text(statement, 0), let kind = ClipboardEntry.Kind(rawValue: String(cString: kindText)), let bytes = sqlite3_column_blob(statement, 1) else { return nil }
        let sealed = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
        let opened = try crypto.open(sealed, using: key)
        switch kind { case .text: return String(data: opened, encoding: .utf8).map(ClipboardContent.text); case .image: return .image(opened) }
    }

    /// 录制新内容所需的密钥：已有密钥直接复用；密钥缺失时，只有库里确实没有任何历史
    /// （全新安装或用户已主动清空）才允许新建。否则抛错交由上层提示，避免静默重建密钥
    /// 让既有历史永久不可解密。
    private func usableKeyForRecording() throws -> SymmetricKey {
        if let existing = try keyProvider.existingKey() { return existing }
        guard try entries().isEmpty else { throw ClipboardRepositoryError.keyUnavailable }
        return try keyProvider.loadOrCreateKey()
    }

    private func entry(fingerprint: String) throws -> ClipboardEntry? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT id,created,favorite,kind FROM entries WHERE fingerprint=?", -1, &statement, nil) == SQLITE_OK else { throw storeError() }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, fingerprint, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_ROW, let idText = sqlite3_column_text(statement, 0), let id = UUID(uuidString: String(cString: idText)), let kindText = sqlite3_column_text(statement, 3), let kind = ClipboardEntry.Kind(rawValue: String(cString: kindText)) else { return nil }
        return .init(id: id, createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 1)), kind: kind, isFavorite: sqlite3_column_int(statement, 2) != 0)
    }

    private func trimOrdinaryHistory() throws {
        try executeRaw("DELETE FROM entries WHERE id IN (SELECT id FROM entries WHERE favorite=0 ORDER BY created DESC LIMIT -1 OFFSET \(Self.ordinaryLimit))")
    }
    private func updateCreatedDate(_ date: Date, id: UUID) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "UPDATE entries SET created=? WHERE id=?", -1, &statement, nil) == SQLITE_OK else { throw storeError() }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, date.timeIntervalSince1970)
        sqlite3_bind_text(statement, 2, id.uuidString, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
    }
    private func executeRaw(_ sql: String) throws { guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw storeError() } }
    private func execute(_ sql: String, int: Int32, text: String) throws {
        var statement: OpaquePointer?; guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw storeError() }; defer { sqlite3_finalize(statement) }
        sqlite3_bind_int(statement, 1, int); sqlite3_bind_text(statement, 2, text, -1, SQLITE_TRANSIENT); guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
    }
    private func execute(_ sql: String, textOnly: String) throws {
        var statement: OpaquePointer?; guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw storeError() }; defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, textOnly, -1, SQLITE_TRANSIENT); guard sqlite3_step(statement) == SQLITE_DONE else { throw storeError() }
    }
    private func storeError() -> ClipboardRepositoryError { .corruptStore(database.flatMap { sqlite3_errmsg($0) }.map(String.init(cString:)) ?? "未知数据库错误") }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
