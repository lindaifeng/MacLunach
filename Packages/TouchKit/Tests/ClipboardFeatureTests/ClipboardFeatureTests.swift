import XCTest
import CryptoKit
import SQLite3
@testable import ClipboardFeature

final class ClipboardFeatureTests: XCTestCase {
    func testEncryptionRoundTripAndWrongKeyFails() throws {
        let crypto = ClipboardCrypto(), key = SymmetricKey(size: .bits256), data = Data("秘密".utf8)
        let sealed = try crypto.seal(data, using: key)
        XCTAssertNotEqual(sealed, data)
        XCTAssertEqual(try crypto.open(sealed, using: key), data)
        XCTAssertThrowsError(try crypto.open(sealed, using: SymmetricKey(size: .bits256)))
    }

    func testDedupLimitFavoritesClearAndSearch() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("clipboard.sqlite")
        let provider = TestKeyProvider()
        let repo = try EncryptedClipboardRepository(databaseURL: temp, keyProvider: provider)
        let first = try await repo.record(.text("重复"), at: Date(timeIntervalSince1970: 0))
        let duplicateDate = Date(timeIntervalSince1970: 0.5)
        let duplicate = try await repo.record(.text("重复"), at: duplicateDate)
        XCTAssertEqual(first.id, duplicate.id)
        try await repo.setFavorite(true, id: first.id)
        for index in 0..<105 { _ = try await repo.record(.text("text-\(index)"), at: Date(timeIntervalSince1970: Double(index + 1))) }
        let entries = try await repo.entries()
        XCTAssertEqual(entries.filter { !$0.isFavorite }.count, 100)
        XCTAssertTrue(entries.contains { $0.id == first.id && $0.isFavorite })
        let searchResults = try await repo.search(text: "text-104")
        XCTAssertEqual(searchResults.first?.1, "text-104")
        try await repo.clearOrdinaryHistory()
        let entriesAfterClearing = try await repo.entries()
        XCTAssertEqual(entriesAfterClearing, [ClipboardEntry(id: first.id, createdAt: duplicateDate, kind: .text, isFavorite: true)])
    }

    func testRecordingDuplicateRefreshesItsTimestampWithoutCreatingAnotherEntry() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("clipboard.sqlite")
        let repository = try EncryptedClipboardRepository(databaseURL: databaseURL, keyProvider: TestKeyProvider())
        let firstDate = Date(timeIntervalSince1970: 1)
        let latestDate = Date(timeIntervalSince1970: 2)

        let first = try await repository.record(.text("验证码 123456"), at: firstDate)
        let duplicate = try await repository.record(.text("验证码 123456"), at: latestDate)

        XCTAssertEqual(duplicate.id, first.id)
        XCTAssertEqual(duplicate.createdAt, latestDate)
        let entries = try await repository.entries()
        XCTAssertEqual(entries, [
            ClipboardEntry(id: first.id, createdAt: latestDate, kind: .text, isFavorite: false)
        ])
    }

    func testOrdinaryLimitExcludesFavoritesAndAppliesAgainWhenUnfavoriting() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("clipboard.sqlite")
        let repository = try EncryptedClipboardRepository(
            databaseURL: databaseURL,
            keyProvider: TestKeyProvider()
        )
        let favorite = try await repository.record(
            .text("需要永久保留"),
            at: Date(timeIntervalSince1970: 1)
        )
        try await repository.setFavorite(true, id: favorite.id)

        var newestOrdinaryID: UUID?
        var oldestOrdinaryID: UUID?
        for index in 0...EncryptedClipboardRepository.ordinaryLimit {
            let entry = try await repository.record(
                .text("普通历史-\(index)"),
                at: Date(timeIntervalSince1970: Double(index + 2))
            )
            if index == 0 { oldestOrdinaryID = entry.id }
            newestOrdinaryID = entry.id
        }

        let retainedEntries = try await repository.entries()
        XCTAssertEqual(retainedEntries.filter { !$0.isFavorite }.count, 100)
        XCTAssertEqual(retainedEntries.filter(\.isFavorite).map(\.id), [favorite.id])
        XCTAssertEqual(retainedEntries.count, 101)
        XCTAssertFalse(retainedEntries.contains { $0.id == oldestOrdinaryID })
        XCTAssertTrue(retainedEntries.contains { $0.id == newestOrdinaryID })
        let retainedFavoriteContent = try await repository.content(for: favorite.id)
        XCTAssertEqual(retainedFavoriteContent, .text("需要永久保留"))

        try await repository.setFavorite(false, id: favorite.id)

        let entriesAfterUnfavoriting = try await repository.entries()
        XCTAssertEqual(entriesAfterUnfavoriting.count, 100)
        XCTAssertTrue(entriesAfterUnfavoriting.allSatisfy { !$0.isFavorite })
        XCTAssertFalse(entriesAfterUnfavoriting.contains { $0.id == favorite.id })
        let unfavoritedContent = try await repository.content(for: favorite.id)
        XCTAssertNil(unfavoritedContent)
    }

    func testReadableHistoryRetainsEntriesThatCannotBeDecrypted() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("clipboard.sqlite")
        let provider = RotatingTestKeyProvider()
        let repository = try EncryptedClipboardRepository(databaseURL: databaseURL, keyProvider: provider)
        let unreadable = try await repository.record(.text("旧密文"), at: Date(timeIntervalSince1970: 1))

        provider.rotateKey()
        let readable = try await repository.record(.text("可恢复记录"), at: Date(timeIntervalSince1970: 2))

        let history = try await repository.readableHistory()

        XCTAssertEqual(history.entries.map(\.entry.id), [readable.id])
        XCTAssertEqual(history.entries.first?.content, .text("可恢复记录"))
        XCTAssertEqual(history.skippedUnreadableCount, 1)
        XCTAssertFalse(history.isKeyMissingWithRetainedHistory)
        // 读不出的记录只跳过、不删除，等待用户决定如何处理。
        let retainedEntries = try await repository.entries()
        XCTAssertEqual(retainedEntries.map(\.id), [readable.id, unreadable.id])
    }

    func testMissingKeyRetainsHistoryWithoutRecreatingKey() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("clipboard.sqlite")
        let provider = RemovableTestKeyProvider()
        let repository = try EncryptedClipboardRepository(databaseURL: databaseURL, keyProvider: provider)
        let recorded = try await repository.record(.text("钥匙串即将丢失"), at: Date(timeIntervalSince1970: 1))

        provider.removeKey()

        // 密钥缺失：历史原样保留，既不新建密钥也不删除记录。
        let history = try await repository.readableHistory()
        XCTAssertTrue(history.entries.isEmpty)
        XCTAssertEqual(history.skippedUnreadableCount, 1)
        XCTAssertTrue(history.isKeyMissingWithRetainedHistory)
        let retainedAfterMissingKey = try await repository.entries()
        XCTAssertEqual(retainedAfterMissingKey.map(\.id), [recorded.id])

        // 密钥缺失且仍有历史时，录制新内容必须失败，而不是静默重建密钥。
        do {
            _ = try await repository.record(.text("新内容"), at: Date(timeIntervalSince1970: 2))
            XCTFail("密钥缺失时应拒绝录制，避免既有历史永久失效")
        } catch ClipboardRepositoryError.keyUnavailable {
            // 预期路径
        }
        let retainedAfterRejectedRecord = try await repository.entries()
        XCTAssertEqual(retainedAfterRejectedRecord.map(\.id), [recorded.id])

        // 密钥恢复后历史重新可读。
        provider.restoreKey()
        let restored = try await repository.readableHistory()
        XCTAssertEqual(restored.entries.map(\.entry.id), [recorded.id])
        XCTAssertEqual(restored.entries.first?.content, .text("钥匙串即将丢失"))
        XCTAssertFalse(restored.isKeyMissingWithRetainedHistory)
    }

    func testRecordingCreatesKeyOnlyWhenStoreIsEmpty() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("clipboard.sqlite")
        let provider = RemovableTestKeyProvider()
        let repository = try EncryptedClipboardRepository(databaseURL: databaseURL, keyProvider: provider)

        let first = try await repository.record(.text("全新安装"), at: Date(timeIntervalSince1970: 1))

        XCTAssertNotNil(provider.storedKey)
        let recordedAfterFirstUse = try await repository.entries()
        XCTAssertEqual(recordedAfterFirstUse.map(\.id), [first.id])

        try await repository.clearAll()
        provider.removeKey()
        _ = try await repository.record(.text("用户已清空"), at: Date(timeIntervalSince1970: 2))
        XCTAssertNotNil(provider.storedKey)
    }

    func testSearchSkipsEntriesThatCannotBeDecrypted() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("clipboard.sqlite")
        let provider = RotatingTestKeyProvider()
        let repository = try EncryptedClipboardRepository(databaseURL: databaseURL, keyProvider: provider)
        _ = try await repository.record(.text("旧搜索记录"), at: Date(timeIntervalSince1970: 1))

        provider.rotateKey()
        let readable = try await repository.record(.text("当前搜索记录"), at: Date(timeIntervalSince1970: 2))

        let results = try await repository.search(text: "搜索")

        XCTAssertEqual(results.map(\.0.id), [readable.id])
        XCTAssertEqual(results.map(\.1), ["当前搜索记录"])
    }

    func testHistoryPagesKeepBoundedPreviewsAndStableOrderingAtEqualDates() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("clipboard.sqlite")
        let repository = try EncryptedClipboardRepository(databaseURL: databaseURL, keyProvider: TestKeyProvider())
        var recorded: [ClipboardEntry] = []
        for index in 0..<80 {
            recorded.append(try await repository.record(
                .text(String(repeating: "长", count: 300) + "-\(index)"),
                at: Date(timeIntervalSince1970: 1)
            ))
        }

        let first = try await repository.historyPage()
        let second = try await repository.historyPage(offset: try XCTUnwrap(first.nextOffset))

        XCTAssertEqual(first.items.count, 40)
        XCTAssertEqual(first.nextOffset, 40)
        XCTAssertEqual(second.items.count, 40)
        XCTAssertNil(second.nextOffset, "最后一页恰好满额时不能产生虚假的下一页")
        let expected = recorded.sorted { $0.id.uuidString > $1.id.uuidString }.map(\.id)
        XCTAssertEqual((first.items + second.items).map(\.entry.id), expected)
        XCTAssertTrue((first.items + second.items).allSatisfy { $0.textPreview == String(repeating: "长", count: 240) })
    }

    func testHistoryPageSearchScansPastMoreThanOneHundredFavoritesWithoutLosingMatches() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("clipboard.sqlite")
        let repository = try EncryptedClipboardRepository(databaseURL: databaseURL, keyProvider: TestKeyProvider())
        var expectedMatches: [UUID] = []
        var oldestEntry: ClipboardEntry?
        let fullOldestText = String(repeating: "前", count: 300) + "命中最旧收藏"
        for index in 0..<125 {
            let text = index == 0 ? fullOldestText : (index.isMultiple(of: 31) ? "命中-\(index)" : "普通收藏-\(index)")
            let entry = try await repository.record(.text(text), at: Date(timeIntervalSince1970: Double(index)))
            try await repository.setFavorite(true, id: entry.id)
            if index.isMultiple(of: 31) { expectedMatches.append(entry.id) }
            if index == 0 { oldestEntry = entry }
        }
        _ = try await repository.record(.text("命中非收藏"), at: Date(timeIntervalSince1970: 200))

        let first = try await repository.historyPage(query: "命中", favoritesOnly: true, limit: 2)
        let second = try await repository.historyPage(
            query: "命中", favoritesOnly: true, offset: try XCTUnwrap(first.nextOffset), limit: 2
        )
        let third = try await repository.historyPage(
            query: "命中", favoritesOnly: true, offset: try XCTUnwrap(second.nextOffset), limit: 2
        )

        XCTAssertEqual(first.nextOffset, 32, "偏移应包含已扫描但不匹配的元数据")
        XCTAssertEqual(second.nextOffset, 94)
        XCTAssertNil(third.nextOffset)
        XCTAssertEqual((first.items + second.items + third.items).map(\.entry.id), Array(expectedMatches.reversed()))
        XCTAssertTrue((first.items + second.items + third.items).allSatisfy(\.entry.isFavorite))
        XCTAssertEqual(third.items.first?.textPreview, String(repeating: "前", count: 240))

        let fullTextResults = try await repository.search(text: "最旧收藏", limit: 1)
        XCTAssertEqual(fullTextResults.map(\.0.id), [try XCTUnwrap(oldestEntry).id])
        XCTAssertEqual(fullTextResults.map(\.1), [fullOldestText])
    }

    func testImageSummaryNeverDecryptsPayloadAndUnreadableTextIsRetained() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("clipboard.sqlite")
        let repository = try EncryptedClipboardRepository(databaseURL: databaseURL, keyProvider: TestKeyProvider())
        let unreadableText = try await repository.record(.text("坏文本"), at: Date(timeIntervalSince1970: 1))
        let readableText = try await repository.record(.text("正常文字"), at: Date(timeIntervalSince1970: 2))
        let image = try await repository.record(.image(Data([1, 2, 3])), at: Date(timeIntervalSince1970: 3))
        try corruptPayload(id: unreadableText.id, databaseURL: databaseURL)
        try corruptPayload(id: image.id, databaseURL: databaseURL)

        let page = try await repository.historyPage()
        let imagePage = try await repository.historyPage(query: "IMAGE")
        let textPage = try await repository.historyPage(query: "正常")

        XCTAssertEqual(page.items.map(\.entry.id), [image.id, readableText.id])
        XCTAssertNil(page.items.first?.textPreview)
        XCTAssertEqual(page.skippedUnreadableCount, 1, "图片密文不应在摘要读取时被解密或计为坏记录")
        XCTAssertEqual(imagePage.items.map(\.entry.id), [image.id])
        XCTAssertEqual(textPage.items.map(\.entry.id), [readableText.id])
        XCTAssertNil(page.nextOffset)
        let retained = try await repository.entries()
        XCTAssertEqual(Set(retained.map(\.id)), Set([image.id, readableText.id, unreadableText.id]))
        do {
            _ = try await repository.content(for: image.id)
            XCTFail("按需读取图片时应仍能观察到原有坏密文")
        } catch ClipboardRepositoryError.invalidCiphertext {}
    }

    func testHistoryPageMissingKeyRetainsRecordsWithoutCreatingAnotherKey() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("clipboard.sqlite")
        let provider = RemovableTestKeyProvider()
        let repository = try EncryptedClipboardRepository(databaseURL: databaseURL, keyProvider: provider)
        let text = try await repository.record(.text("保留文字"), at: Date(timeIntervalSince1970: 1))
        let image = try await repository.record(.image(Data([3, 2, 1])), at: Date(timeIntervalSince1970: 2))
        provider.removeKey()

        let missingKeyPage = try await repository.historyPage()

        XCTAssertTrue(missingKeyPage.items.isEmpty)
        XCTAssertNil(missingKeyPage.nextOffset)
        XCTAssertEqual(missingKeyPage.skippedUnreadableCount, 2)
        XCTAssertTrue(missingKeyPage.isKeyMissingWithRetainedHistory)
        XCTAssertNil(provider.storedKey)
        XCTAssertEqual(provider.loadOrCreateCount, 0)
        let retained = try await repository.entries()
        XCTAssertEqual(retained.map(\.id), [image.id, text.id])

        provider.restoreKey()
        let restoredPage = try await repository.historyPage()
        XCTAssertEqual(restoredPage.items.map(\.entry.id), [image.id, text.id])
        XCTAssertFalse(restoredPage.isKeyMissingWithRetainedHistory)
    }

    func testHistoryPageAndReadableHistoryCheckCancellationBeforeReadingEachEntry() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("clipboard.sqlite")
        let provider = TestKeyProvider()
        let originalRepository = try EncryptedClipboardRepository(databaseURL: databaseURL, keyProvider: provider)
        let entry = try await originalRepository.record(.text("取消读取"))
        let repository = try EncryptedClipboardRepository(
            databaseURL: databaseURL,
            keyProvider: CancellingReadKeyProvider(key: provider.key)
        )

        // 密钥已取得但尚未读记录时取消当前子任务，时序不依赖 sleep 或调度速度。
        let pageTask = Task { try await repository.historyPage() }
        do {
            _ = try await pageTask.value
            XCTFail("分页应传播取消")
        } catch is CancellationError {}
        let historyTask = Task { try await repository.readableHistory() }
        do {
            _ = try await historyTask.value
            XCTFail("兼容读取接口应传播取消")
        } catch is CancellationError {}
        let searchTask = Task { try await repository.search(text: "取消") }
        do {
            _ = try await searchTask.value
            XCTFail("文字搜索应传播取消")
        } catch is CancellationError {}

        let retained = try await originalRepository.entries()
        XCTAssertEqual(retained.map(\.id), [entry.id])
    }

    private func corruptPayload(id: UUID, databaseURL: URL) throws {
        var database: OpaquePointer?
        guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK else {
            throw ClipboardRepositoryError.corruptStore("测试无法打开数据库")
        }
        defer { sqlite3_close(database) }
        let sql = "UPDATE entries SET payload=x'00' WHERE id='\(id.uuidString)'"
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw ClipboardRepositoryError.corruptStore("测试无法修改密文")
        }
    }

    func testWritebackGateConsumesOnlyOneMatchingEvent() async {
        let gate = ClipboardWritebackGate(); await gate.markWriteback(fingerprint: "x")
        let ignoresMismatchedFingerprint = await gate.shouldIgnore(fingerprint: "y")
        let ignoresMatchingFingerprint = await gate.shouldIgnore(fingerprint: "x")
        let ignoresConsumedFingerprint = await gate.shouldIgnore(fingerprint: "x")
        XCTAssertFalse(ignoresMismatchedFingerprint)
        XCTAssertTrue(ignoresMatchingFingerprint)
        XCTAssertFalse(ignoresConsumedFingerprint)
    }
}
private final class TestKeyProvider: ClipboardKeyProviding, @unchecked Sendable {
    let key = SymmetricKey(size: .bits256)
    func loadOrCreateKey() throws -> SymmetricKey { key }
    func deleteKey() throws {}
}

/// 可模拟「钥匙串条目被抹掉」的提供者：`existingKey()` 返回 `nil`，但按下 `loadOrCreateKey()`
/// 仍能生成新密钥，用来验证仓库不会静默重建密钥。
private final class RemovableTestKeyProvider: ClipboardKeyProviding, @unchecked Sendable {
    private(set) var storedKey: SymmetricKey? = SymmetricKey(size: .bits256)
    private(set) var loadOrCreateCount = 0
    private var removedKey: SymmetricKey?

    func existingKey() throws -> SymmetricKey? { storedKey }

    func loadOrCreateKey() throws -> SymmetricKey {
        loadOrCreateCount += 1
        if let storedKey { return storedKey }
        let created = removedKey ?? SymmetricKey(size: .bits256)
        storedKey = created
        removedKey = nil
        return created
    }

    func deleteKey() throws { storedKey = nil; removedKey = nil }
    /// 模拟钥匙串条目被抹掉（但用户之后仍可能把原密钥恢复回来）。
    func removeKey() { removedKey = storedKey; storedKey = nil }
    func restoreKey() { storedKey = removedKey; removedKey = nil }
}

private struct CancellingReadKeyProvider: ClipboardKeyProviding {
    let key: SymmetricKey

    func existingKey() throws -> SymmetricKey? {
        withUnsafeCurrentTask { $0?.cancel() }
        return key
    }

    func loadOrCreateKey() throws -> SymmetricKey { key }
    func deleteKey() throws {}
}

private final class RotatingTestKeyProvider: ClipboardKeyProviding, @unchecked Sendable {
    private var key = SymmetricKey(size: .bits256)

    func loadOrCreateKey() throws -> SymmetricKey { key }
    func deleteKey() throws {}
    func rotateKey() { key = SymmetricKey(size: .bits256) }
}
