import Foundation
import Combine
import TouchCore

@MainActor
protocol SearchEventMonitoring: AnyObject {
    func start(roots: [URL], handler: @escaping @Sendable (FileIndexEvent) -> Void)
    func stop()
}

extension FileEventMonitor: SearchEventMonitoring {}

@MainActor
protocol SearchRootPersisting: AnyObject {
    func loadRoots(defaults: [URL]) -> [URL]
    func saveRoots(_ roots: [URL])
}

@MainActor
final class SearchRootBookmarkStore: SearchRootPersisting {
    private let defaults: UserDefaults
    private let key: String
    private let defaultsSeededKey: String

    init(defaults: UserDefaults = .standard, key: String = "search.indexRootBookmarks") {
        self.defaults = defaults
        self.key = key
        defaultsSeededKey = "\(key).defaults-seeded-v3"
    }

    func loadRoots(defaults fallbackRoots: [URL]) -> [URL] {
        guard let bookmarks = defaults.array(forKey: key) as? [Data] else {
            saveRoots(fallbackRoots)
            return fallbackRoots
        }
        if bookmarks.isEmpty, !defaults.bool(forKey: defaultsSeededKey) {
            saveRoots(fallbackRoots)
            return fallbackRoots
        }
        var containsStaleBookmark = false
        let roots = bookmarks.compactMap { data -> URL? in
            var isStale = false
            let securityScopedURL = try? URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            let url = securityScopedURL ?? (try? URL(
                resolvingBookmarkData: data,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ))
            guard let url else { return nil }
            containsStaleBookmark = containsStaleBookmark || isStale
            return url.standardizedFileURL
        }
        if roots.isEmpty, !bookmarks.isEmpty, !fallbackRoots.isEmpty {
            saveRoots(fallbackRoots)
            return fallbackRoots
        }
        if !defaults.bool(forKey: defaultsSeededKey) {
            let mergedRoots = Self.merging(fallbackRoots, with: roots)
            saveRoots(mergedRoots)
            return mergedRoots
        }
        if containsStaleBookmark { saveRoots(roots) }
        return roots
    }

    func saveRoots(_ roots: [URL]) {
        let bookmarks = roots.compactMap {
            try? $0.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        // Never replace a valid selection with a partially encoded one.
        guard bookmarks.count == roots.count else { return }
        defaults.set(bookmarks, forKey: key)
        defaults.set(true, forKey: defaultsSeededKey)
    }

    private static func merging(_ defaults: [URL], with customRoots: [URL]) -> [URL] {
        (defaults + customRoots).reduce(into: [URL]()) { result, url in
            let normalized = url.standardizedFileURL
            let path = normalized.resolvingSymlinksInPath().path
            guard !result.contains(where: {
                $0.resolvingSymlinksInPath().path == path
            }) else { return }
            result.append(normalized)
        }
    }
}

@MainActor
protocol SearchExclusionPersisting: AnyObject {
    func loadRules(defaults: [String]) -> [String]
    func saveRules(_ rules: [String])
}

@MainActor
final class SearchExclusionDefaultsStore: SearchExclusionPersisting {
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = "search.exclusionRules") {
        self.defaults = defaults
        self.key = key
    }

    func loadRules(defaults fallbackRules: [String]) -> [String] {
        guard let rules = defaults.stringArray(forKey: key) else { return fallbackRules }
        return rules
    }

    func saveRules(_ rules: [String]) {
        defaults.set(rules, forKey: key)
    }
}

@MainActor
final class SearchEnvironment: ObservableObject {
    enum FileAccessState: Equatable {
        case notConfigured
        case granted(count: Int)
        case partiallyGranted(accessible: Int, total: Int)
        case denied(total: Int)
    }

    let applicationCatalog: ApplicationCatalog
    private(set) var fileIndexStore: FileIndexStore?
    let systemActions: any SearchActionServicing
    let diagnostics: SearchDiagnostics
    @Published private(set) var fileAccessState: FileAccessState = .notConfigured

    private let initialFileRecords: [FileIndexRecord]
    private let databaseURL: URL?
    private let eventMonitor: (any SearchEventMonitoring)?
    private let rootPersistence: (any SearchRootPersisting)?
    private let exclusionPersistence: (any SearchExclusionPersisting)?
    /// 生产环境在首次需要文件索引时才异步打开数据库：建表、迁移与损坏库隔离
    /// 都在后台执行，避免在主线程（启动路径）上同步建库造成启动冻结。
    private let opensStoreLazily: Bool
    private let fileIndexStoreOpener: @Sendable (URL) async throws -> FileIndexStore
    private var storePreparationTask: Task<Void, Never>?
    private var rootPathAliases: [String: String] = [:]
    private var roots: [URL] {
        didSet {
            rootPathAliases = Dictionary(uniqueKeysWithValues: roots.map { ($0.standardizedFileURL.path, Self.canonicalPath(for: $0)) })
        }
    }
    private var exclusionRules: [String]
    private var preparationTask: Task<Void, Never>?
    private var applicationMonitor: FileEventMonitor?
    private var applicationRefreshTask: Task<Void, Never>?
    private var applicationRefreshPending = false
    private var indexingTask: Task<Void, Never>?
    private var didPrepareIndex = false
    private var securityScopedRoots: [URL] = []
    private var indexingProcessedItemCount = 0
    private var indexingCompletedRoots = 0
    private var indexingTotalRoots = 0
    private var pendingDiagnosticsRefreshTask: Task<Void, Never>?
    private var pendingEvents: [String: FileIndexEvent] = [:]
    private(set) var maximumQueuedFileEventCount = 0
    private var eventDrainTask: Task<Void, Never>?

    init(
        applicationCatalog: ApplicationCatalog,
        fileIndexStore: FileIndexStore?,
        systemActions: any SearchActionServicing = WorkspaceSearchActionService(),
        initialFileRecords: [FileIndexRecord] = [],
        roots: [URL] = [],
        databaseURL: URL? = nil,
        eventMonitor: (any SearchEventMonitoring)? = nil,
        rootPersistence: (any SearchRootPersisting)? = nil,
        exclusionRules: [String] = SearchDiagnostics.defaultExclusionRules,
        exclusionPersistence: (any SearchExclusionPersisting)? = nil,
        opensStoreLazily: Bool = false,
        fileIndexStoreOpener: @escaping @Sendable (URL) async throws -> FileIndexStore = { databaseURL in
            try await Task.detached(priority: .utility) {
                try FileIndexStore.openRecovering(databaseURL: databaseURL).store
            }.value
        }
    ) {
        self.applicationCatalog = applicationCatalog
        self.fileIndexStore = fileIndexStore
        self.systemActions = systemActions
        self.initialFileRecords = initialFileRecords
        self.roots = Self.normalizedRoots(roots)
        self.rootPathAliases = Dictionary(uniqueKeysWithValues: self.roots.map { ($0.standardizedFileURL.path, Self.canonicalPath(for: $0)) })
        self.databaseURL = databaseURL
        self.eventMonitor = eventMonitor
        self.rootPersistence = rootPersistence
        self.exclusionRules = exclusionRules
        self.exclusionPersistence = exclusionPersistence
        self.opensStoreLazily = opensStoreLazily
        self.fileIndexStoreOpener = fileIndexStoreOpener
        diagnostics = SearchDiagnostics(
            roots: Self.normalizedRoots(roots),
            fileCount: initialFileRecords.count,
            databaseSize: Self.databaseSize(at: databaseURL),
            lastUpdatedAt: initialFileRecords.isEmpty ? nil : .now,
            status: initialFileRecords.isEmpty ? .waiting : .ready,
            exclusionRules: exclusionRules
        )
        securityScopedRoots = self.roots.filter { $0.startAccessingSecurityScopedResource() }
        refreshFileAccessState()
    }

    deinit {
        for root in securityScopedRoots { root.stopAccessingSecurityScopedResource() }
    }

    static func makeForCurrentProcess() -> SearchEnvironment {
        if CommandLine.arguments.contains("--search-fixture") { return fixture() }
        return live()
    }

    func prepare() async {
        await prepareApplications()
        await prepareFileIndex()
    }

    func prepareApplications() async {
        let task: Task<Void, Never>
        if let preparationTask {
            task = preparationTask
        } else {
            let applicationCatalog = applicationCatalog
            task = Task { _ = await applicationCatalog.refresh() }
            preparationTask = task
        }
        await task.value
        if applicationMonitor == nil, databaseURL != nil {
            let monitor = FileEventMonitor()
            applicationMonitor = monitor
            monitor.start(roots: FileSystemApplicationDiscoverer.defaultRoots.map(\.url)) { [weak self] _ in
                Task { @MainActor [weak self] in self?.scheduleApplicationRefresh() }
            }
        }
    }

    private func scheduleApplicationRefresh() {
        applicationRefreshPending = true
        guard applicationRefreshTask == nil else { return }
        applicationRefreshTask = Task { [weak self] in
            defer { self?.applicationRefreshTask = nil }
            while self?.applicationRefreshPending == true {
                self?.applicationRefreshPending = false
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                _ = await self?.applicationCatalog.refresh()
            }
        }
    }

    func prepareFileIndex() async {
        await prepareFileIndexStoreIfNeeded()
        guard !didPrepareIndex, let fileIndexStore else { return }
        didPrepareIndex = true
        if !initialFileRecords.isEmpty {
            do {
                try await fileIndexStore.upsert(initialFileRecords)
                refreshDiagnostics(fileCount: try await fileIndexStore.recordCount(), status: .ready)
            } catch {
                diagnostics.update(status: .unavailable("文件索引暂不可用；应用搜索仍可正常使用。"))
            }
            return
        }

        let count = (try? await fileIndexStore.recordCount()) ?? 0
        if count > 0 {
            beginIndexingActivity(status: .indexing, totalRoots: roots.count, rootName: roots.first?.lastPathComponent)
            refreshDiagnostics(fileCount: count, status: .indexing, updateTimestamp: false)
            startMonitoring()
            // FSEvents starts before reconciliation so changes occurring during the
            // background pass are still delivered. Application search is independent.
            indexingTask = Task { [weak self] in await self?.performReconciliation() }
        } else {
            beginIndexingActivity(status: .indexing, totalRoots: roots.count, rootName: roots.first?.lastPathComponent)
            indexingTask = Task { [weak self] in await self?.performInitialIndexing() }
        }
    }

    func addRoot(_ url: URL) async {
        await prepareFileIndexStoreIfNeeded()
        let normalized = url.standardizedFileURL
        let previousRoots = roots
        let updatedRoots = Self.normalizedRoots(previousRoots + [normalized])
        let previousPaths = Set(previousRoots.map(Self.canonicalPath(for:)))
        let updatedPaths = Set(updatedRoots.map(Self.canonicalPath(for:)))
        guard previousPaths != updatedPaths else { return }

        let interruptedIndexing = await cancelIndexing()
        if normalized.startAccessingSecurityScopedResource() {
            securityScopedRoots.append(normalized)
        }
        roots = updatedRoots
        releaseAccessForUnconfiguredRoots()
        refreshFileAccessState()
        rootPersistence?.saveRoots(roots)
        refreshFileAccessState()
        diagnostics.update(roots: roots)
        beginIndexingActivity(status: .indexing, totalRoots: 1, rootName: normalized.lastPathComponent)
        eventMonitor?.stop()
        do {
            try await scan(root: normalized, replacingExisting: true, status: .indexing)
            diagnostics.updateIndexingProgress(1, rootName: normalized.lastPathComponent)
            refreshDiagnostics(fileCount: try await fileIndexStore?.recordCount() ?? 0, status: .ready)
            startMonitoring()
            if interruptedIndexing { startReconciliation() }
        } catch {
            diagnostics.update(status: .unavailable("目录索引未完成，请检查访问权限后重试。"))
            startMonitoring()
        }
    }

    func removeRoot(at index: Int) async {
        await prepareFileIndexStoreIfNeeded()
        let interruptedIndexing = await cancelIndexing()
        guard roots.indices.contains(index) else { return }
        let removed = roots.remove(at: index)
        if let accessIndex = securityScopedRoots.firstIndex(of: removed) {
            securityScopedRoots.remove(at: accessIndex).stopAccessingSecurityScopedResource()
        }
        rootPersistence?.saveRoots(roots)
        eventMonitor?.stop()
        do {
            try await fileIndexStore?.delete(root: Self.canonicalPath(for: removed))
            diagnostics.update(roots: roots)
            refreshDiagnostics(fileCount: try await fileIndexStore?.recordCount() ?? 0, status: .ready)
        } catch {
            diagnostics.update(status: .unavailable("无法移除该目录的索引记录，请重试。"))
        }
        startMonitoring()
        if interruptedIndexing { startReconciliation() }
    }

    func addExclusionRule(_ rawRule: String, rebuildAfterChange: Bool = true) async {
        let rule = rawRule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rule.isEmpty,
              !exclusionRules.contains(where: { $0.localizedCaseInsensitiveCompare(rule) == .orderedSame }) else { return }
        exclusionRules.append(rule)
        exclusionPersistence?.saveRules(exclusionRules)
        diagnostics.update(exclusionRules: exclusionRules)
        if rebuildAfterChange { await rebuildIndex() }
    }

    func removeExclusionRule(_ rule: String) async {
        guard let index = exclusionRules.firstIndex(of: rule) else { return }
        exclusionRules.remove(at: index)
        exclusionPersistence?.saveRules(exclusionRules)
        diagnostics.update(exclusionRules: exclusionRules)
        await rebuildIndex()
    }

    func rebuildIndex() async {
        _ = await cancelIndexing()
        await prepareFileIndexStoreIfNeeded()
        let task = Task<Void, Never> { [weak self] in
            await self?.performRebuildIndex()
        }
        indexingTask = task
        await task.value
        if indexingTask == task {
            indexingTask = nil
        }
    }

    private func performRebuildIndex() async {
        eventMonitor?.stop()
        beginIndexingActivity(status: .rebuilding, totalRoots: roots.count, rootName: roots.first?.lastPathComponent)
        // 重建期间继续收集变更；事件工作任务会等当前索引任务结束后再处理。
        startMonitoring()
        do {
            if let databaseURL {
                try FileManager.default.createDirectory(at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            guard let store = fileIndexStore else { throw FileIndexStoreError.openFailed }
            let replacement = try await store.beginReplacement()
            do {
                if initialFileRecords.isEmpty {
                    for (index, root) in roots.enumerated() {
                        try Task.checkCancellation()
                        updateIndexingProgress(completedRoots: index, totalRoots: roots.count, currentRoot: root)
                        for try await batch in FileIndexScanner.batches(root: root, exclusionRules: exclusionRules) {
                            try await store.stage(batch, replacement: replacement)
                            recordIndexingActivity(batch.count, rootName: root.lastPathComponent)
                        }
                        updateIndexingProgress(completedRoots: index + 1, totalRoots: roots.count, currentRoot: root)
                    }
                } else {
                    try await store.stage(initialFileRecords, replacement: replacement)
                }
                try await store.publishReplacement(replacement, scope: .all)
            } catch {
                try? await store.discardReplacement(replacement)
                throw error
            }
            if let databaseURL {
                FileIndexStore.pruneIsolatedDatabases(near: databaseURL, keepLatestCorruptCount: 1, keepLatestRecoveryCount: 0)
            }
            refreshDiagnostics(fileCount: try await store.recordCount(), status: .ready)
            await store.shrinkMemory()
        } catch is CancellationError {
            diagnostics.update(status: .waiting)
        } catch {
            diagnostics.update(status: .unavailable("重建未完成，已保留原索引；请检查目录权限或磁盘空间后重试。"))
        }
    }

    /// 惰性打开生产环境的文件索引数据库。
    private func prepareFileIndexStoreIfNeeded() async {
        if let storePreparationTask {
            await storePreparationTask.value
            return
        }
        guard fileIndexStore == nil else { return }
        guard opensStoreLazily, let databaseURL else {
            diagnostics.update(status: .unavailable("文件索引数据库无法打开；应用搜索仍可正常使用。"))
            return
        }
        let fileIndexStoreOpener = fileIndexStoreOpener
        let task = Task { [weak self] in
            guard let self else { return }
            defer { storePreparationTask = nil }
            do {
                fileIndexStore = try await fileIndexStoreOpener(databaseURL)
            } catch {
                diagnostics.update(status: .unavailable("文件索引数据库无法打开：\(error.localizedDescription)；应用搜索仍可正常使用，请重试。"))
            }
        }
        storePreparationTask = task
        await task.value
    }

    private func performInitialIndexing() async {
        do {
            let availableRoots = roots.filter {
                FileManager.default.fileExists(atPath: $0.path)
            }
            for (index, root) in availableRoots.enumerated() {
                try Task.checkCancellation()
                updateIndexingProgress(
                    completedRoots: index,
                    totalRoots: availableRoots.count,
                    currentRoot: root
                )
                try await scan(root: root, replacingExisting: false, status: .indexing)
                updateIndexingProgress(
                    completedRoots: index + 1,
                    totalRoots: availableRoots.count,
                    currentRoot: root
                )
            }
            refreshDiagnostics(fileCount: try await fileIndexStore?.recordCount() ?? 0, status: .ready)
            await fileIndexStore?.shrinkMemory()
            startMonitoring()
        } catch is CancellationError {
            return
        } catch {
            diagnostics.update(status: .unavailable("首次索引未完成，请检查目录访问权限后重试；应用搜索仍可正常使用。"))
            startMonitoring()
        }
    }

    private func performReconciliation() async {
        do {
            let availableRoots = roots.filter {
                FileManager.default.fileExists(atPath: $0.path)
            }
            for (index, root) in availableRoots.enumerated() {
                try Task.checkCancellation()
                updateIndexingProgress(
                    completedRoots: index,
                    totalRoots: availableRoots.count,
                    currentRoot: root
                )
                try await scan(root: root, replacingExisting: true, status: .indexing)
                updateIndexingProgress(
                    completedRoots: index + 1,
                    totalRoots: availableRoots.count,
                    currentRoot: root
                )
            }
            refreshDiagnostics(fileCount: try await fileIndexStore?.recordCount() ?? 0, status: .ready)
            await fileIndexStore?.shrinkMemory()
        } catch is CancellationError {
            return
        } catch {
            diagnostics.update(status: .unavailable("后台索引对账未完成；应用搜索仍可正常使用。"))
        }
    }

    private func startReconciliation() {
        guard fileIndexStore != nil, !roots.isEmpty else { return }
        beginIndexingActivity(status: .indexing, totalRoots: roots.count, rootName: roots.first?.lastPathComponent)
        indexingTask = Task { [weak self] in await self?.performReconciliation() }
    }

    private func cancelIndexing() async -> Bool {
        let interrupted = indexingTask != nil || eventDrainTask != nil
        eventDrainTask?.cancel()
        indexingTask?.cancel()
        await indexingTask?.value
        await eventDrainTask?.value
        indexingTask = nil
        eventDrainTask = nil
        pendingEvents.removeAll()
        pendingDiagnosticsRefreshTask?.cancel()
        return interrupted
    }

    private func releaseAccessForUnconfiguredRoots() {
        let configuredPaths = Set(roots.map(Self.canonicalPath(for:)))
        let removed = securityScopedRoots.filter { !configuredPaths.contains(Self.canonicalPath(for: $0)) }
        for root in removed { root.stopAccessingSecurityScopedResource() }
        securityScopedRoots.removeAll { !configuredPaths.contains(Self.canonicalPath(for: $0)) }
        refreshFileAccessState()
    }

    func refreshFileAccess() {
        refreshFileAccessState()
    }

    private func refreshFileAccessState() {
        guard !roots.isEmpty else {
            fileAccessState = .notConfigured
            return
        }
        let accessibleCount = roots.filter { root in
            let path = Self.canonicalPath(for: root)
            return securityScopedRoots.contains(where: { Self.canonicalPath(for: $0) == path })
                || Self.canReadDirectory(atPath: root.path)
        }.count
        if accessibleCount == roots.count {
            fileAccessState = .granted(count: accessibleCount)
        } else if accessibleCount == 0 {
            fileAccessState = .denied(total: roots.count)
        } else {
            fileAccessState = .partiallyGranted(accessible: accessibleCount, total: roots.count)
        }
    }

    private nonisolated static func canReadDirectory(atPath path: String) -> Bool {
        guard let dir = Darwin.opendir(path) else {
            return false
        }
        Darwin.closedir(dir)
        return true
    }

    private func scan(root: URL, replacingExisting: Bool, status: SearchDiagnostics.Status) async throws {
        try await scanRange(root: root, indexRoot: root, includeRoot: false,
                            scope: replacingExisting ? .subtree(Self.canonicalPath(for: root)) : nil, status: status)
    }

    private func scan(subtree: URL, belongingTo root: URL, status: SearchDiagnostics.Status) async throws {
        try await scanRange(root: subtree, indexRoot: root, includeRoot: true,
                            scope: .subtree(Self.canonicalPath(for: subtree)), status: status)
    }

    private func scanRange(root: URL, indexRoot: URL, includeRoot: Bool,
                           scope: FileIndexStore.ReplacementScope?, status: SearchDiagnostics.Status) async throws {
        guard let store = fileIndexStore else { throw FileIndexStoreError.openFailed }
        if !diagnostics.isActivelyIndexing {
            beginIndexingActivity(status: status, totalRoots: 1, rootName: indexRoot.lastPathComponent)
        }
        let replacement: UUID?
        if scope != nil { replacement = try await store.beginReplacement() } else { replacement = nil }
        do {
            for try await batch in FileIndexScanner.batches(root: root, indexRoot: indexRoot, includeRoot: includeRoot, exclusionRules: exclusionRules) {
                try Task.checkCancellation()
                if let replacement { try await store.stage(batch, replacement: replacement) }
                else { try await store.upsert(batch) }
                recordIndexingActivity(batch.count, rootName: indexRoot.lastPathComponent)
            }
            if let replacement, let scope { try await store.publishReplacement(replacement, scope: scope) }
        } catch {
            if let replacement { try? await store.discardReplacement(replacement) }
            throw error
        }
        refreshDiagnostics(fileCount: try await store.recordCount(), status: status)
        await store.shrinkMemory()
    }

    private func startMonitoring() {
        guard !roots.isEmpty else { return }
        eventMonitor?.start(roots: roots) { [weak self] event in
            Task { @MainActor [weak self] in self?.enqueue(event: event) }
        }
    }

    func handle(event: FileIndexEvent) async {
        enqueue(event: event)
        await eventDrainTask?.value
    }

    private func enqueue(event: FileIndexEvent) {
        let path = eventPath(event)
        let affected = roots.filter { root in
            let rootPath = rootPathAliases[root.standardizedFileURL.path] ?? root.standardizedFileURL.path
            return path == rootPath || path.hasPrefix(rootPath + "/") || rootPath.hasPrefix(path + "/")
        }
        guard !affected.isEmpty else { return }
        func insert(_ event: FileIndexEvent, path: String) {
            guard !pendingEvents.keys.contains(where: { path.hasPrefix($0 + "/") }) else { return }
            for key in Array(pendingEvents.keys) where key.hasPrefix(path + "/") { pendingEvents.removeValue(forKey: key) }
            if case .rescanRequired = pendingEvents[path] { return }
            pendingEvents[path] = event
        }
        switch event {
        case .rescanRequired:
            for root in affected { insert(.rescanRequired(root), path: rootPathAliases[root.standardizedFileURL.path] ?? root.standardizedFileURL.path) }
        case .changed:
            insert(event, path: path)
        }
        if pendingEvents.count > 512 {
            // 把唯一文件事件风暴升级为根重扫，队列大小受已配置目录数约束。
            let paths = Array(pendingEvents.keys)
            pendingEvents.removeAll(keepingCapacity: true)
            for root in roots {
                let rootPath = rootPathAliases[root.standardizedFileURL.path] ?? root.standardizedFileURL.path
                if paths.contains(where: { $0 == rootPath || $0.hasPrefix(rootPath + "/") }) {
                    pendingEvents[rootPath] = .rescanRequired(root)
                }
            }
        }
        maximumQueuedFileEventCount = max(maximumQueuedFileEventCount, pendingEvents.count)
        pendingDiagnosticsRefreshTask?.cancel()
        guard eventDrainTask == nil else { return }
        eventDrainTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            await self?.drainEvents()
        }
    }

    private func drainEvents() async {
        defer { eventDrainTask = nil }
        if let indexingTask { await indexingTask.value }
        var succeeded = true
        while !pendingEvents.isEmpty, !Task.isCancelled {
            let events = pendingEvents
            pendingEvents.removeAll()
            let ordered = events.sorted { $0.key.count < $1.key.count }
            var scannedDirectories: [String] = []
            for (path, event) in ordered {
                if Task.isCancelled { return }
                if scannedDirectories.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { continue }
                if !(await process(event: event)) { succeeded = false }
                switch event {
                case let .rescanRequired(url): scannedDirectories.append(contentsOf: affectedRoots(for: url).map(Self.canonicalPath(for:)))
                case .changed: break
                }
            }
        }
        if succeeded, !Task.isCancelled { scheduleDebouncedDiagnosticsRefresh() }
    }

    private func eventPath(_ event: FileIndexEvent) -> String {
        let url: URL
        switch event { case let .changed(value), let .rescanRequired(value): url = value }
        let path = url.standardizedFileURL.path
        for (alias, canonical) in rootPathAliases {
            if path == alias || path.hasPrefix(alias + "/") { return canonical + path.dropFirst(alias.count) }
        }
        return path
    }

    private enum ChangedItem: Sendable {
        case directory
        case file(FileIndexRecord)
        case symbolicLink
        case missing
    }

    private func process(event: FileIndexEvent) async -> Bool {
        do {
            switch event {
            case let .rescanRequired(url):
                for root in affectedRoots(for: url) {
                    try await scan(root: root, replacingExisting: true, status: .indexing)
                }
            case let .changed(url):
                guard let root = affectedRoots(for: url).first, let store = fileIndexStore else { return true }
                let indexedPath = eventPath(event)
                if FileIndexScanner.isExcluded(url, root: root, rules: exclusionRules) {
                    try await store.delete(subtree: indexedPath)
                    return true
                }
                let item: ChangedItem
                do {
                    item = try await Task.detached(priority: .utility) {
                        var metadata = stat()
                        if lstat(url.path, &metadata) != 0 {
                            let code = errno
                            if code == ENOENT || code == ENOTDIR { return ChangedItem.missing }
                            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                        }
                        if metadata.st_mode & S_IFMT == S_IFLNK { return ChangedItem.symbolicLink }
                        if metadata.st_mode & S_IFMT == S_IFDIR { return ChangedItem.directory }
                        var freshURL = url
                        freshURL.removeAllCachedResourceValues()
                        let values = try freshURL.resourceValues(forKeys: [.contentTypeKey, .fileSizeKey, .creationDateKey, .contentModificationDateKey])
                        return ChangedItem.file(FileIndexRecord(
                            path: url.path, rootPath: root.path, contentType: values.contentType?.identifier ?? "public.data",
                            size: Int64(values.fileSize ?? 0), createdAt: values.creationDate ?? .distantPast,
                            modifiedAt: values.contentModificationDate ?? .distantPast, isDirectory: false
                        ))
                    }.value
                } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                    try await store.delete(subtree: indexedPath)
                    return true
                }
                try Task.checkCancellation()
                switch item {
                case .symbolicLink: return true
                case .missing: try await store.delete(subtree: indexedPath)
                case .directory: try await scan(subtree: url, belongingTo: root, status: .indexing)
                case let .file(record): try await store.upsert([record])
                }
            }
            return true
        } catch is CancellationError {
            return false
        } catch {
            diagnostics.update(status: .unavailable("增量索引未完成，已保留上次完整范围；请检查目录访问权限和磁盘空间。"))
            return false
        }
    }

    /// 防抖更新诊断信息并主动收缩 SQLite 内存，避免频繁文件改动引发频繁全表扫描与可清理缓存膨胀
    private func scheduleDebouncedDiagnosticsRefresh() {
        pendingDiagnosticsRefreshTask?.cancel()
        pendingDiagnosticsRefreshTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, !Task.isCancelled else { return }
                let count = (try? await self.fileIndexStore?.recordCount()) ?? self.diagnostics.fileCount
                self.refreshDiagnostics(fileCount: count, status: .ready)
                await self.fileIndexStore?.shrinkMemory()
            } catch {}
        }
    }

    /// 主动释放文件索引的 SQLite 缓存与临时内存
    func shrinkMemory() {
        Task { [weak self] in
            await self?.fileIndexStore?.shrinkMemory()
        }
    }

    private func affectedRoots(for eventURL: URL) -> [URL] {
        // 已删除的末级路径不能靠 resolvingSymlinksInPath 重新推导，应复用根别名。
        let path = eventPath(.changed(eventURL))
        return roots.filter { root in
            let rootPath = rootPathAliases[root.standardizedFileURL.path] ?? root.standardizedFileURL.path
            return path == rootPath || path.hasPrefix(rootPath + "/") || rootPath.hasPrefix(path + "/")
        }
    }

    private func refreshDiagnostics(
        fileCount: Int,
        status: SearchDiagnostics.Status,
        updateTimestamp: Bool = true
    ) {
        diagnostics.update(
            roots: roots,
            fileCount: fileCount,
            databaseSize: Self.databaseSize(at: databaseURL),
            lastUpdatedAt: updateTimestamp ? .some(.now) : nil,
            status: status
        )
    }

    private func updateIndexingProgress(
        completedRoots: Int,
        totalRoots: Int,
        currentRoot: URL
    ) {
        indexingCompletedRoots = completedRoots
        indexingTotalRoots = totalRoots
        diagnostics.updateIndexingActivity(
            processedItemCount: indexingProcessedItemCount,
            completedRoots: completedRoots,
            totalRoots: totalRoots,
            rootName: currentRoot.lastPathComponent
        )
    }

    private func beginIndexingActivity(
        status: SearchDiagnostics.Status,
        totalRoots: Int,
        rootName: String?
    ) {
        indexingProcessedItemCount = 0
        indexingCompletedRoots = 0
        indexingTotalRoots = max(0, totalRoots)
        diagnostics.update(status: status)
        diagnostics.updateIndexingActivity(
            processedItemCount: 0,
            completedRoots: 0,
            totalRoots: indexingTotalRoots,
            rootName: rootName
        )
    }

    private func recordIndexingActivity(_ itemCount: Int, rootName: String?) {
        indexingProcessedItemCount += itemCount
        diagnostics.updateIndexingActivity(
            processedItemCount: indexingProcessedItemCount,
            completedRoots: indexingCompletedRoots,
            totalRoots: indexingTotalRoots,
            rootName: rootName
        )
    }

    private static func live() -> SearchEnvironment {
        let catalog = ApplicationCatalog(
            discoverer: WorkspaceApplicationDiscoverer(),
            launcher: WorkspaceApplicationLauncher(),
            usageURL: fileIndexDatabaseURL().deletingLastPathComponent().appendingPathComponent("application-usage.json")
        )
        let databaseURL = fileIndexDatabaseURL()
        let rootPersistence = SearchRootBookmarkStore()
        let roots = rootPersistence.loadRoots(defaults: defaultRoots())
        let exclusionPersistence = SearchExclusionDefaultsStore()
        let exclusionRules = exclusionPersistence.loadRules(defaults: SearchDiagnostics.defaultExclusionRules)
        // 数据库句柄不在这里同步打开：searchEnvironment 是 AppDelegate 的属性初始化器，
        // 大库首次迁移会冻结启动。改为首次准备文件索引时在后台任务中打开。
        return SearchEnvironment(
            applicationCatalog: catalog,
            fileIndexStore: nil,
            roots: roots,
            databaseURL: databaseURL,
            eventMonitor: FileEventMonitor(),
            rootPersistence: rootPersistence,
            exclusionRules: exclusionRules,
            exclusionPersistence: exclusionPersistence,
            opensStoreLazily: true
        )
    }

    private static func fixture() -> SearchEnvironment {
        let actionLogURL = argumentValue(for: "--search-action-log=")
            .map { URL(fileURLWithPath: $0) }
        let failingAction = argumentValue(for: "--search-action-failure=")
        let finder = ApplicationRecord(
            bundleIdentifier: "com.apple.finder",
            name: "Finder",
            path: "/System/Library/CoreServices/Finder.app",
            isUserInstalled: false
        )
        let catalog = ApplicationCatalog(
            discoverer: FixtureApplicationDiscoverer(applications: [finder]),
            launcher: FixtureApplicationLauncher(logURL: actionLogURL, failingAction: failingAction)
        )
        let now = Date()
        let root = "/tmp/TouchSearchFixture"
        let records = [
            FileIndexRecord(path: "\(root)/Design Brief.txt", rootPath: root, contentType: "public.plain-text", size: 128, createdAt: now, modifiedAt: now, isDirectory: false),
            FileIndexRecord(path: "\(root)/Design Notes.md", rootPath: root, contentType: "net.daringfireball.markdown", size: 256, createdAt: now, modifiedAt: now, isDirectory: false)
        ]
        return SearchEnvironment(
            applicationCatalog: catalog,
            fileIndexStore: try? .temporary(),
            systemActions: FixtureSearchActionService(logURL: actionLogURL, failingAction: failingAction),
            initialFileRecords: records,
            roots: [URL(fileURLWithPath: root)]
        )
    }

    private static func argumentValue(for prefix: String) -> String? {
        CommandLine.arguments.first(where: { $0.hasPrefix(prefix) }).flatMap { argument in
            guard let value = argument.split(separator: "=", maxSplits: 1).last else { return nil }
            return String(value)
        }
    }

    private static func fileIndexDatabaseURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Touch/Search", isDirectory: true).appendingPathComponent("file-index.sqlite")
    }

    private static func defaultRoots() -> [URL] {
        let directories: [FileManager.SearchPathDirectory] = [.desktopDirectory, .documentDirectory, .downloadsDirectory]
        return directories.compactMap { FileManager.default.urls(for: $0, in: .userDomainMask).first }.map(\.standardizedFileURL)
    }

    private static func normalizedRoots(_ roots: [URL]) -> [URL] {
        roots.map(\.standardizedFileURL).reduce(into: [URL]()) { result, candidate in
            let candidatePath = canonicalPath(for: candidate)
            if result.contains(where: {
                let existingPath = canonicalPath(for: $0)
                return candidatePath == existingPath || candidatePath.hasPrefix(existingPath + "/")
            }) {
                return
            }
            result.removeAll {
                canonicalPath(for: $0).hasPrefix(candidatePath + "/")
            }
            result.append(candidate)
        }
    }

    private static func canonicalPath(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func databaseSize(at url: URL?) -> Int64 {
        guard let url,
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return 0 }
        return size.int64Value
    }
}

private struct FixtureApplicationDiscoverer: ApplicationDiscovering {
    let applications: [ApplicationRecord]
    func discoverApplications() async -> [ApplicationRecord] { applications }
}

private struct FixtureApplicationLauncher: ApplicationLaunching {
    let logURL: URL?
    let failingAction: String?

    func openApplication(at url: URL) async throws {
        if failingAction == "launch" { throw SearchFixtureActionError.requestedFailure }
        SearchFixtureActionLog.append("launch", url: url, to: logURL)
    }
}
