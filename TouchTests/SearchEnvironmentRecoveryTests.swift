import Foundation
import TouchCore
import XCTest
@testable import 触达

private struct EmptyApplicationDiscoverer: ApplicationDiscovering {
    func discoverApplications() async -> [ApplicationRecord] { [] }
}

private struct NoopApplicationLauncher: ApplicationLaunching {
    func openApplication(at url: URL) async throws {}
}

private actor ControlledStoreOpener {
    private let onOpen: @Sendable (Int) -> Void
    private var pendingOpens: [CheckedContinuation<FileIndexStore, Error>] = []
    private(set) var openCount = 0

    init(onOpen: @escaping @Sendable (Int) -> Void) {
        self.onOpen = onOpen
    }

    func open(at url: URL) async throws -> FileIndexStore {
        openCount += 1
        return try await withCheckedThrowingContinuation { continuation in
            pendingOpens.append(continuation)
            onOpen(openCount)
        }
    }

    func complete(with result: Result<FileIndexStore, Error>) {
        let continuations = pendingOpens
        pendingOpens.removeAll()
        for continuation in continuations { continuation.resume(with: result) }
    }
}

private enum StoreOpeningFailure: LocalizedError {
    case unavailable

    var errorDescription: String? { "测试数据库打开失败" }
}

@MainActor
private final class MonitorSpy: SearchEventMonitoring {
    private(set) var startedRoots: [[URL]] = []
    private(set) var stopCount = 0
    private var handler: (@Sendable (FileIndexEvent) -> Void)?
    var onStart: (() -> Void)?

    func start(roots: [URL], handler: @escaping @Sendable (FileIndexEvent) -> Void) {
        startedRoots.append(roots)
        self.handler = handler
        onStart?()
    }

    func stop() {
        stopCount += 1
        handler = nil
    }

    func emit(_ event: FileIndexEvent) {
        handler?(event)
    }
}

@MainActor
private final class RootPersistenceSpy: SearchRootPersisting {
    var loadedRoots: [URL]
    private(set) var savedRoots: [[URL]] = []

    init(loadedRoots: [URL]) { self.loadedRoots = loadedRoots }
    func loadRoots(defaults: [URL]) -> [URL] { loadedRoots.isEmpty ? defaults : loadedRoots }
    func saveRoots(_ roots: [URL]) { savedRoots.append(roots) }
}

@MainActor
final class SearchEnvironmentRecoveryTests: XCTestCase {
    func testPrepareScansInBackgroundAndStartsEventMonitor() async throws {
        let fixture = try makeFixture()
        try Data("hello".utf8).write(to: fixture.root.appendingPathComponent("note.txt"))

        await fixture.environment.prepare()
        try await waitUntil { fixture.environment.diagnostics.status == .ready }

        let count = try await fixture.environment.fileIndexStore?.recordCount()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(fixture.monitor.startedRoots.last, [fixture.root])
    }

    func testRebuildStopsMonitorReplacesDatabaseAndPrunesRecoveryCopies() async throws {
        let fixture = try makeFixture()
        try Data("hello".utf8).write(to: fixture.root.appendingPathComponent("note.txt"))
        await fixture.environment.rebuildIndex()
        let stopCountBeforeSecondRebuild = fixture.monitor.stopCount

        await fixture.environment.rebuildIndex()

        XCTAssertGreaterThan(fixture.monitor.stopCount, stopCountBeforeSecondRebuild)
        XCTAssertEqual(fixture.monitor.startedRoots.last, [fixture.root])
        let isolated = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
            .filter { $0.hasPrefix("file-index.recovery-") }
        // 成功重建按既有保留策略清理恢复副本，不能要求旧副本长期残留。
        XCTAssertTrue(isolated.isEmpty)
        let count = try await fixture.environment.fileIndexStore?.recordCount()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(fixture.environment.diagnostics.status, .ready)
    }

    func testRemovingRootDeletesOnlyItsRecordsAndPersistsRemainingRoots() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TouchEnvironmentRemove-\(UUID().uuidString)", isDirectory: true)
        let firstRoot = directory.appendingPathComponent("First", isDirectory: true)
        let secondRoot = directory.appendingPathComponent("Second", isDirectory: true)
        try FileManager.default.createDirectory(at: firstRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: true)
        try Data("b".utf8).write(to: secondRoot.appendingPathComponent("b.txt"))
        let databaseURL = directory.appendingPathComponent("file-index.sqlite")
        let store = try FileIndexStore(databaseURL: databaseURL)
        try await store.upsert([
            record(path: firstRoot.appendingPathComponent("a.txt"), root: firstRoot),
            record(path: secondRoot.appendingPathComponent("b.txt"), root: secondRoot)
        ])
        let persistence = RootPersistenceSpy(loadedRoots: [firstRoot, secondRoot])
        let environment = SearchEnvironment(
            applicationCatalog: catalog(),
            fileIndexStore: store,
            roots: [firstRoot, secondRoot],
            databaseURL: databaseURL,
            eventMonitor: MonitorSpy(),
            rootPersistence: persistence
        )

        await environment.removeRoot(at: 0)

        let removedRecords = try await store.search("a", limit: 10)
        let remainingNames = try await store.search("b", limit: 10).map(\.fileName)
        XCTAssertTrue(removedRecords.isEmpty)
        XCTAssertEqual(remainingNames, ["b.txt"])
        XCTAssertEqual(persistence.savedRoots.last, [secondRoot])
    }

    func testFileEventsIncrementallyInsertAndDeleteChangedPath() async throws {
        let fixture = try makeFixture()
        await fixture.environment.prepare()
        try await waitUntil { fixture.environment.diagnostics.status == .ready }
        let file = fixture.root.appendingPathComponent("event-note.txt")
        try Data("event".utf8).write(to: file)

        fixture.monitor.emit(.changed(file))
        try await waitUntil {
            try await fixture.environment.fileIndexStore?.search("event-note", limit: 10).count == 1
        }

        try FileManager.default.removeItem(at: file)
        fixture.monitor.emit(.changed(file))
        try await waitUntil {
            try await fixture.environment.fileIndexStore?.search("event-note", limit: 10).isEmpty == true
        }
    }

    func testStartupReconciliationRepairsChangesMadeWhileAppWasNotRunning() async throws {
        let fixture = try makeFixture()
        let staleURL = fixture.root.appendingPathComponent("stale.txt")
        try await fixture.environment.fileIndexStore?.upsert([record(path: staleURL, root: fixture.root)])
        let freshURL = fixture.root.appendingPathComponent("fresh.txt")
        try Data("fresh".utf8).write(to: freshURL)

        await fixture.environment.prepare()

        try await waitUntil {
            let fresh = try await fixture.environment.fileIndexStore?.search("fresh", limit: 10).count == 1
            let stale = try await fixture.environment.fileIndexStore?.search("stale", limit: 10).isEmpty == true
            return fresh && stale
        }
        XCTAssertEqual(fixture.monitor.startedRoots.last, [fixture.root])
    }

    func testRescanRequiredOnlyReconcilesAffectedRoot() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TouchEnvironmentAffectedRoots-\(UUID().uuidString)", isDirectory: true)
        let firstRoot = directory.appendingPathComponent("First", isDirectory: true)
        let secondRoot = directory.appendingPathComponent("Second", isDirectory: true)
        try FileManager.default.createDirectory(at: firstRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("file-index.sqlite")
        let store = try FileIndexStore(databaseURL: databaseURL)
        try await store.upsert([
            record(path: firstRoot.appendingPathComponent("old-first.txt"), root: firstRoot),
            record(path: secondRoot.appendingPathComponent("old-second.txt"), root: secondRoot)
        ])
        try Data("new".utf8).write(to: firstRoot.appendingPathComponent("new-first.txt"))
        try Data("new".utf8).write(to: secondRoot.appendingPathComponent("new-second.txt"))
        let monitor = MonitorSpy()
        let environment = SearchEnvironment(
            applicationCatalog: catalog(),
            fileIndexStore: store,
            roots: [firstRoot, secondRoot],
            databaseURL: databaseURL,
            eventMonitor: monitor,
            rootPersistence: RootPersistenceSpy(loadedRoots: [firstRoot, secondRoot])
        )
        await environment.handle(event: .rescanRequired(firstRoot.appendingPathComponent("nested")))

        try await waitUntil { try await store.search("new-first", limit: 10).count == 1 }
        let oldFirst = try await store.search("old-first", limit: 10)
        let oldSecond = try await store.search("old-second", limit: 10)
        let newSecond = try await store.search("new-second", limit: 10)
        XCTAssertTrue(oldFirst.isEmpty)
        XCTAssertEqual(oldSecond.count, 1)
        XCTAssertTrue(newSecond.isEmpty)
    }

    func testDeletedFolderEventRemovesAllDescendants() async throws {
        let fixture = try makeFixture()
        let folder = fixture.root.appendingPathComponent("Folder", isDirectory: true)
        let nested = folder.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let first = folder.appendingPathComponent("first.txt")
        let second = nested.appendingPathComponent("second.txt")
        try Data().write(to: first)
        try Data().write(to: second)
        try await fixture.environment.fileIndexStore?.upsert([
            record(path: folder, root: fixture.root),
            record(path: first, root: fixture.root),
            record(path: nested, root: fixture.root),
            record(path: second, root: fixture.root)
        ])

        try FileManager.default.removeItem(at: folder)
        await fixture.environment.handle(event: .changed(folder))

        let firstIsGone = try await fixture.environment.fileIndexStore?.search("first", limit: 10).isEmpty == true
        let secondIsGone = try await fixture.environment.fileIndexStore?.search("second", limit: 10).isEmpty == true
        XCTAssertTrue(firstIsGone)
        XCTAssertTrue(secondIsGone)
    }

    func testAddingRootPersistsItAndRestartsMonitorWithAllRoots() async throws {
        let fixture = try makeFixture()
        await fixture.environment.prepare()
        try await waitUntil { fixture.environment.diagnostics.status == .ready }
        let addedRoot = fixture.directory.appendingPathComponent("Added", isDirectory: true)
        try FileManager.default.createDirectory(at: addedRoot, withIntermediateDirectories: true)
        try Data().write(to: addedRoot.appendingPathComponent("added.txt"))
        let persistence = RootPersistenceSpy(loadedRoots: [fixture.root])
        let monitor = MonitorSpy()
        let environment = SearchEnvironment(
            applicationCatalog: catalog(),
            fileIndexStore: try FileIndexStore.temporary(),
            roots: [fixture.root],
            eventMonitor: monitor,
            rootPersistence: persistence
        )

        await environment.addRoot(addedRoot)

        let addedResults = try await environment.fileIndexStore?.search("added", limit: 10)
        XCTAssertEqual(persistence.savedRoots.last, [fixture.root, addedRoot])
        XCTAssertEqual(monitor.startedRoots.last, [fixture.root, addedRoot])
        XCTAssertEqual(addedResults?.count, 1)
    }

    func testAddingParentRootCoalescesPreviouslyConfiguredDescendant() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TouchEnvironmentOverlappingRoots-\(UUID().uuidString)", isDirectory: true)
        let parent = directory.appendingPathComponent("Parent", isDirectory: true)
        let child = parent.appendingPathComponent("Child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let liveFile = child.appendingPathComponent("live.txt")
        let staleFile = child.appendingPathComponent("stale.txt")
        try Data().write(to: liveFile)
        try Data().write(to: staleFile)
        let persistence = RootPersistenceSpy(loadedRoots: [child])
        let monitor = MonitorSpy()
        let store = try FileIndexStore.temporary()
        try await store.upsert([
            record(path: liveFile, root: child),
            record(path: staleFile, root: child)
        ])
        try FileManager.default.removeItem(at: staleFile)
        let environment = SearchEnvironment(
            applicationCatalog: catalog(),
            fileIndexStore: store,
            roots: [child],
            eventMonitor: monitor,
            rootPersistence: persistence
        )

        await environment.addRoot(parent)

        XCTAssertEqual(environment.diagnostics.roots, [parent])
        XCTAssertEqual(persistence.savedRoots.last, [parent])
        XCTAssertEqual(monitor.startedRoots.last, [parent])
        let liveResults = try await store.search("live", limit: 10)
        let staleResults = try await store.search("stale", limit: 10)
        XCTAssertEqual(liveResults.count, 1)
        XCTAssertEqual(liveResults.first?.rootPath, parent.resolvingSymlinksInPath().path)
        XCTAssertTrue(staleResults.isEmpty)
    }

    func testAddingDescendantOfConfiguredRootIsANoOp() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TouchEnvironmentRedundantRoot-\(UUID().uuidString)", isDirectory: true)
        let parent = directory.appendingPathComponent("Parent", isDirectory: true)
        let child = parent.appendingPathComponent("Child", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let file = child.appendingPathComponent("owned-by-parent.txt")
        try Data().write(to: file)
        let store = try FileIndexStore.temporary()
        try await store.upsert([record(path: file, root: parent)])
        let persistence = RootPersistenceSpy(loadedRoots: [parent])
        let monitor = MonitorSpy()
        let environment = SearchEnvironment(
            applicationCatalog: catalog(),
            fileIndexStore: store,
            roots: [parent],
            eventMonitor: monitor,
            rootPersistence: persistence
        )

        await environment.addRoot(child)

        XCTAssertEqual(environment.diagnostics.roots, [parent])
        XCTAssertTrue(persistence.savedRoots.isEmpty)
        XCTAssertTrue(monitor.startedRoots.isEmpty)
        let results = try await store.search("owned-by-parent", limit: 10)
        XCTAssertEqual(results.first?.rootPath, parent.resolvingSymlinksInPath().path)
    }

    func testLazyStorePreparationDefersDatabaseCreationUntilFirstUse() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TouchEnvironmentLazyStore-\(UUID().uuidString)", isDirectory: true)
        let root = directory.appendingPathComponent("Root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("file-index.sqlite")
        let environment = SearchEnvironment(
            applicationCatalog: catalog(),
            fileIndexStore: nil,
            roots: [root],
            databaseURL: databaseURL,
            eventMonitor: MonitorSpy(),
            rootPersistence: RootPersistenceSpy(loadedRoots: [root]),
            opensStoreLazily: true
        )

        // 构造阶段不得同步建库：AppDelegate 用属性初始化器构造 SearchEnvironment，
        // 大库首次迁移会冻结启动。
        XCTAssertNil(environment.fileIndexStore)
        XCTAssertFalse(FileManager.default.fileExists(atPath: databaseURL.path))

        await environment.prepareFileIndex()
        try await waitUntil { environment.diagnostics.status == .ready }

        XCTAssertNotNil(environment.fileIndexStore)
        XCTAssertTrue(FileManager.default.fileExists(atPath: databaseURL.path))
    }

    func testOverlappingLazyPreparationsShareOpeningAndStartIndexingOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TouchEnvironmentOverlappingOpen-\(UUID().uuidString)", isDirectory: true)
        let root = directory.appendingPathComponent("Root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: root.appendingPathComponent("note.txt"))
        let databaseURL = directory.appendingPathComponent("file-index.sqlite")
        let openingStarted = expectation(description: "首次数据库打开已挂起")
        let secondPreparationStarted = expectation(description: "第二次准备已进入")
        let monitoringStarted = expectation(description: "首次扫描完成并开始监听")
        let opener = ControlledStoreOpener { _ in openingStarted.fulfill() }
        let monitor = MonitorSpy()
        monitor.onStart = { monitoringStarted.fulfill() }
        let environment = SearchEnvironment(
            applicationCatalog: catalog(),
            fileIndexStore: nil,
            roots: [root],
            databaseURL: databaseURL,
            eventMonitor: monitor,
            opensStoreLazily: true,
            fileIndexStoreOpener: { try await opener.open(at: $0) }
        )

        let firstPreparation = Task { await environment.prepareFileIndex() }
        await fulfillment(of: [openingStarted], timeout: 3)
        var secondPreparationFinished = false
        let secondPreparation = Task {
            secondPreparationStarted.fulfill()
            await environment.prepareFileIndex()
            secondPreparationFinished = true
        }
        await fulfillment(of: [secondPreparationStarted], timeout: 3)

        // 同一 MainActor 上第二次调用已进入；开库 continuation 放行前不能越过等待。
        XCTAssertFalse(secondPreparationFinished)
        XCTAssertNil(environment.fileIndexStore)
        XCTAssertEqual(environment.diagnostics.status, .waiting)
        let openCountWhileWaiting = await opener.openCount
        XCTAssertEqual(openCountWhileWaiting, 1)

        await opener.complete(with: .success(try FileIndexStore(databaseURL: databaseURL)))
        await firstPreparation.value
        await secondPreparation.value
        await fulfillment(of: [monitoringStarted], timeout: 3)

        let openCount = await opener.openCount
        let recordCount = try await environment.fileIndexStore?.recordCount()
        XCTAssertEqual(openCount, 1)
        XCTAssertEqual(recordCount, 1)
        XCTAssertEqual(environment.diagnostics.status, .ready)
        XCTAssertEqual(monitor.startedRoots, [[root]])
    }

    func testFailedLazyOpeningReportsErrorAndRetriesOnNextPreparation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TouchEnvironmentRetryOpen-\(UUID().uuidString)", isDirectory: true)
        let root = directory.appendingPathComponent("Root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: root.appendingPathComponent("note.txt"))
        let databaseURL = directory.appendingPathComponent("file-index.sqlite")
        let firstOpeningStarted = expectation(description: "首次数据库打开已挂起")
        let retryOpeningStarted = expectation(description: "失败后重新打开数据库")
        let monitoringStarted = expectation(description: "恢复后完成扫描并开始监听")
        let opener = ControlledStoreOpener { attempt in
            if attempt == 1 { firstOpeningStarted.fulfill() }
            if attempt == 2 { retryOpeningStarted.fulfill() }
        }
        let monitor = MonitorSpy()
        monitor.onStart = { monitoringStarted.fulfill() }
        let environment = SearchEnvironment(
            applicationCatalog: catalog(),
            fileIndexStore: nil,
            roots: [root],
            databaseURL: databaseURL,
            eventMonitor: monitor,
            opensStoreLazily: true,
            fileIndexStoreOpener: { try await opener.open(at: $0) }
        )

        let firstPreparation = Task { await environment.prepareFileIndex() }
        await fulfillment(of: [firstOpeningStarted], timeout: 3)
        await opener.complete(with: .failure(StoreOpeningFailure.unavailable))
        await firstPreparation.value

        XCTAssertNil(environment.fileIndexStore)
        XCTAssertTrue(monitor.startedRoots.isEmpty)
        guard case let .unavailable(message) = environment.diagnostics.status else {
            return XCTFail("开库失败后应显示可诊断状态")
        }
        XCTAssertTrue(message.contains("测试数据库打开失败"))

        let retryPreparation = Task { await environment.prepareFileIndex() }
        await fulfillment(of: [retryOpeningStarted], timeout: 3)
        await opener.complete(with: .success(try FileIndexStore(databaseURL: databaseURL)))
        await retryPreparation.value
        await fulfillment(of: [monitoringStarted], timeout: 3)

        let openCount = await opener.openCount
        let recordCount = try await environment.fileIndexStore?.recordCount()
        XCTAssertEqual(openCount, 2)
        XCTAssertEqual(recordCount, 1)
        XCTAssertEqual(environment.diagnostics.status, .ready)
        XCTAssertEqual(monitor.startedRoots, [[root]])
    }

    func testConcurrentDirectoryEventsPublishACompleteSubtree() async throws {
        let fixture = try makeFixture()
        await fixture.environment.prepare()
        try await waitUntil { fixture.environment.diagnostics.status == .ready }
        let folder = fixture.root.appendingPathComponent("Changed")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<12 { try Data().write(to: folder.appendingPathComponent("entry-\(index).txt")) }
        async let first: Void = fixture.environment.handle(event: .changed(folder))
        async let second: Void = fixture.environment.handle(event: .changed(folder))
        _ = await (first, second)
        let count = try await fixture.environment.fileIndexStore?.search("entry-", limit: 30).count
        XCTAssertEqual(count, 12)
        if case .unavailable = fixture.environment.diagnostics.status { XCTFail("目录事件不应交叉覆盖或使暂存会话失败") }
    }

    func testFileEventBurstUsesBoundedPendingQueue() async throws {
        let fixture = try makeFixture()
        await fixture.environment.prepare()
        try await waitUntil { fixture.environment.diagnostics.status == .ready }
        for index in 0..<1100 {
            fixture.monitor.emit(.changed(fixture.root.appendingPathComponent("changed-\(index)")))
        }
        try await waitUntil { fixture.environment.maximumQueuedFileEventCount > 0 }
        XCTAssertLessThanOrEqual(fixture.environment.maximumQueuedFileEventCount, 512)
        await fixture.environment.handle(event: .rescanRequired(fixture.root))
        if case .unavailable = fixture.environment.diagnostics.status { XCTFail("事件风暴后应可继续索引") }
    }

    func testDeletedFileThroughAliasedRootRemovesCanonicalIndexRecord() async throws {
        let fixture = try makeFixture()
        let alias = fixture.directory.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: fixture.directory)
        let aliasRoot = alias.appendingPathComponent("Root")
        let file = fixture.root.appendingPathComponent("aliased-note.txt")
        try Data().write(to: file)
        let environment = SearchEnvironment(applicationCatalog: catalog(), fileIndexStore: try FileIndexStore.temporary(), roots: [aliasRoot], eventMonitor: MonitorSpy())
        await environment.prepare()
        try await waitUntil { environment.diagnostics.status == .ready }
        let initial = try await environment.fileIndexStore?.search("aliased-note", limit: 10)
        XCTAssertEqual(initial?.count, 1)
        try FileManager.default.removeItem(at: file)
        await environment.handle(event: .changed(aliasRoot.appendingPathComponent("aliased-note.txt")))
        let remaining = try await environment.fileIndexStore?.search("aliased-note", limit: 10)
        XCTAssertTrue(remaining?.isEmpty == true)
    }

    func testFailedParentScanKeepsPreviouslyIndexedChild() async throws {
        let fixture = try makeFixture()
        try Data().write(to: fixture.root.appendingPathComponent("preserved-note.txt"))
        await fixture.environment.prepare()
        try await waitUntil { fixture.environment.diagnostics.status == .ready }
        let blocked = fixture.directory.appendingPathComponent("Unreadable")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
        guard !FileManager.default.isReadableFile(atPath: blocked.path) else { throw XCTSkip("当前身份可读取测试中的无权限目录") }
        await fixture.environment.addRoot(fixture.directory)
        let remaining = try await fixture.environment.fileIndexStore?.search("preserved-note", limit: 10)
        XCTAssertEqual(remaining?.count, 1)
        guard case .unavailable = fixture.environment.diagnostics.status else { return XCTFail("父目录扫描失败应明确提示且保留子目录索引") }
    }

    func testFailedRebuildDoesNotLeaveDanglingClosedStoreAndCanSelfHeal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TouchEnvironmentRebuildFailure-\(UUID().uuidString)", isDirectory: true)
        let root = directory.appendingPathComponent("Root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: root.appendingPathComponent("note.txt"))
        // 让数据库所在目录在重建期间不可用：`blocker` 是普通文件，无法作为父目录。
        let blocker = directory.appendingPathComponent("blocker")
        try Data("not a directory".utf8).write(to: blocker)
        let databaseURL = blocker.appendingPathComponent("file-index.sqlite")
        let monitor = MonitorSpy()
        let environment = SearchEnvironment(
            applicationCatalog: catalog(),
            fileIndexStore: try FileIndexStore.temporary(),
            roots: [root],
            databaseURL: databaseURL,
            eventMonitor: monitor,
            rootPersistence: RootPersistenceSpy(loadedRoots: [root])
        )

        await environment.rebuildIndex()

        // 失败后不能悬空在已关闭的旧实例上，否则恢复分支的 `fileIndexStore == nil` 永不成立，
        // 文件搜索会持续失败且无法自愈。
        // 原子重建失败保留旧的可用实例，不能为恢复流程主动关闭它。
        XCTAssertNotNil(environment.fileIndexStore)
        XCTAssertGreaterThanOrEqual(monitor.stopCount, 1)

        // 路径恢复可用后再次重建应自愈。
        try FileManager.default.removeItem(at: blocker)
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        await environment.rebuildIndex()

        XCTAssertNotNil(environment.fileIndexStore)
        let count = try await environment.fileIndexStore?.recordCount()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(environment.diagnostics.status, .ready)
        XCTAssertEqual(monitor.startedRoots.last, [root])
    }

    private func makeFixture() throws -> (environment: SearchEnvironment, monitor: MonitorSpy, root: URL, directory: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("TouchEnvironmentRecovery-\(UUID().uuidString)", isDirectory: true)
        let root = directory.appendingPathComponent("Root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("file-index.sqlite")
        let monitor = MonitorSpy()
        let environment = SearchEnvironment(
            applicationCatalog: catalog(),
            fileIndexStore: try FileIndexStore(databaseURL: databaseURL),
            roots: [root],
            databaseURL: databaseURL,
            eventMonitor: monitor,
            rootPersistence: RootPersistenceSpy(loadedRoots: [root])
        )
        return (environment, monitor, root, directory)
    }

    private func catalog() -> ApplicationCatalog {
        ApplicationCatalog(discoverer: EmptyApplicationDiscoverer(), launcher: NoopApplicationLauncher())
    }

    private func record(path: URL, root: URL) -> FileIndexRecord {
        FileIndexRecord(path: path.path, rootPath: root.path, contentType: "public.text", size: 1, createdAt: .now, modifiedAt: .now, isDirectory: false)
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @escaping @MainActor () async throws -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for condition")
    }
}
