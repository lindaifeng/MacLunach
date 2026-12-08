import Foundation
@testable import SuperRightFeature
import XCTest

final class MoveClipboardTests: XCTestCase {
    func testSnapshotRoundTripKeepsStandardizedSource() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        let store = MoveClipboardStore(url: root.appendingPathComponent("move.json"))

        let snapshot = try MoveClipboardSnapshot.capture(urls: [source], now: .now)
        try store.save(snapshot)

        XCTAssertEqual(
            try store.loadValid(now: .now)?.items.map(\.url),
            [source.standardizedFileURL]
        )
    }

    func testLoadingSnapshotRejectsSourceReplacedAfterCut() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        let store = MoveClipboardStore(url: root.appendingPathComponent("move.json"))
        try store.save(try MoveClipboardSnapshot.capture(urls: [source], now: .now))

        try FileManager.default.removeItem(at: source)
        try Data("replacement".utf8).write(to: source)

        XCTAssertThrowsError(try store.loadValid(now: .now)) { error in
            XCTAssertEqual(error as? MoveClipboardError, .sourceChanged(source.standardizedFileURL))
        }
    }

    func testMoveConflictRequestRoundTripsAtomically() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("source".utf8).write(to: source)

        let snapshot = try MoveClipboardSnapshot.capture(urls: [source])
        let request = MoveConflictRequest(
            snapshot: snapshot,
            destination: destination,
            conflicts: [.init(
                sourceURL: source,
                destinationURL: destination.appendingPathComponent(source.lastPathComponent)
            )]
        )
        let store = MoveConflictRequestStore(url: root.appendingPathComponent("move-conflict.json"))

        try store.save(request)

        XCTAssertEqual(try store.loadValid()?.id, request.id)
        XCTAssertEqual(try store.loadValid()?.destination, destination.standardizedFileURL)
    }

    func testStoresWriteOwnerOnlyArtifacts() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        let store = MoveClipboardStore(url: root.appendingPathComponent("move.json"))

        try store.save(try MoveClipboardSnapshot.capture(urls: [source]))

        XCTAssertEqual(try posixPermissions(at: store.url), 0o600)
        XCTAssertEqual(try posixPermissions(at: store.url.deletingLastPathComponent()), 0o700)
    }

    func testLoadingRejectsGroupOrOtherWritableArtifact() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        let store = MoveClipboardStore(url: root.appendingPathComponent("move.json"))
        try store.save(try MoveClipboardSnapshot.capture(urls: [source]))

        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o666)],
            ofItemAtPath: store.url.path
        )

        XCTAssertThrowsError(try store.loadValid()) { error in
            XCTAssertEqual(error as? MoveClipboardError, .untrustedArtifact(store.url.standardizedFileURL))
        }
    }

    func testLoadingRejectsSymlinkedArtifact() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        let realStore = MoveClipboardStore(url: root.appendingPathComponent("real.json"))
        try realStore.save(try MoveClipboardSnapshot.capture(urls: [source]))

        let linkStore = MoveClipboardStore(url: root.appendingPathComponent("move.json"))
        try FileManager.default.createSymbolicLink(at: linkStore.url, withDestinationURL: realStore.url)

        XCTAssertThrowsError(try linkStore.loadValid()) { error in
            XCTAssertEqual(error as? MoveClipboardError, .untrustedArtifact(linkStore.url.standardizedFileURL))
        }
    }

    func testArtifactIdentityDetectsReplacement() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("source".utf8).write(to: source)
        let store = MoveClipboardStore(url: root.appendingPathComponent("move.json"))
        let snapshot = try MoveClipboardSnapshot.capture(urls: [source])
        try store.save(snapshot)

        let artifact = try XCTUnwrap(try store.loadArtifact())
        XCTAssertTrue(store.isUnchanged(artifact))

        try FileManager.default.removeItem(at: store.url)
        try store.save(snapshot)

        XCTAssertFalse(store.isUnchanged(artifact))
    }

    func testConflictRequestIdentityDetectsReplacement() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("source".utf8).write(to: source)

        let snapshot = try MoveClipboardSnapshot.capture(urls: [source])
        let request = MoveConflictRequest(
            snapshot: snapshot,
            destination: destination,
            conflicts: [.init(
                sourceURL: source,
                destinationURL: destination.appendingPathComponent(source.lastPathComponent)
            )]
        )
        let store = MoveConflictRequestStore(url: root.appendingPathComponent("move-conflict.json"))
        try store.save(request)

        let artifact = try XCTUnwrap(try store.loadArtifact())
        XCTAssertTrue(store.isUnchanged(artifact))
        XCTAssertEqual(try posixPermissions(at: store.url), 0o600)

        try FileManager.default.removeItem(at: store.url)
        try store.save(request)

        XCTAssertFalse(store.isUnchanged(artifact))
    }

    func testInProcessAttentionHandlerReceivesNotification() throws {
        let counter = Counter()
        FileActionServiceRelay.setInProcessAttentionHandler { counter.increment() }
        defer { FileActionServiceRelay.setInProcessAttentionHandler(nil) }

        FileActionServiceRelay.notifyInProcessAttentionHandler()

        XCTAssertEqual(counter.count, 1)
    }

    func testClearedInProcessAttentionHandlerIsNotInvoked() throws {
        let counter = Counter()
        FileActionServiceRelay.setInProcessAttentionHandler { counter.increment() }
        FileActionServiceRelay.setInProcessAttentionHandler(nil)

        FileActionServiceRelay.notifyInProcessAttentionHandler()

        XCTAssertEqual(counter.count, 0)
    }

    private func posixPermissions(at url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoveClipboardTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

/// 线程安全的计数器，用于断言进程内唤醒钩子的触发次数。
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
