import AppKit
import ClipboardFeature
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class ClipboardPanelController: NSObject, NSWindowDelegate, FeaturePanelSessionController {
    private let panel: ClipboardPanel
    private let model: ClipboardWorkspaceModel
    private let onClose: () -> Void
    private let onCopyAndDismiss: (() -> Void)?
    private var didCloseForCompletedCopy = false

    init(
        themeStore: ThemeStore,
        usesFixtureData: Bool = false,
        startsMonitoringImmediately: Bool = true,
        onCopyAndDismiss: (() -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.onCopyAndDismiss = onCopyAndDismiss
        self.onClose = onClose
        if usesFixtureData {
            model = ClipboardWorkspaceModel(fixtureItems: ClipboardWorkspaceModel.makeFixtureItems())
        } else {
            do {
                model = ClipboardWorkspaceModel(
                    databaseURL: try ClipboardHistoryStorage.prepareDatabaseURL()
                )
            } catch {
                model = ClipboardWorkspaceModel(storageFailure: error)
            }
        }
        panel = ClipboardPanel(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 620),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = false
        panel.level = .normal
        panel.isMovableByWindowBackground = false
        panel.hidesOnDeactivate = false
        panel.minSize = NSSize(width: 780, height: 500)
        panel.contentMinSize = NSSize(width: 780, height: 500)
        panel.contentView = NSHostingView(
            rootView: ClipboardWorkspaceView(model: model)
                .environmentObject(themeStore)
        )
        installWindowTopDragRegion(in: panel)
        panel.keyHandler = { [weak self, weak model] event in
            guard let self, let model else { return false }
            return self.handleKeyDown(event, model: model)
        }
        if !usesFixtureData, startsMonitoringImmediately {
            model.startMonitoring()
        }
    }

    var isMonitoring: Bool { model.isMonitoring }
    var sessionWindow: NSWindow { panel }

    func startMonitoring() {
        model.startMonitoring()
    }

    func stopMonitoring() {
        model.stopMonitoring()
    }

    func show() {
        didCloseForCompletedCopy = false
        cancelFeaturePanelDismissal(panel)
        model.isPanelVisible = true
        model.dismissImagePreview()
        model.refresh()
        model.resetSelection()
        TouchScreenPlacement.center(panel)
        presentFeaturePanelWindow(panel)
    }

    func windowWillClose(_ notification: Notification) {
        model.dismissImagePreview()
        model.releaseCachedHistoryIfNeeded()
        if didCloseForCompletedCopy {
            didCloseForCompletedCopy = false
            if let onCopyAndDismiss {
                onCopyAndDismiss()
                return
            }
        }
        onClose()
    }

    func windowDidResignKey(_ notification: Notification) {
        dismissFeaturePanelAfterResigningKey(panel)
    }

    private func handleKeyDown(_ event: NSEvent, model: ClipboardWorkspaceModel) -> Bool {
        if let client = panel.firstResponder as? any NSTextInputClient, client.hasMarkedText() {
            return false
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

        if model.imagePreviewItem != nil {
            if event.keyCode == 53 {
                model.dismissImagePreview()
                return true
            }
            // 大图打开时，滚动和缩放由预览响应，不能误触历史复制/窗口关闭。
            return false
        }

        // 1. Esc (keyCode 53): 有搜索词时优先清空搜索词，否则关闭剪贴板
        if event.keyCode == 53 {
            if !model.query.isEmpty {
                model.query = ""
                return true
            }
            panel.close()
            return true
        }

        // 2. Cmd + 1~9: 快速复制
        if modifiers == .command {
            if let characters = event.charactersIgnoringModifiers,
               let firstChar = characters.first,
               let digit = Int(String(firstChar)), (1...9).contains(digit) {
                let index = digit - 1
                if model.items.indices.contains(index) {
                    model.copyItem(at: index, andClose: panel) { [weak self] in
                        self?.didCloseForCompletedCopy = true
                    }
                    return true
                }
            }
        }

        // 3. 上下键移动选择 (keyCode 125 = Down, 126 = Up)
        if event.keyCode == 125 {
            model.selectNext()
            return true
        }
        if event.keyCode == 126 {
            model.selectPrevious()
            return true
        }

        // 4. Enter / Return (keyCode 36, 76): 复制当前选中项并关闭面板
        if (event.keyCode == 36 || event.keyCode == 76) && modifiers.isEmpty {
            if model.selectedItem != nil {
                model.copySelected(andClose: panel) { [weak self] in
                    self?.didCloseForCompletedCopy = true
                }
                return true
            }
        }

        return false
    }
}

enum ClipboardHistoryStorage {
    private static let pluginID = "me.touch.clipboard"

    static func prepareDatabaseURL(applicationSupportURL: URL? = nil) throws -> URL {
        let root = applicationSupportURL ?? defaultApplicationSupportURL()
        let directory = featureDirectory(applicationSupportURL: root)
        let legacyDirectory = root
            .appendingPathComponent("一念", isDirectory: true)
            .appendingPathComponent("Clipboard", isDirectory: true)
        let fileManager = FileManager.default

        if !fileManager.fileExists(atPath: directory.path),
           fileManager.fileExists(atPath: legacyDirectory.path) {
            try fileManager.createDirectory(
                at: directory.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.moveItem(at: legacyDirectory, to: directory)
        } else {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        return directory.appendingPathComponent("history.sqlite", isDirectory: false)
    }

    private static func featureDirectory(applicationSupportURL: URL) -> URL {
        applicationSupportURL
            .appendingPathComponent("Touch", isDirectory: true)
            .appendingPathComponent("Features", isDirectory: true)
            .appendingPathComponent(pluginID, isDirectory: true)
    }

    private static func defaultApplicationSupportURL() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
    }
}

private final class ClipboardPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    var keyHandler: ((NSEvent) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let keyHandler, keyHandler(event) {
            return
        }
        super.sendEvent(event)
    }
}

@MainActor
final class ClipboardWorkspaceModel: ObservableObject {
    struct CopyConfirmation: Equatable {
        let title: String
        let detail: String
    }

    struct Item: Identifiable {
        let entry: ClipboardEntry
        /// 仅 fixture 和主动读取的单条内容持有完整载荷；生产列表只持有摘要。
        let content: ClipboardContent?
        let textPreview: String
        var id: UUID { entry.id }

        init(entry: ClipboardEntry, content: ClipboardContent?) {
            self.entry = entry
            self.content = content
            if case let .text(value) = content { textPreview = String(value.prefix(240)) }
            else { textPreview = "" }
        }

        init(summary: ClipboardHistorySummary) {
            entry = summary.entry
            content = nil
            textPreview = summary.textPreview ?? ""
        }

        var searchText: String {
            if case let .text(value) = content { return value }
            return entry.kind == .image ? "图片 image" : textPreview
        }
    }

    @Published var query = "" { didSet { scheduleDebouncedRefresh() } }
    @Published private(set) var showsFavoritesOnly = false
    @Published private(set) var items: [Item] = []
    @Published var selectedIndex: Int? = 0
    @Published private(set) var statusMessage: String?
    @Published private(set) var isKeyMissingWithRetainedHistory = false
    @Published private(set) var copyConfirmation: CopyConfirmation?
    @Published private(set) var imagePreviewItem: Item?
    @Published private(set) var hasMoreHistory = false
    @Published private(set) var isLoadingHistory = false
    private var nextHistoryOffset: Int?
    private var copyTask: Task<Void, Never>?
    var isPanelVisible = false
    private let repository: EncryptedClipboardRepository?
    private let writesToSystemPasteboard: Bool
    private var fixtureItems: [Item]?
    private var timer: Timer?
    private var changeCount: Int?
    private var refreshTask: Task<Void, Never>?
    private var queryDebounceTask: Task<Void, Never>?
    private var copyFeedbackTask: Task<Void, Never>?

    nonisolated private static let maximumRecordedTextUTF8Bytes = 2 * 1024 * 1024
    nonisolated private static let maximumRecordedImageBytes = 32 * 1024 * 1024
    nonisolated private static let ignoredPasteboardTypeRawValues: Set<String> = [
        "org.nspasteboard.ConcealedType",
        "org.nspasteboard.TransientType",
        "org.nspasteboard.AutoGeneratedType",
        "com.agilebits.onepassword",
        "de.petermaurer.TransientPasteboardType"
    ]

    nonisolated static func containsSensitiveOrTransientType(
        _ types: [NSPasteboard.PasteboardType]?
    ) -> Bool {
        guard let types else { return false }
        return types.contains { ignoredPasteboardTypeRawValues.contains($0.rawValue) }
    }

    init(databaseURL: URL) {
        writesToSystemPasteboard = true
        fixtureItems = nil
        changeCount = NSPasteboard.general.changeCount
        do {
            repository = try EncryptedClipboardRepository(
                databaseURL: databaseURL,
                keyProvider: KeychainClipboardKeyProvider()
            )
        } catch {
            repository = nil
            statusMessage = "剪贴板历史不可用：\(error.localizedDescription)"
        }
        refresh()
    }

    init(storageFailure: Error) {
        repository = nil
        writesToSystemPasteboard = true
        fixtureItems = nil
        changeCount = NSPasteboard.general.changeCount
        statusMessage = "剪贴板历史不可用：\(storageFailure.localizedDescription)"
    }

    init(repository: EncryptedClipboardRepository) {
        self.repository = repository
        writesToSystemPasteboard = false
        fixtureItems = nil
        changeCount = nil
    }

    init(fixtureItems: [Item]) {
        repository = nil
        writesToSystemPasteboard = false
        self.fixtureItems = fixtureItems
        changeCount = nil
        items = fixtureItems
        updateSelection()
        statusMessage = "安全界面验收模式 · 不读取、不写入系统剪贴板"
    }

    var selectedItem: Item? {
        guard let selectedIndex, items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }

    func showImagePreview(_ item: Item) {
        guard item.entry.kind == .image else { return }
        imagePreviewItem = item
    }

    func dismissImagePreview() { imagePreviewItem = nil }

    func loadContent(for item: Item) async throws -> ClipboardContent {
        try Task.checkCancellation()
        if let content = item.content { return content }
        guard let repository, let content = try await repository.content(for: item.id) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try Task.checkCancellation()
        return content
    }

    func selectNext() {
        guard !items.isEmpty else {
            selectedIndex = nil
            return
        }
        if let current = selectedIndex {
            selectedIndex = min(current + 1, items.count - 1)
        } else {
            selectedIndex = 0
        }
    }

    func selectPrevious() {
        guard !items.isEmpty else {
            selectedIndex = nil
            return
        }
        if let current = selectedIndex {
            selectedIndex = max(current - 1, 0)
        } else {
            selectedIndex = 0
        }
    }

    func copySelected(andClose panel: NSPanel? = nil, willClose: (() -> Void)? = nil) {
        guard let index = selectedIndex else { return }
        copyItem(at: index, andClose: panel, willClose: willClose)
    }

    func copyItem(at index: Int, andClose panel: NSPanel? = nil, willClose: (() -> Void)? = nil) {
        guard items.indices.contains(index) else { return }
        selectedIndex = index
        let item = items[index]
        let complete: @MainActor (Item) -> Void = { [weak self, weak panel] loaded in
            guard self?.copy(loaded) == true, let panel else { return }
            willClose?()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { panel.close() }
        }
        copyTask?.cancel()
        if item.content != nil { complete(item); return }
        copyTask = Task { [weak self] in
            guard let self else { return }
            do {
                let content = try await loadContent(for: item)
                try Task.checkCancellation()
                complete(Item(entry: item.entry, content: content))
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled else { return }
                statusMessage = "读取剪贴板内容失败：\(error.localizedDescription)"
            }
        }
    }

    private func updateSelection() {
        if items.isEmpty {
            selectedIndex = nil
        } else if let current = selectedIndex, items.indices.contains(current) {
            // Keep current selection
        } else {
            selectedIndex = 0
        }
    }

    func resetSelection() {
        if items.isEmpty {
            selectedIndex = nil
        } else {
            selectedIndex = 0
        }
    }

    static func makeFixtureItems() -> [Item] {
        let textID = UUID(uuidString: "10000000-0000-0000-0000-000000000001") ?? UUID()
        let imageID = UUID(uuidString: "10000000-0000-0000-0000-000000000002") ?? UUID()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let baseDate = calendar.date(
            from: DateComponents(year: 2026, month: 7, day: 23, hour: 12)
        ) ?? Date(timeIntervalSince1970: 1_774_243_200)
        return [
            Item(
                entry: .init(id: textID, createdAt: baseDate, kind: .text),
                content: .text(
                    "方案 A · 单列大卡片\n这是一条固定的安全验收文本，用于检查长内容排版、搜索和复制反馈。"
                )
            ),
            Item(
                entry: .init(
                    id: imageID,
                    createdAt: baseDate.addingTimeInterval(-120),
                    kind: .image,
                    isFavorite: true
                ),
                content: .image(makeFixtureImageData())
            )
        ]
    }

    var isMonitoring: Bool { timer != nil }

    func startMonitoring() {
        guard fixtureItems == nil else { return }
        guard timer == nil else { return }
        changeCount = NSPasteboard.general.changeCount
        if isPanelVisible {
            refresh()
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.readPasteboardIfChanged() }
        }
    }

    func stopMonitoring() {
        timer?.invalidate()
        timer = nil
        queryDebounceTask?.cancel()
        copyFeedbackTask?.cancel()
    }

    func releaseCachedHistoryIfNeeded() {
        isPanelVisible = false
        guard fixtureItems == nil else { return }
        queryDebounceTask?.cancel()
        refreshTask?.cancel()
        copyTask?.cancel()
        imagePreviewItem = nil
        items = []
        nextHistoryOffset = nil
        hasMoreHistory = false
        isLoadingHistory = false
    }

    private func scheduleDebouncedRefresh() {
        queryDebounceTask?.cancel()
        refreshTask?.cancel()
        nextHistoryOffset = nil
        hasMoreHistory = false
        isLoadingHistory = false
        if fixtureItems == nil { items = []; selectedIndex = nil }
        if fixtureItems != nil || query.isEmpty {
            refresh()
            return
        }
        queryDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            self?.refresh()
        }
    }

    func refresh() {
        queryDebounceTask?.cancel()
        refreshTask?.cancel()
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let showsFavoritesOnly = showsFavoritesOnly
        if let fixtureItems {
            items = fixtureItems.filter {
                (!showsFavoritesOnly || $0.entry.isFavorite)
                    && (query.isEmpty || $0.searchText.localizedCaseInsensitiveContains(query))
            }
            updateSelection()
            return
        }
        nextHistoryOffset = nil
        hasMoreHistory = false
        items = []
        loadHistoryPage(offset: 0, appending: false)
    }

    func loadMoreHistory() {
        guard !isLoadingHistory, let nextHistoryOffset else { return }
        loadHistoryPage(offset: nextHistoryOffset, appending: true)
    }

    private func loadHistoryPage(offset: Int, appending: Bool) {
        guard let repository else { return }
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let favoritesOnly = showsFavoritesOnly
        isLoadingHistory = true
        refreshTask = Task { [weak self] in
            do {
                let page = try await repository.historyPage(query: query, favoritesOnly: favoritesOnly, offset: offset)
                try Task.checkCancellation()
                guard let self, self.query.trimmingCharacters(in: .whitespacesAndNewlines) == query,
                      self.showsFavoritesOnly == favoritesOnly else { return }
                let loaded = page.items.map(Item.init(summary:))
                if appending {
                    let existing = Set(items.map(\.id))
                    items += loaded.filter { !existing.contains($0.id) }
                } else { items = loaded }
                nextHistoryOffset = page.nextOffset
                hasMoreHistory = page.nextOffset != nil
                isLoadingHistory = false
                updateSelection()
                isKeyMissingWithRetainedHistory = page.isKeyMissingWithRetainedHistory
                statusMessage = page.isKeyMissingWithRetainedHistory
                    ? "剪贴板密钥已丢失，历史已保留但暂时无法解密；请恢复钥匙串密钥后重试，或重置剪贴板数据。"
                    : (page.skippedUnreadableCount == 0 ? nil : "已跳过 \(page.skippedUnreadableCount) 条无法读取的记录（已保留）")
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled else { return }
                self?.isLoadingHistory = false
                self?.statusMessage = "读取历史失败：\(error.localizedDescription)"
            }
        }
    }

    func toggleFavoritesFilter() {
        showsFavoritesOnly.toggle()
        refresh()
    }

    @discardableResult
    func copy(_ item: Item) -> Bool {
        guard let content = item.content else { return false }
        if writesToSystemPasteboard {
            let pasteboard = NSPasteboard.general
            let pasteboardItem = NSPasteboardItem()
            let prepared: Bool
            switch content {
            case let .text(text): prepared = pasteboardItem.setString(text, forType: .string)
            case let .image(data):
                let png: Data
                if let source = CGImageSourceCreateWithData(data as CFData, nil),
                   CGImageSourceGetType(source) as String? == UTType.png.identifier {
                    png = data
                } else if let converted = Self.normalizedPNGData(data) {
                    png = converted
                } else {
                    copyConfirmation = nil
                    statusMessage = "复制失败：图片无法读取"
                    return false
                }
                prepared = pasteboardItem.setData(png, forType: .png)
            }
            guard prepared else { statusMessage = "复制失败：无法准备剪贴板内容"; return false }
            pasteboard.clearContents()
            guard pasteboard.writeObjects([pasteboardItem]) else {
                copyConfirmation = nil
                statusMessage = "复制失败，请重试"
                return false
            }
            changeCount = pasteboard.changeCount
        }
        statusMessage = nil
        showCopyConfirmation(for: item)
        return true
    }

    private func showCopyConfirmation(for item: Item) {
        copyFeedbackTask?.cancel()
        let detail: String
        if writesToSystemPasteboard {
            switch item.entry.kind {
            case .text:
                detail = "文本已写入剪贴板"
            case .image:
                detail = "图片已写入剪贴板"
            }
        } else {
            detail = "已预览复制反馈，未改动系统剪贴板"
        }
        copyConfirmation = .init(
            title: "已复制",
            detail: detail
        )
        copyFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.4))
            guard !Task.isCancelled else { return }
            self?.copyConfirmation = nil
        }
    }

    func toggleFavorite(_ item: Item) {
        if fixtureItems != nil {
            fixtureItems = fixtureItems?.map { candidate in
                guard candidate.id == item.id else { return candidate }
                return Item(
                    entry: .init(
                        id: candidate.entry.id,
                        createdAt: candidate.entry.createdAt,
                        kind: candidate.entry.kind,
                        isFavorite: !candidate.entry.isFavorite
                    ),
                    content: candidate.content
                )
            }
            refresh()
            return
        }
        guard let repository else { return }
        Task { [weak self] in
            do {
                try await repository.setFavorite(!item.entry.isFavorite, id: item.id)
                self?.refresh()
            } catch {
                self?.statusMessage = "更新收藏失败：\(error.localizedDescription)"
            }
        }
    }

    func delete(_ item: Item) {
        if fixtureItems != nil {
            fixtureItems?.removeAll { $0.id == item.id }
            refresh()
            return
        }
        guard let repository else { return }
        Task { [weak self] in
            do {
                try await repository.delete(id: item.id)
                self?.refresh()
            } catch {
                self?.statusMessage = "删除失败：\(error.localizedDescription)"
            }
        }
    }

    func clearOrdinaryHistory() {
        if fixtureItems != nil {
            fixtureItems?.removeAll { !$0.entry.isFavorite }
            refresh()
            return
        }
        guard let repository else { return }
        Task { [weak self] in
            do {
                try await repository.clearOrdinaryHistory()
                self?.refresh()
            } catch {
                self?.statusMessage = "清空失败：\(error.localizedDescription)"
            }
        }
    }

    func resetLockedHistory() {
        guard let repository else { return }
        Task { [weak self] in
            do {
                try await repository.resetPluginData()
                self?.isKeyMissingWithRetainedHistory = false
                self?.statusMessage = nil
                self?.refresh()
            } catch {
                self?.statusMessage = "重置失败：\(error.localizedDescription)"
            }
        }
    }

    private func readPasteboardIfChanged() {
        guard fixtureItems == nil else { return }
        let pasteboard = NSPasteboard.general
        let currentChangeCount = pasteboard.changeCount
        guard currentChangeCount != changeCount else { return }
        changeCount = currentChangeCount
        guard let repository else { return }
        guard !Self.containsSensitiveOrTransientType(pasteboard.types) else { return }

        enum RawCapture: Sendable {
            case text(String)
            case rawImage(Data, isAlreadyPNG: Bool)
        }

        let captured: RawCapture?
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            guard text.utf8.count <= Self.maximumRecordedTextUTF8Bytes else { return }
            captured = .text(text)
        } else if let pngData = pasteboard.data(forType: .png) {
            guard pngData.count <= Self.maximumRecordedImageBytes else { return }
            captured = .rawImage(pngData, isAlreadyPNG: true)
        } else if let tiffData = pasteboard.data(forType: .tiff) {
            guard tiffData.count <= Self.maximumRecordedImageBytes else { return }
            captured = .rawImage(tiffData, isAlreadyPNG: false)
        } else {
            captured = nil
        }
        guard let captured else { return }

        Task { [weak self] in
            let preparedContent = await Task.detached(priority: .utility) { () -> ClipboardContent? in
                switch captured {
                case let .text(text):
                    return .text(text)
                case let .rawImage(data, isAlreadyPNG):
                    if isAlreadyPNG,
                       let source = CGImageSourceCreateWithData(data as CFData, nil),
                       CGImageSourceGetType(source) as String? == UTType.png.identifier {
                        return .image(data)
                    }
                    return Self.normalizedPNGData(data).map(ClipboardContent.image)
                }
            }.value
            guard let preparedContent else { return }
            do {
                _ = try await repository.record(preparedContent)
                if self?.isPanelVisible == true {
                    self?.refresh()
                }
            } catch ClipboardRepositoryError.keyUnavailable {
                self?.isKeyMissingWithRetainedHistory = true
                self?.statusMessage = "剪贴板密钥不可用，既有历史已保留；请恢复钥匙串密钥后重试，或点击重置剪贴板数据。"
            } catch {
                self?.statusMessage = "保存剪贴板失败：\(error.localizedDescription)"
            }
        }
    }

    nonisolated static func normalizedPNGData(_ data: Data) -> Data? {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let encoded = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            encoded,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return encoded as Data
    }

    private static func makeFixtureImageData() -> Data {
        let image = NSImage(size: NSSize(width: 960, height: 540), flipped: false) { bounds in
            NSColor(calibratedRed: 0.11, green: 0.13, blue: 0.17, alpha: 1).setFill()
            bounds.fill()

            let glow = NSBezierPath(ovalIn: NSRect(x: 590, y: 170, width: 310, height: 310))
            NSColor(calibratedRed: 0.38, green: 0.46, blue: 0.98, alpha: 0.34).setFill()
            glow.fill()

            let cardRect = NSRect(x: 72, y: 78, width: 816, height: 384)
            let card = NSBezierPath(roundedRect: cardRect, xRadius: 34, yRadius: 34)
            NSColor(calibratedWhite: 1, alpha: 0.10).setFill()
            card.fill()
            NSColor(calibratedWhite: 1, alpha: 0.22).setStroke()
            card.lineWidth = 2
            card.stroke()

            let title = "一念 · 安全剪贴板预览" as NSString
            title.draw(
                in: NSRect(x: 126, y: 288, width: 700, height: 72),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 36, weight: .bold),
                    .foregroundColor: NSColor.white
                ]
            )
            let subtitle = "固定生成的图片 fixture · 不读取真实剪贴板" as NSString
            subtitle.draw(
                in: NSRect(x: 128, y: 230, width: 690, height: 48),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 20, weight: .medium),
                    .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.72)
                ]
            )
            return true
        }
        guard let tiffData = image.tiffRepresentation,
              let representation = NSBitmapImageRep(data: tiffData),
              let pngData = representation.representation(using: .png, properties: [:]) else {
            return Data()
        }
        return pngData
    }
}

private struct ClipboardWorkspaceView: View {
    @ObservedObject var model: ClipboardWorkspaceModel
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var presentsClearConfirmation = false
    @State private var presentsResetKeyConfirmation = false

    private var theme: ThemeDefinition { ThemeRegistry.shared.definition(for: themeStore.theme) }

    var body: some View {
        ZStack {
            FeatureWorkspaceBackground(
                theme: theme,
                reduceTransparency: reduceTransparency,
                themeColorOpacity: themeStore.themeColorOpacity
            )
            VStack(spacing: 0) {
                Color.clear.frame(height: 28)
                header
                Rectangle().fill(theme.card.border.color.opacity(0.55)).frame(height: 1)
                content
            }
            .disabled(model.imagePreviewItem != nil)
            .accessibilityHidden(model.imagePreviewItem != nil)

            if let confirmation = model.copyConfirmation {
                ThemeStatusToast(
                    title: confirmation.title,
                    detail: confirmation.detail,
                    systemName: "checkmark",
                    theme: theme
                )
                .accessibilityIdentifier("clipboard.copy-toast")
                .transition(reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity))
                .zIndex(10)
            }

            if presentsClearConfirmation {
                ZStack {
                    Color.black.opacity(0.35)
                        .ignoresSafeArea()
                    VStack(spacing: 14) {
                        HStack(spacing: 8) {
                            Image(systemName: "trash.fill")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(theme.text.failure.color)
                            Text(presentsResetKeyConfirmation ? "重置剪贴板数据" : "清空非收藏历史")
                                .font(.system(size: 15, weight: .bold))
                                .foregroundStyle(theme.text.primary.color)
                        }
                        Text(
                            presentsResetKeyConfirmation
                                ? "将永久清除所有无法解密的历史与收藏记录，并重新生成新的加密密钥。此操作不可恢复。"
                                : "确定要清空所有未收藏的剪贴板历史记录吗？此操作不可恢复。"
                        )
                            .font(.system(size: 12))
                            .foregroundStyle(theme.text.secondary.color)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                        HStack(spacing: 12) {
                            Button("取消") {
                                presentsClearConfirmation = false
                                presentsResetKeyConfirmation = false
                            }
                            .font(.system(size: 12))
                            .foregroundStyle(theme.text.secondary.color)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(theme.shortcut.fill.color, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .buttonStyle(.plain)

                            Button(presentsResetKeyConfirmation ? "确认重置" : "确认清空") {
                                let shouldResetKey = presentsResetKeyConfirmation
                                presentsClearConfirmation = false
                                presentsResetKeyConfirmation = false
                                if shouldResetKey {
                                    model.resetLockedHistory()
                                } else {
                                    model.clearOrdinaryHistory()
                                }
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(theme.text.failure.color, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("clipboard.clear-confirm")
                        }
                    }
                    .padding(18)
                    .frame(width: 320)
                    .background {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(theme.panel.fallback.color)
                            .overlay {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .stroke(theme.panel.edgeBorder.color, lineWidth: 1)
                            }
                    }
                    .shadow(color: theme.panel.shadow.color.color, radius: 20, x: 0, y: 8)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
                .zIndex(20)
            }

            if let item = model.imagePreviewItem {
                ClipboardImagePreviewView(data: Data(), theme: theme, onClose: model.dismissImagePreview, loadData: {
                    guard case let .image(data) = try await model.loadContent(for: item) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    return data
                })
                    .id(item.id)
                    .padding(.top, 28)
                    .zIndex(30)
            }
        }
        .frame(minWidth: 780, minHeight: 500)
        .clipShape(RoundedRectangle(cornerRadius: theme.panel.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: theme.panel.cornerRadius, style: .continuous)
                .stroke(theme.panel.edgeBorder.color, lineWidth: 0.5)
        }
        .ignoresSafeArea(.container, edges: .top)
        .preferredColorScheme(theme.preferredColorScheme)
        .tint(theme.interactiveAccent.color)
        .animation(reduceMotion ? nil : .easeOut(duration: theme.motion.duration), value: model.copyConfirmation)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: presentsClearConfirmation)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "clipboard")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.icon.neutral.color)
                .frame(width: 32, height: 32)
                .background(theme.icon.container.color, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("剪贴板")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(theme.text.primary.color)
                Text("最多保留 100 条")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(theme.text.secondary.color)
            }
            Spacer()
            HStack(spacing: 8) {
                ThemeIconButton(
                    systemName: model.showsFavoritesOnly ? "star.fill" : "star",
                    tooltip: model.showsFavoritesOnly ? "查看全部历史" : "查看收藏",
                    accessibilityLabel: model.showsFavoritesOnly ? "查看全部剪贴板历史" : "查看收藏的剪贴板历史",
                    theme: theme,
                    isSelected: model.showsFavoritesOnly,
                    action: model.toggleFavoritesFilter
                )
                .accessibilityValue(model.showsFavoritesOnly ? "仅显示收藏" : "显示全部历史")
                .accessibilityIdentifier("clipboard.favorites-filter")

                ThemeIconButton(
                    systemName: "trash",
                    tooltip: "清空非收藏历史",
                    accessibilityLabel: "清空非收藏历史",
                    theme: theme,
                    tint: theme.text.failure.color,
                    action: { presentsClearConfirmation = true }
                )
                .accessibilityIdentifier("clipboard.clear")
            }
        }
        .padding(.horizontal, 22)
        .frame(height: 58)
    }

    private var content: some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(theme.icon.neutral.color)
                TextField("搜索剪贴板历史", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(theme.text.primary.color)
                    .accessibilityIdentifier("clipboard.search")
                Text("\(model.items.count) 项")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(theme.text.weak.color)
                    .accessibilityIdentifier("clipboard.item-count")
            }
            .padding(.horizontal, 13)
            .frame(height: 42)
            .background(theme.search.fill.color, in: RoundedRectangle(cornerRadius: theme.card.cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: theme.card.cornerRadius, style: .continuous).stroke(theme.search.border.color, lineWidth: 1))

            if let status = model.statusMessage {
                HStack(spacing: 10) {
                    Text(status)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(theme.text.secondary.color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("clipboard.status")
                    if model.isKeyMissingWithRetainedHistory {
                        Button {
                            presentsResetKeyConfirmation = true
                            presentsClearConfirmation = true
                        } label: {
                            Text("重置剪贴板数据")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    theme.text.failure.color,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("clipboard.reset-key")
                    }
                }
            }

            if model.items.isEmpty, model.isLoadingHistory {
                Text("正在读取历史…")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.text.secondary.color)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("clipboard.loading")
            } else if model.items.isEmpty {
                ThemedEmptyStateView(
                    systemImage: emptyStateSymbol,
                    title: emptyStateTitle,
                    message: emptyStateDetail ?? "系统剪贴板中有新复制的内容时，会自动安全加密并保留在这里",
                    theme: theme,
                    tipShortcut: hasSearchQuery ? nil : "快捷键 ⌘ + C 复制即可记录"
                )
                .accessibilityIdentifier("clipboard.empty-state")
            } else {
                HStack(alignment: .top, spacing: 14) {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 8) {
                            ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                                ClipboardHistoryRow(
                                    item: item,
                                    theme: theme,
                                    isSelected: model.selectedIndex == index,
                                    shortcutIndex: index < 9 ? index + 1 : nil,
                                    onCopy: {
                                        model.copyItem(at: index)
                                    },
                                    onFavorite: { model.toggleFavorite(item) },
                                    onDelete: { model.delete(item) },
                                    onPreview: { model.showImagePreview(item) },
                                    loadContent: { try await model.loadContent(for: item) }
                                )
                                .id(item.id)
                            }
                            if model.hasMoreHistory {
                                Button(model.isLoadingHistory ? "正在加载…" : "加载更多历史") { model.loadMoreHistory() }
                                    .foregroundStyle(theme.interactiveAccent.color)
                                    .padding(10)
                                    .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
                                    .disabled(model.isLoadingHistory)
                                    .accessibilityIdentifier("clipboard.load-more")
                            }
                        }
                        .padding(.top, 4)
                        .padding(.bottom, 8)
                    }
                    .scrollFadeMask(top: 8, bottom: 8)
                    .scrollIndicators(.hidden)
                    .onChange(of: model.selectedIndex) { _, newIndex in
                        if let newIndex, model.items.indices.contains(newIndex) {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                                proxy.scrollTo(model.items[newIndex].id, anchor: .center)
                            }
                        }
                    }
                }
                .frame(width: 340)

                previewPane
                    .frame(minWidth: 320)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 18)
    }

    /// 右侧预览：完整展示当前选中的历史项，并提供复制、收藏、删除。
    @ViewBuilder
    private var previewPane: some View {
        if let item = model.selectedItem, let index = model.selectedIndex {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Text(previewTitle(for: item))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.text.primary.color)
                    Spacer()
                    ThemeIconButton(
                        systemName: item.entry.isFavorite ? "star.fill" : "star",
                        tooltip: item.entry.isFavorite ? "取消收藏" : "收藏",
                        accessibilityLabel: item.entry.isFavorite ? "取消收藏" : "收藏",
                        theme: theme,
                        isSelected: item.entry.isFavorite,
                        action: { model.toggleFavorite(item) }
                    )
                    ThemeIconButton(
                        systemName: "trash",
                        tooltip: "删除",
                        accessibilityLabel: "删除历史项",
                        theme: theme,
                        tint: theme.text.failure.color,
                        action: { model.delete(item) }
                    )
                }
                ClipboardDetailContent(item: item, theme: theme,
                    loadContent: { try await model.loadContent(for: item) },
                    onPreview: { model.showImagePreview(item) })
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(theme.card.fill.color, in: RoundedRectangle(cornerRadius: theme.card.cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: theme.card.cornerRadius, style: .continuous)
                        .stroke(theme.card.border.color, lineWidth: 1)
                )
                HStack {
                    Text(previewMeta(for: item))
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .foregroundStyle(theme.text.weak.color)
                    Spacer(minLength: 8)
                    Button { model.copyItem(at: index) } label: {
                        Text("复制")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 16)
                            .frame(height: 30)
                            .background(theme.interactiveAccent.color, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("clipboard.detail.copy")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func previewTitle(for item: ClipboardWorkspaceModel.Item) -> String {
        switch item.entry.kind {
        case .text: "文本"
        case .image: "图片"
        }
    }

    private func previewMeta(for item: ClipboardWorkspaceModel.Item) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        let date = formatter.string(from: item.entry.createdAt)
        return date
    }

    private var hasSearchQuery: Bool {
        !model.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var emptyStateSymbol: String {
        if hasSearchQuery { return "magnifyingglass" }
        if model.showsFavoritesOnly { return "star" }
        return "clipboard"
    }

    private var emptyStateTitle: String {
        if hasSearchQuery { return "没有找到相关历史" }
        if model.showsFavoritesOnly { return "暂无收藏内容" }
        return "剪贴板历史为空"
    }

    private var emptyStateDetail: String? {
        if hasSearchQuery { return "请尝试其他关键词或搜索文本片段" }
        if model.showsFavoritesOnly { return "点击历史卡片右上角的星标即可快速收藏常用片段" }
        return nil
    }
}

private struct ClipboardHistoryRow: View {
    let item: ClipboardWorkspaceModel.Item
    let theme: ThemeDefinition
    let isSelected: Bool
    let shortcutIndex: Int?
    let onCopy: () -> Void
    let onFavorite: () -> Void
    let onDelete: () -> Void
    let onPreview: () -> Void
    let loadContent: @MainActor () async throws -> ClipboardContent
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button(action: onCopy) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: itemSymbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(isSelected ? theme.interactiveAccent.color : theme.icon.neutral.color)
                            .frame(width: 28, height: 28)
                            .background(theme.icon.container.color, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        Text(itemTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(isSelected ? theme.text.primary.color : theme.text.secondary.color)

                        if let shortcutIndex {
                            Text("⌘\(shortcutIndex)")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(isSelected ? theme.interactiveAccent.color : theme.text.weak.color)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(
                                    isSelected ? theme.interactiveAccent.color.opacity(0.16) : theme.shortcut.fill.color,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                        }

                        Text(chineseDateText(item.entry.createdAt))
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(theme.text.weak.color)
                            .accessibilityIdentifier(
                                "clipboard.date.\(item.id.uuidString.lowercased())"
                            )
                        Spacer(minLength: isImage ? 112 : 76)
                    }

                    itemPreview
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .background(
                    (isSelected ? theme.interactiveAccent.color.opacity(0.08) : (isHovered ? theme.card.hoverFill.color : theme.card.fill.color)).opacity(0.96),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(
                            isSelected ? theme.interactiveAccent.color : (isHovered ? theme.card.hoverBorder.color : theme.card.border.color),
                            lineWidth: isSelected ? 1.5 : 1
                        )
                )
                .shadow(
                    color: (isSelected ? theme.interactiveAccent.color.opacity(0.22) : (isHovered ? theme.card.hoverShadow.color : theme.card.shadow.color).color),
                    radius: isSelected ? 8 : (isHovered ? theme.card.hoverShadow.radius : theme.card.shadow.radius),
                    x: 0,
                    y: isSelected ? 2 : (isHovered ? theme.card.hoverShadow.y : theme.card.shadow.y)
                )
            }
            .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
            .help("单击复制，或按 ↵ 回车复制")
            .accessibilityLabel("复制\(itemTitle)历史项")
            .accessibilityValue(itemAccessibilityValue)
            .accessibilityIdentifier("clipboard.item.\(item.id.uuidString.lowercased())")

            if isImage || isHovered || item.entry.isFavorite {
                HStack(spacing: 3) {
                    HStack(spacing: 3) {
                        ThemeIconButton(systemName: item.entry.isFavorite ? "star.fill" : "star", tooltip: item.entry.isFavorite ? "取消收藏" : "收藏", accessibilityLabel: item.entry.isFavorite ? "取消收藏" : "收藏", theme: theme, action: onFavorite)
                        ThemeIconButton(systemName: "trash", tooltip: "删除", accessibilityLabel: "删除历史项", theme: theme, tint: theme.text.failure.color, action: onDelete)
                    }
                    .opacity(isHovered || item.entry.isFavorite ? 1 : 0)
                    .disabled(!isHovered && !item.entry.isFavorite)
                    .accessibilityHidden(!isHovered && !item.entry.isFavorite)

                    if isImage {
                        ThemeIconButton(systemName: "arrow.up.left.and.arrow.down.right", tooltip: "查看大图", accessibilityLabel: "查看剪贴板图片大图", theme: theme, action: onPreview)
                            .accessibilityIdentifier("clipboard.image.open-preview")
                    }
                }
                .padding(.top, 10)
                .padding(.trailing, 10)
                .transition(.opacity)
            }
        }
        .onHover { isHovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: theme.motion.duration), value: isHovered)
        .animation(reduceMotion ? nil : .easeOut(duration: theme.motion.duration), value: isSelected)
    }

    private var itemSymbol: String {
        switch item.entry.kind {
        case .text: "text.alignleft"
        case .image: "photo"
        }
    }

    private var isImage: Bool {
        item.entry.kind == .image
    }

    private var itemTitle: String {
        switch item.entry.kind {
        case .text: "文本"
        case .image: "图片"
        }
    }

    private var itemAccessibilityValue: String {
        item.entry.kind == .image ? "剪贴板图片预览" : item.textPreview
    }

    private func chineseDateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy年M月d日"
        return formatter.string(from: date)
    }

    @ViewBuilder
    private var itemPreview: some View {
        if item.entry.kind == .text {
            Text(item.textPreview)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(theme.text.primary.color)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(10)
                .background(theme.panel.fallback.color.opacity(0.38), in: RoundedRectangle(cornerRadius: 14))
                .accessibilityIdentifier("clipboard.text-preview.\(item.id.uuidString.lowercased())")
        } else {
            ClipboardDetailContent(item: item, theme: theme, maximumPixelDimension: 384,
                loadContent: loadContent, onPreview: onPreview)
                .frame(maxWidth: .infinity, minHeight: 90, maxHeight: 110)
                .accessibilityIdentifier("clipboard.image-preview")
        }
    }
}

/// 离屏即释放缩略图；完整图片密文仅在这个可见项实际读取时才解密。
private struct ClipboardDetailContent: View {
    let item: ClipboardWorkspaceModel.Item
    let theme: ThemeDefinition
    var maximumPixelDimension = 1280
    let loadContent: @MainActor () async throws -> ClipboardContent
    let onPreview: () -> Void
    @State private var text: String?
    @State private var image: CGImage?
    @State private var didFail = false
    @State private var metadata = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Group {
            if let text {
                ScrollView { Text(text).font(.system(size: 13.5)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading) }
                    .accessibilityIdentifier("clipboard.detail.text")
            } else if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .onTapGesture(perform: onPreview)
                    .accessibilityLabel("剪贴板图片预览")
            } else {
                Text(didFail ? "内容无法读取，请重试" : "正在加载…")
                    .font(.system(size: 12)).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            }
            if maximumPixelDimension > 384, !metadata.isEmpty {
                Text(metadata).font(.system(size: 11)).foregroundStyle(theme.text.weak.color)
            }
        }
        .foregroundStyle(theme.text.primary.color)
        .task(id: item.id) {
            text = nil; image = nil; didFail = false; metadata = ""
            do {
                let content = try await loadContent()
                switch content {
                case let .text(value):
                    try Task.checkCancellation()
                    text = value
                    metadata = "\(value.count) 字"
                case let .image(data):
                    let size = maximumPixelDimension
                    let decoder = Task.detached(priority: .utility) {
                        try ClipboardImagePreviewGeometry.thumbnail(data, maximumPixelDimension: size)
                    }
                    let result = try await withTaskCancellationHandler { try await decoder.value }
                        onCancel: { decoder.cancel() }
                    try Task.checkCancellation()
                    image = result
                    metadata = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
                }
            } catch is CancellationError { return }
            catch { if !Task.isCancelled { didFail = true } }
        }
        .onDisappear { text = nil; image = nil; metadata = "" }
    }
}

/// 图片预览只使用内存原图，不生成明文临时文件。
enum ClipboardImagePreviewGeometry {
    static func clampedZoom(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else { return 1 }
        return min(8, max(0.01, value))
    }

    static func nativeSize(pixels: CGSize, displayScale: CGFloat) -> CGSize {
        guard pixels.width.isFinite, pixels.height.isFinite,
              pixels.width > 0, pixels.height > 0 else { return .zero }
        let scale = displayScale.isFinite && displayScale > 0 ? displayScale : 1
        return CGSize(width: pixels.width / scale, height: pixels.height / scale)
    }

    static func fitWidthZoom(pixels: CGSize, viewportWidth: CGFloat, displayScale: CGFloat) -> CGFloat {
        let native = nativeSize(pixels: pixels, displayScale: displayScale)
        guard native.width > 0, viewportWidth.isFinite, viewportWidth > 32 else { return 1 }
        return clampedZoom((viewportWidth - 32) / native.width)
    }

    nonisolated static func thumbnail(_ data: Data, maximumPixelDimension: Int) throws -> CGImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, maximumPixelDimension),
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        return image
    }

    nonisolated static func decode(_ data: Data) throws -> CGImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try Task.checkCancellation()
        return image
    }
}

private struct ClipboardImagePreviewView: View {
    let data: Data
    let theme: ThemeDefinition
    let onClose: () -> Void
    var loadData: (@MainActor () async throws -> Data)? = nil
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var image: CGImage?
    @State private var didFail = false
    @State private var zoomOverride: CGFloat?
    @FocusState private var canvasFocused: Bool

    var body: some View {
        GeometryReader { viewport in
            let pixels = CGSize(width: image?.width ?? 0, height: image?.height ?? 0)
            let zoom = zoomOverride ?? ClipboardImagePreviewGeometry.fitWidthZoom(
                pixels: pixels, viewportWidth: viewport.size.width, displayScale: displayScale
            )
            VStack(spacing: 0) {
                toolbar(pixels: pixels, zoom: zoom)
                Rectangle().fill(theme.card.border.color.opacity(0.4)).frame(height: 1)
                if let image {
                    GeometryReader { canvas in
                        ClipboardImagePreviewCanvas(image: image, zoom: zoom, displayScale: displayScale, viewportSize: canvas.size)
                        .focusable()
                        .focused($canvasFocused)
                        .onAppear { canvasFocused = true }
                        .accessibilityLabel("剪贴板原图，\(image.width)乘\(image.height)像素，可滚动查看")
                        .accessibilityIdentifier("clipboard.image.viewer.canvas")
                    }
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: didFail ? "photo.badge.exclamationmark" : "photo")
                            .font(.system(size: 28, weight: .light))
                        Text(didFail ? "图片无法打开，原始数据可能已损坏" : "正在加载原图…")
                            .font(.system(size: 12))
                    }
                    .foregroundStyle(theme.text.secondary.color)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.panel.fallback.color)
        }
        .accessibilityIdentifier("clipboard.image.viewer")
        .onExitCommand(perform: onClose)
        .task {
            do {
                let original = try await loadData?() ?? data
                try Task.checkCancellation()
                let decoder = Task.detached(priority: .userInitiated) {
                    try ClipboardImagePreviewGeometry.decode(original)
                }
                let decoded = try await withTaskCancellationHandler {
                    try await decoder.value
                } onCancel: { decoder.cancel() }
                try Task.checkCancellation()
                image = decoded
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                didFail = true
            }
        }
    }

    private func toolbar(pixels: CGSize, zoom: CGFloat) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text("图片预览").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text.primary.color)
                Text(image == nil ? "查看原始图片" : "\(Int(pixels.width)) × \(Int(pixels.height)) · 滚动查看长图")
                    .font(.system(size: 10)).foregroundStyle(theme.text.secondary.color)
            }
            Spacer(minLength: 8)
            TextWorkspaceToolbarButton(systemName: "minus", tooltip: "缩小 ⌘−", accessibilityLabel: "缩小图片", theme: theme, size: 28, iconSize: 12) {
                zoomOverride = ClipboardImagePreviewGeometry.clampedZoom(zoom / 1.25)
            }
            .keyboardShortcut("-", modifiers: .command)
            Text("\(Int((zoom * 100).rounded()))%")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(theme.text.secondary.color)
                .frame(width: 42)
                .accessibilityLabel("缩放比例 \(Int((zoom * 100).rounded()))%")
            TextWorkspaceToolbarButton(systemName: "plus", tooltip: "放大 ⌘+", accessibilityLabel: "放大图片", theme: theme, size: 28, iconSize: 12) {
                zoomOverride = ClipboardImagePreviewGeometry.clampedZoom(zoom * 1.25)
            }
            .keyboardShortcut("=", modifiers: .command)
            TextWorkspaceToolbarButton(systemName: "arrow.left.and.right", tooltip: "适应宽度", accessibilityLabel: "图片适应预览宽度", theme: theme, size: 28, iconSize: 12) {
                zoomOverride = nil
            }
            Button { zoomOverride = 1 } label: {
                Text("100%").font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.interactiveAccent.color)
                    .frame(width: 40, height: 28)
                    .background(theme.shortcut.fill.color, in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
            .keyboardShortcut("0", modifiers: .command)
            .help("原始大小：一个图片像素对应一个屏幕像素")
            .accessibilityLabel("查看图片原始大小")
            TextWorkspaceToolbarButton(systemName: "xmark", tooltip: "关闭大图 Esc", accessibilityLabel: "关闭图片预览，返回历史", theme: theme, size: 28, iconSize: 11, action: onClose)
                .accessibilityIdentifier("clipboard.image.viewer.close")
        }
        .padding(.horizontal, 16)
        .frame(height: 58)
    }
}

/// 原生滚动容器只绘制可见像素块，超长图不需要生成整张巨型显示纹理。
private struct ClipboardImagePreviewCanvas: NSViewRepresentable {
    let image: CGImage
    let zoom: CGFloat
    let displayScale: CGFloat
    let viewportSize: CGSize

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.verticalScrollElasticity = .automatic
        scroll.horizontalScrollElasticity = .automatic
        scroll.documentView = ClipboardImageDocumentView()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let document = scroll.documentView as? ClipboardImageDocumentView else { return }
        let oldScale = document.pointsPerPixel
        let oldViewport = scroll.contentView.bounds
        let pixelCenter = CGPoint(x: (oldViewport.midX - 16) / oldScale, y: (oldViewport.midY - 16) / oldScale)
        let wasConfigured = document.isConfigured
        let native = ClipboardImagePreviewGeometry.nativeSize(
            pixels: CGSize(width: image.width, height: image.height), displayScale: displayScale
        )
        document.image = image
        document.pointsPerPixel = native.width / CGFloat(image.width) * zoom
        document.frame.size = CGSize(
            width: max(viewportSize.width, native.width * zoom + 32),
            height: max(viewportSize.height, native.height * zoom + 32)
        )
        document.isConfigured = true
        document.needsDisplay = true
        let origin: CGPoint
        if wasConfigured {
            origin = CGPoint(
                x: max(0, min(document.frame.width - viewportSize.width, pixelCenter.x * document.pointsPerPixel + 16 - viewportSize.width / 2)),
                y: max(0, min(document.frame.height - viewportSize.height, pixelCenter.y * document.pointsPerPixel + 16 - viewportSize.height / 2))
            )
        } else {
            origin = .zero
        }
        scroll.contentView.scroll(to: origin)
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

private final class ClipboardImageDocumentView: NSView {
    var image: CGImage?
    var pointsPerPixel: CGFloat = 1
    var isConfigured = false
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, pointsPerPixel > 0,
              let context = NSGraphicsContext.current?.cgContext else { return }
        let imageFrame = CGRect(x: 16, y: 16, width: CGFloat(image.width) * pointsPerPixel, height: CGFloat(image.height) * pointsPerPixel)
        let visible = dirtyRect.intersection(visibleRect).intersection(imageFrame)
        guard !visible.isEmpty else { return }
        let source = CGRect(
            x: (visible.minX - 16) / pointsPerPixel,
            y: (visible.minY - 16) / pointsPerPixel,
            width: visible.width / pointsPerPixel,
            height: visible.height / pointsPerPixel
        ).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !source.isEmpty, let tile = image.cropping(to: source) else { return }
        let target = CGRect(x: source.minX * pointsPerPixel + 16, y: source.minY * pointsPerPixel + 16, width: source.width * pointsPerPixel, height: source.height * pointsPerPixel)
        context.saveGState()
        context.interpolationQuality = pointsPerPixel == 1 / (window?.backingScaleFactor ?? 1) ? .none : .high
        context.translateBy(x: target.minX, y: target.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(tile, in: CGRect(origin: .zero, size: target.size))
        context.restoreGState()
    }
}
