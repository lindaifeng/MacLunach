import AppKit
import Foundation
import MarkdownPreviewFeature
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor
final class MarkdownPreviewPanelController: NSObject, NSWindowDelegate, FeaturePanelSessionController {
    private let panel: MarkdownEditingPanel
    private let model = MarkdownPreviewModel()
    private let onClose: () -> Void
    private var pendingAction: (() -> Void)?
    private var pendingCancellation: (() -> Void)?
    private var allowsClose = false

    init(themeStore: ThemeStore, onClose: @escaping () -> Void) {
        self.onClose = onClose
        panel = MarkdownEditingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 740),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.closeButton)?.identifier = NSUserInterfaceItemIdentifier("markdown.window.close")
        panel.standardWindowButton(.miniaturizeButton)?.identifier = NSUserInterfaceItemIdentifier("markdown.window.minimize")
        panel.standardWindowButton(.zoomButton)?.identifier = NSUserInterfaceItemIdentifier("markdown.window.zoom")
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = false
        panel.level = .normal
        // 窗口只由原生标题栏拖动，避免编辑区和分栏线被当作窗口拖动区域。
        panel.isMovableByWindowBackground = false
        panel.minSize = NSSize(width: 900, height: 540)
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(
            rootView: MarkdownPanelView(
                model: model,
                onOpenDocument: { [weak self] in self?.openDocument() },
                onSaveDocument: { [weak self] in self?.saveDocument() },
                onReloadDocument: { [weak self] in self?.reloadDocument() },
                onImportDocument: { [weak self] url in self?.loadDocument(at: url) ?? false },
                onCreateDocument: { [weak self] in self?.protectUnsavedChanges { [weak self] in self?.model.createDocument() } },
                onSavePending: { [weak self] in self?.saveAndContinue() },
                onDiscardPending: { [weak self] in self?.discardAndContinue() },
                onCancelPending: { [weak self] in self?.cancelPending() }
            )
            .environmentObject(themeStore)
        )
        installWindowTopDragRegion(in: panel)
        panel.onFind = { [weak self] in self?.model.showsSearch.toggle() }
        panel.onSave = { [weak self] in self?.saveDocument() }
        panel.onOpen = { [weak self] in self?.openDocument() }
        panel.onReload = { [weak self] in self?.reloadDocument() }
    }

    var sessionWindow: NSWindow { panel }
    var remainsVisibleWhenApplicationIsInactive: Bool { true }

    func show() {
        cancelFeaturePanelDismissal(panel)
        TouchScreenPlacement.center(panel)
        presentFeaturePanelWindow(panel)
    }

    private var activeSecurityScopedURL: URL?

    deinit {
        activeSecurityScopedURL?.stopAccessingSecurityScopedResource()
    }

    var hasUnsavedChanges: Bool { model.hasUnsavedChanges }

    func confirmApplicationTermination(_ completion: @escaping (Bool) -> Void) {
        guard pendingAction == nil else { completion(false); return }
        protectUnsavedChanges({ completion(true) }, onCancel: { completion(false) })
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if allowsClose || !model.hasUnsavedChanges { return true }
        protectUnsavedChanges { [weak self] in
            guard let self else { return }
            allowsClose = true
            panel.close()
            allowsClose = false
        }
        return false
    }

    private func protectUnsavedChanges(_ action: @escaping () -> Void, onCancel: (() -> Void)? = nil) {
        guard model.hasUnsavedChanges else { action(); return }
        guard pendingAction == nil else { onCancel?(); return }
        pendingAction = action
        pendingCancellation = onCancel
        model.showsUnsavedConfirmation = true
        panel.makeFirstResponder(nil)
        panel.makeKeyAndOrderFront(nil)
    }

    private func saveAndContinue() {
        let action = pendingAction
        let cancel = pendingCancellation
        pendingAction = nil
        pendingCancellation = nil
        model.showsUnsavedConfirmation = false
        saveDocument { success in
            if success { action?() } else { cancel?() }
        }
    }

    private func discardAndContinue() {
        let action = pendingAction
        pendingAction = nil
        pendingCancellation = nil
        model.showsUnsavedConfirmation = false
        model.discardChanges()
        action?()
    }

    private func cancelPending() {
        let cancel = pendingCancellation
        pendingAction = nil
        pendingCancellation = nil
        model.showsUnsavedConfirmation = false
        cancel?()
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }

    func windowDidResignKey(_ notification: Notification) {
        dismissFeaturePanelAfterResigningKey(panel, keepsVisible: remainsVisibleWhenApplicationIsInactive)
    }

    private func openDocument() {
        let picker = NSOpenPanel()
        picker.allowsMultipleSelection = false
        picker.canChooseDirectories = false
        picker.canChooseFiles = true
        picker.allowedContentTypes = markdownTypes
        picker.message = "选择要编辑和预览的 Markdown 文档"
        picker.beginSheetModal(for: panel) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = picker.url else { return }
            _ = self.loadDocument(at: url)
        }
    }

    @discardableResult
    func loadDocument(at url: URL) -> Bool {
        guard MarkdownDocuments.accepts(url) else { return false }
        let didAccess = url.startAccessingSecurityScopedResource()
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, (values.fileSize ?? 0) <= 20 * 1024 * 1024 else {
                if didAccess { url.stopAccessingSecurityScopedResource() }
                model.statusMessage = "无法打开：请选择不超过 20 MB 的 Markdown 文本文件。"
                return false
            }
            var succeeded = true
            protectUnsavedChanges({ [weak self] in
                guard let self else {
                    if didAccess { url.stopAccessingSecurityScopedResource() }
                    return
                }
                do {
                    // 刷新同一文档时，必须等“保存并继续”完成后再读，避免载入保存前的旧快照。
                    let content = try String(contentsOf: url, encoding: .utf8)
                    if self.activeSecurityScopedURL != url {
                        self.activeSecurityScopedURL?.stopAccessingSecurityScopedResource()
                        self.activeSecurityScopedURL = didAccess ? url : nil
                    } else if didAccess {
                        // 同一 URL 重载不重复累计引用计数
                        url.stopAccessingSecurityScopedResource()
                    }
                    self.model.load(content: content, from: url)
                } catch {
                    if didAccess { url.stopAccessingSecurityScopedResource() }
                    succeeded = false
                    self.model.statusMessage = "无法打开：\(error.localizedDescription)"
                }
            }, onCancel: {
                if didAccess { url.stopAccessingSecurityScopedResource() }
            })
            return succeeded
        } catch {
            if didAccess { url.stopAccessingSecurityScopedResource() }
            model.statusMessage = "无法打开：\(error.localizedDescription)"
            return false
        }
    }

    func showStatus(_ message: String) { model.statusMessage = message }

    private func reloadDocument() {
        guard let fileURL = model.fileURL else {
            model.statusMessage = "请先打开或保存文档。"
            return
        }
        _ = loadDocument(at: fileURL)
    }

    private func saveDocument(completion: @escaping (Bool) -> Void = { _ in }) {
        if let fileURL = model.fileURL {
            completion(writeDocument(to: fileURL))
            return
        }

        let picker = NSSavePanel()
        picker.allowedContentTypes = markdownTypes
        picker.nameFieldStringValue = "未命名.md"
        picker.canCreateDirectories = true
        picker.message = "保存 Markdown 文档"
        picker.beginSheetModal(for: panel) { [weak self] response in
            guard response == .OK, let url = picker.url, let self else { completion(false); return }
            completion(self.writeDocument(to: url))
        }
    }

    private func writeDocument(to url: URL) -> Bool {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            try model.source.write(to: url, atomically: true, encoding: .utf8)
            model.markSaved(at: url)
            return true
        } catch {
            model.statusMessage = "保存失败：\(error.localizedDescription)"
            return false
        }
    }

    private var markdownTypes: [UTType] {
        [UTType(filenameExtension: "md"), UTType(filenameExtension: "markdown"), .plainText].compactMap { $0 }
    }
}

private final class MarkdownEditingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    var onFind: (() -> Void)?
    var onSave: (() -> Void)?
    var onOpen: (() -> Void)?
    var onReload: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "f": onFind?(); return true
            case "s": onSave?(); return true
            case "o": onOpen?(); return true
            case "r": onReload?(); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class MarkdownPreviewModel: ObservableObject {
    @Published var source = """
    # 让阅读，回到内容本身。

    在一念中打开 Markdown，安静地阅读，也能随时记录新的想法。

    ## 从这里开始

    将 **.md 文件拖入窗口**，或点击右上角的文件夹打开文档。你也可以在 Finder 的「打开方式」中选择一念。

    - **阅读**：专注内容，用目录快速跳转。
    - **分栏**：左边编辑，右边预览。
    - **编辑**：为文字留出完整空间。

    > 文档保留在你的电脑中。只有点击保存，才会写入修改。

    ## 不止于文字

    表格、任务列表、图片、公式和图表，都能在这里呈现。

    ```swift
    let thought = "所想即现"
    print(thought)
    ```
    """
    @Published var showsUnsavedConfirmation = false
    private var savedSource = ""
    var hasUnsavedChanges: Bool { source != savedSource }
    init() { savedSource = source }

    @Published var fileName = "未命名文档"
    @Published var fileURL: URL?
    @Published var statusMessage = "实时渲染"
    @Published private(set) var renderedHeadings: [RenderedMarkdownHeading] = []
    @Published var requestedPreviewAnchor: String?
    @Published var scrollRequestRevision = 0
    @Published var openRevision = UUID()
    @Published var showsSearch = false
    @Published var activePreviewAnchor: String?

    func load(content: String, from url: URL) {
        source = content
        savedSource = content
        fileURL = url
        fileName = url.lastPathComponent
        statusMessage = "已打开"
        requestedPreviewAnchor = nil
        renderedHeadings = []
        openRevision = UUID()
    }

    func markSaved(at url: URL) {
        savedSource = source
        fileURL = url
        fileName = url.lastPathComponent
        statusMessage = "已保存"
    }

    func discardChanges() { source = savedSource }

    func createDocument() {
        source = ""
        savedSource = ""
        fileURL = nil
        fileName = "未命名.md"
        statusMessage = "新文档"
    }

    func replaceRenderedHeadings(with headings: [RenderedMarkdownHeading]) {
        guard renderedHeadings != headings else { return }
        renderedHeadings = headings
    }

    func scrollPreview(to anchor: String) {
        requestedPreviewAnchor = anchor
        scrollRequestRevision += 1
    }
}

final class MarkdownOutlineDrawerModel: ObservableObject {
    @Published private(set) var isPresented = false
    @Published private(set) var state: MarkdownOutlineState = .available([])
    @Published private(set) var activeAnchor: String?

    private let builder = MarkdownOutlineBuilder()

    func toggle() {
        isPresented.toggle()
    }

    func update(mode: MarkdownPreviewFeature.MarkdownWorkspaceMode, headings: [RenderedMarkdownHeading]) {
        state = builder.build(renderedHeadings: headings, mode: mode)
        if case let .available(items) = state, !items.contains(where: { $0.id == activeAnchor }) {
            activeAnchor = nil
        }
    }

    func select(anchor: String) {
        activeAnchor = anchor
    }
}

private enum MarkdownWorkspaceMode: String, CaseIterable, Identifiable {
    case reading
    case split
    case editing

    var id: String { rawValue }

    var title: String {
        switch self {
        case .reading: "阅读"
        case .split: "分栏"
        case .editing: "编辑"
        }
    }

    var symbol: String {
        switch self {
        case .reading: "doc.text"
        case .split: "rectangle.split.2x1"
        case .editing: "square.and.pencil"
        }
    }
}

private struct MarkdownPanelView: View {
    @EnvironmentObject private var themeStore: ThemeStore
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: MarkdownPreviewModel
    let onOpenDocument: () -> Void
    let onSaveDocument: () -> Void
    let onReloadDocument: () -> Void
    let onImportDocument: (URL) -> Bool
    let onCreateDocument: () -> Void
    let onSavePending: () -> Void
    let onDiscardPending: () -> Void
    let onCancelPending: () -> Void
    @State private var splitRatio: CGFloat = 0.5
    @State private var splitStartRatio: CGFloat?
    @State private var mode: MarkdownWorkspaceMode = .reading
    @AppStorage("me.touch.markdown-preview.font-size") private var readerFontSize = 16.0
    @State private var searchQuery = ""
    @State private var searchRevision = 0
    @State private var searchesBackwards = false
    @FocusState private var searchIsFocused: Bool
    @State private var splitScrollProgress: CGFloat = 0
    @State private var isDropTarget = false
    @StateObject private var outlineDrawer = MarkdownOutlineDrawerModel()

    private var theme: ThemeDefinition { ThemeRegistry.shared.definition(for: themeStore.theme) }

    var body: some View {
        ZStack {
            PanelThemeBackground(theme: theme, reduceTransparency: reduceTransparency, themeColorOpacity: 0.98)

            VStack(spacing: 0) {
                header
                if model.showsSearch { searchBar }
                Rectangle()
                    .fill(theme.card.border.color.opacity(0.42))
                    .frame(height: 1)
                workspace
                workspaceFooter
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: theme.panel.cornerRadius, style: .continuous))
        .preferredColorScheme(theme.preferredColorScheme)
        .overlay {
            if model.showsUnsavedConfirmation { unsavedConfirmation }
        }
        .overlay {
            RoundedRectangle(cornerRadius: theme.panel.cornerRadius, style: .continuous)
                .stroke(theme.panel.edgeBorder.color, lineWidth: 0.5)
        }
        .overlay {
            if isDropTarget {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(theme.interactiveAccent.color.opacity(0.1))
                    Label("松开以导入 Markdown 文档", systemImage: "doc.badge.arrow.up")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(theme.interactiveAccent.color)
                        .padding(.horizontal, 18)
                        .frame(height: 42)
                        .background(theme.card.fill.color.opacity(0.96), in: Capsule())
                }
                .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: isMarkdownDocument), onImportDocument(url) else {
                return false
            }
            return true
        } isTargeted: { isDropTarget = $0 }
        .onAppear(perform: updateOutline)
        .onChange(of: model.renderedHeadings) { _, _ in updateOutline() }
        .onChange(of: mode) { _, _ in updateOutline() }
        .onChange(of: model.openRevision) { _, _ in mode = .reading }
        .onChange(of: model.activePreviewAnchor) { _, anchor in
            if let anchor { outlineDrawer.select(anchor: anchor) }
        }
        .onChange(of: model.showsSearch) { _, shows in
            if shows {
                if mode == .editing { mode = .split }
                searchIsFocused = true
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private var header: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 28).allowsHitTesting(false)
            HStack(spacing: 14) {
                brandMark
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.fileName == "未命名文档" ? "Markdown" : model.fileName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.text.primary.color).lineLimit(1)
                    Text(model.hasUnsavedChanges ? "有未保存的修改" : "一念 · Markdown 阅读器")
                        .font(.system(size: 10.5)).foregroundStyle(theme.text.secondary.color)
                }
                .frame(minWidth: 80, maxWidth: 220, alignment: .leading)
                Spacer(minLength: 8)
                modeSelector
                Spacer(minLength: 8)
                ThemeIconButton(systemName: "list.bullet.indent", tooltip: "目录", accessibilityLabel: "打开目录", theme: theme, action: outlineDrawer.toggle)
                    .accessibilityIdentifier("markdown.outline.toggle")
                    .disabled(mode == .editing)
                ThemeIconButton(systemName: "magnifyingglass", tooltip: "查找 ⌘F", accessibilityLabel: "查找文档", theme: theme) { model.showsSearch.toggle() }
                    .accessibilityIdentifier("markdown.find")
                ThemeIconButton(systemName: "doc.badge.plus", tooltip: "新建文档", accessibilityLabel: "新建", theme: theme, action: createDocumentAndEdit)
                ThemeIconButton(systemName: "folder", tooltip: "打开文档 ⌘O", accessibilityLabel: "打开", theme: theme, action: onOpenDocument)
                    .accessibilityIdentifier("markdown.open-document")
                ThemeIconButton(systemName: "square.and.arrow.down", tooltip: "保存 ⌘S", accessibilityLabel: "保存", theme: theme, action: onSaveDocument)
                    .accessibilityIdentifier("markdown.save-document")
            }
            .padding(.horizontal, 22).frame(height: 54)
        }
        .background(theme.card.fill.color.opacity(0.26))
    }

    private var workspace: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                if outlineDrawer.isPresented && mode != .editing {
                    MarkdownOutlineDrawer(
                        state: outlineDrawer.state,
                        activeAnchor: outlineDrawer.activeAnchor,
                        theme: theme,
                        reduceTransparency: reduceTransparency,
                        onSelect: { heading in
                            outlineDrawer.select(anchor: heading.id)
                            model.scrollPreview(to: heading.id)
                        }
                    )
                    .frame(width: geometry.size.width < 900 ? 200 : 240)
                    .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))
                }
                switch mode {
                case .reading:
                    previewPane(focused: true)
                case .editing:
                    editorPane(focused: true)
                case .split:
                    GeometryReader { proxy in
                        let contentWidth = max(1, proxy.size.width - 12)
                        HStack(spacing: 0) {
                            editorPane(focused: false).frame(width: contentWidth * splitRatio)
                            splitHandle(contentWidth: contentWidth)
                            previewPane(focused: false).frame(width: contentWidth * (1 - splitRatio))
                        }
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: theme.motion.duration), value: outlineDrawer.isPresented)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func editorPane(focused: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            MarkdownSourceEditor(
                text: $model.source,
                fontSize: focused ? 14 : 13.5,
                horizontalInset: focused ? 38 : 24,
                verticalInset: 28,
                foregroundColor: theme.text.primary.color,
                accentColor: theme.interactiveAccent.color,
                lineNumberColor: markdownLineNumberColor,
                lineNumberBackgroundColor: markdownLineNumberBackgroundColor,
                onImportDocument: { url in
                    guard onImportDocument(url) else { return false }
                    return true
                },
                onScroll: focused ? nil : { splitScrollProgress = $0 }
            )
                .background(theme.card.fill.color.opacity(0.3))
                .overlay(alignment: .leading) {
                    Rectangle()
                        .fill(theme.interactiveAccent.color.opacity(0.18))
                        .frame(width: 1)
                        .offset(x: markdownLineNumberRulerWidth)
                        .allowsHitTesting(false)
                }
                .overlay(alignment: .topLeading) {
                    if model.source.isEmpty {
                        emptyEditorHint
                            .padding(.leading, markdownLineNumberRulerWidth + (focused ? 30 : 24))
                            .padding(.top, 32)
                            .allowsHitTesting(false)
                    }
                }
                .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.card.fill.color.opacity(0.18))
    }

    private func previewPane(focused: Bool) -> some View {
        return VStack(alignment: .leading, spacing: 0) {
            Group {
                if model.source.isEmpty {
                    emptyPreview
                } else {
                    MarkdownWebPreview(
                        source: model.source,
                        documentURL: model.fileURL,
                        fontSize: readerFontSize,
                        isDark: theme.text.primary.red > 0.5,
                        reduceMotion: reduceMotion,
                        palette: .init(
                            primaryText: theme.text.primary.cssRGBA,
                            secondaryText: theme.text.secondary.cssRGBA,
                            weakText: theme.text.weak.cssRGBA,
                            accent: theme.interactiveAccent.cssRGBA,
                            surface: theme.panel.fallback.opaqueCSS,
                            border: theme.card.border.cssRGBA,
                            background: theme.card.fill.opaqueCSS(over: theme.panel.fallback)
                        ),
                        onRenderedHeadings: model.replaceRenderedHeadings,
                        onActiveHeading: { model.activePreviewAnchor = $0 },
                        onOpenDocument: onImportDocument,
                        onStatus: { model.statusMessage = $0 },
                        scrollAnchor: model.requestedPreviewAnchor,
                        scrollRevision: model.scrollRequestRevision,
                        scrollProgress: focused ? nil : splitScrollProgress,
                        searchQuery: model.showsSearch ? searchQuery : "",
                        searchRevision: searchRevision,
                        searchesBackwards: searchesBackwards
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(theme.card.fill.color.opacity(0.22))
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("markdown.rendered")
        .accessibilityLabel("Markdown 预览")
        .accessibilityValue("已渲染：\(model.source)")
    }

    private func splitHandle(contentWidth: CGFloat) -> some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 12)
            .overlay {
                ZStack {
                    Rectangle()
                        .fill(theme.card.border.color.opacity(0.42))
                        .frame(width: 1)
                    Capsule()
                        .fill(theme.interactiveAccent.color.opacity(0.65))
                        .frame(width: 3, height: 32)
                }
            }
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if splitStartRatio == nil {
                            splitStartRatio = splitRatio
                        }
                        let initial = splitStartRatio ?? splitRatio
                        let delta = value.translation.width / contentWidth
                        splitRatio = min(0.75, max(0.25, initial + delta))
                    }
                    .onEnded { _ in
                        splitStartRatio = nil
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { splitRatio = 0.5 }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    NSCursor.resizeLeftRight.set()
                case .ended:
                    NSCursor.arrow.set()
                }
            }
            .accessibilityIdentifier("markdown.split-divider")
            .accessibilityLabel("拖动以调整编辑与预览宽度，双击恢复等宽")
    }

    private var brandMark: some View {
        LauncherFeatureIcon(
            pluginID: "me.touch.markdown-preview",
            fallbackSymbolName: "text.document",
            size: 32,
            fallbackColor: theme.icon.primary.color,
            neutralColor: theme.icon.neutral.color,
            tileColor: theme.card.fill.color
        )
    }

    private var modeSelector: some View {
        HStack(spacing: 2) {
            ForEach(MarkdownWorkspaceMode.allCases) { item in
                Button {
                    mode = item
                } label: {
                    Label(item.title, systemImage: item.symbol)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(
                            theme.interactiveAccent.color.opacity(mode == item ? 1 : 0.78)
                        )
                        .frame(width: 72, height: 31)
                        .background(
                            mode == item ? theme.interactiveAccent.color.opacity(0.12) : Color.clear,
                            in: Capsule()
                        )
                        .overlay {
                            if mode == item {
                                Capsule().stroke(theme.interactiveAccent.color.opacity(0.34), lineWidth: 1)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
                .accessibilityIdentifier("markdown.mode.\(item.rawValue)")
                .accessibilityValue(mode == item ? "已选择" : "未选择")
            }
        }
        .padding(3)
        .background(theme.panel.fallback.color.opacity(0.32), in: Capsule())
    }

    /// 行号使用次级文字色，深浅主题下都保持可读但不抢正文。
    private var markdownLineNumberColor: Color {
        theme.id.isDark
            ? theme.text.secondary.color.opacity(0.9)
            : theme.text.secondary.color
    }

    /// 覆盖 NSRulerView 的系统浅灰底，让行号栏真正融入工作台主题。
    private var markdownLineNumberBackgroundColor: Color {
        theme.card.fill.color
    }

    private var workspaceFooter: some View {
        HStack(spacing: 12) {
            Text(model.statusMessage)
                .lineLimit(1)
                .accessibilityIdentifier("markdown.status")
            Text("·").foregroundStyle(theme.text.weak.color)
            Text("\(model.source.count) 个字符")
                .monospacedDigit()
                .accessibilityIdentifier("markdown.character-count")

            Spacer()

            TextWorkspaceToolbarButton(systemName: "arrow.clockwise", tooltip: "从磁盘重新载入 ⌘R", accessibilityLabel: "重新载入文档", theme: theme, usesPrimaryForeground: true, size: 22, iconSize: 10, action: onReloadDocument)
                .disabled(model.fileURL == nil)
                .accessibilityIdentifier("markdown.reload")

            HStack(spacing: 2) {
                TextWorkspaceToolbarButton(systemName: "minus", tooltip: "缩小字号", accessibilityLabel: "缩小字号", theme: theme, usesPrimaryForeground: true, size: 24, iconSize: 11) {
                    readerFontSize = max(12, readerFontSize - 1)
                }
                .accessibilityIdentifier("markdown.font.decrease")
                Text("\(Int(readerFontSize))")
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 18)
                    .accessibilityLabel("正文字号 \(Int(readerFontSize))")
                TextWorkspaceToolbarButton(systemName: "plus", tooltip: "放大字号", accessibilityLabel: "放大字号", theme: theme, usesPrimaryForeground: true, size: 24, iconSize: 11) {
                    readerFontSize = min(24, readerFontSize + 1)
                }
                .accessibilityIdentifier("markdown.font.increase")
            }

            HStack(spacing: 5) {
                Text("阅读时长")
                Text(readingTime)
                    .monospacedDigit()
            }
            .accessibilityIdentifier("markdown.reading-time")
        }
        .font(.system(size: 11.5, weight: .medium))
        .foregroundStyle(theme.text.secondary.color)
        .padding(.horizontal, 20)
        .frame(height: 40)
        .background(theme.card.fill.color.opacity(0.24))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(theme.card.border.color.opacity(0.34))
                .frame(height: 1)
        }
    }

    private var searchBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").foregroundStyle(theme.text.secondary.color)
            TextField("在文档中查找", text: $searchQuery)
                .textFieldStyle(.plain).font(.system(size: 12))
                .foregroundStyle(theme.text.primary.color)
                .focused($searchIsFocused)
                .onSubmit { searchesBackwards = false; searchRevision += 1 }
                .accessibilityIdentifier("markdown.find.query")
            ThemeIconButton(systemName: "chevron.up", tooltip: "上一处", accessibilityLabel: "查找上一处", theme: theme) {
                searchesBackwards = true; searchRevision += 1
            }
            ThemeIconButton(systemName: "chevron.down", tooltip: "下一处", accessibilityLabel: "查找下一处", theme: theme) {
                searchesBackwards = false; searchRevision += 1
            }
            ThemeIconButton(systemName: "xmark", tooltip: "关闭查找", accessibilityLabel: "关闭查找", theme: theme) {
                model.showsSearch = false
            }
        }
        .padding(.horizontal, 24).frame(height: 44)
        .background(theme.search.fill.color)
    }

    private var unsavedConfirmation: some View {
        ZStack {
            theme.panel.fallback.color.opacity(0.92).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                Text("保留未保存的修改？").font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(theme.text.primary.color)
                Text("保存后继续，或放弃本次修改。取消会保留当前文档。")
                    .font(.system(size: 13)).foregroundStyle(theme.text.secondary.color)
                HStack(spacing: 12) {
                    Button("取消", action: onCancelPending).keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("不保存", action: onDiscardPending)
                    Button("保存并继续", action: onSavePending).keyboardShortcut(.defaultAction)
                }
                .font(.system(size: 12, weight: .semibold))
                .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
                .foregroundStyle(theme.interactiveAccent.color)
            }
            .padding(28).frame(width: 440)
            .background(theme.card.fill.color, in: RoundedRectangle(cornerRadius: 16))
            .accessibilityIdentifier("markdown.unsaved-confirmation")
        }
    }

    private var emptyEditorHint: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("开始编辑")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.text.secondary.color)
            Text("输入 # 标题开始编辑，或拖入 .md 文件到此窗口。")
                .font(.system(size: 11))
                .foregroundStyle(theme.text.weak.color)
        }
    }

    private var emptyPreview: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(theme.interactiveAccent.color)
            Text("等待第一行内容")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(theme.text.primary.color)
            Text("在编辑区写下 Markdown，这张纸会实时成形。")
                .font(.system(size: 11))
                .foregroundStyle(theme.text.secondary.color)
        }
        .frame(maxWidth: .infinity, minHeight: 280)
    }

    private var readingTime: String {
        let minutes = max(1, Int(ceil(Double(model.source.count) / 500.0)))
        return "约 \(minutes) 分钟"
    }

    private func createDocumentAndEdit() {
        onCreateDocument()
        mode = .editing
    }

    private func updateOutline() {
        let outlineMode: MarkdownPreviewFeature.MarkdownWorkspaceMode = switch mode {
        case .reading: .reading
        case .split: .split
        case .editing: .editing
        }
        outlineDrawer.update(mode: outlineMode, headings: model.renderedHeadings)
    }

    private func isMarkdownDocument(_ url: URL) -> Bool {
        MarkdownDocuments.accepts(url)
    }

}

private let markdownLineNumberRulerWidth: CGFloat = 30

@MainActor
private struct MarkdownSourceEditor: NSViewRepresentable {
    @Binding var text: String
    let fontSize: CGFloat
    let horizontalInset: CGFloat
    let verticalInset: CGFloat
    let foregroundColor: Color
    let accentColor: Color
    let lineNumberColor: Color
    let lineNumberBackgroundColor: Color
    let onImportDocument: (URL) -> Bool
    let onScroll: ((CGFloat) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay

        let textView = MarkdownTextView()
        textView.onImportDocument = onImportDocument
        textView.delegate = context.coordinator
        textView.string = text
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.backgroundColor = .clear
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(
            width: scrollView.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.minSize = NSSize(width: 0, height: scrollView.contentSize.height)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.setAccessibilityIdentifier("markdown.source")
        scrollView.documentView = textView
        let lineNumberRuler = MarkdownLineNumberRulerView(scrollView: scrollView, textView: textView)
        scrollView.hasVerticalRuler = true
        scrollView.verticalRulerView = lineNumberRuler
        scrollView.rulersVisible = true
        context.coordinator.attach(
            scrollView: scrollView,
            textView: textView,
            lineNumberRuler: lineNumberRuler
        )
        applyAppearance(to: textView)
        applyAppearance(to: lineNumberRuler)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NSTextView else { return }
        if textView.string != text {
            textView.string = text
        }
        if let textView = textView as? MarkdownTextView {
            textView.onImportDocument = onImportDocument
        }
        applyAppearance(to: textView)
        if let lineNumberRuler = scrollView.verticalRulerView as? MarkdownLineNumberRulerView {
            applyAppearance(to: lineNumberRuler)
            lineNumberRuler.needsDisplay = true
        }
    }

    private func applyAppearance(to textView: NSTextView) {
        textView.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular)
        textView.textColor = NSColor(foregroundColor)
        textView.insertionPointColor = NSColor(accentColor)
        textView.textContainerInset = NSSize(width: horizontalInset, height: verticalInset)
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 5
        textView.defaultParagraphStyle = paragraphStyle
        textView.typingAttributes[.paragraphStyle] = paragraphStyle
    }

    private func applyAppearance(to lineNumberRuler: MarkdownLineNumberRulerView) {
        lineNumberRuler.numberColor = NSColor(lineNumberColor)
        lineNumberRuler.rulerBackgroundColor = NSColor(lineNumberBackgroundColor)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownSourceEditor
        private weak var scrollView: NSScrollView?
        private weak var textView: NSTextView?
        private weak var lineNumberRuler: MarkdownLineNumberRulerView?

        init(parent: MarkdownSourceEditor) {
            self.parent = parent
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        func attach(
            scrollView: NSScrollView,
            textView: NSTextView,
            lineNumberRuler: MarkdownLineNumberRulerView
        ) {
            self.scrollView = scrollView
            self.textView = textView
            self.lineNumberRuler = lineNumberRuler
            scrollView.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(boundsDidChange),
                name: NSView.boundsDidChangeNotification,
                object: scrollView.contentView
            )
        }

        func textDidChange(_ notification: Notification) {
            guard let textView, parent.text != textView.string else { return }
            parent.text = textView.string
            lineNumberRuler?.needsDisplay = true
        }

        @objc private func boundsDidChange() {
            guard let scrollView, let documentView = scrollView.documentView else { return }
            let maximumOffset = max(0, documentView.bounds.height - scrollView.contentView.bounds.height)
            let progress = maximumOffset > 0
                ? min(1, max(0, scrollView.contentView.bounds.origin.y / maximumOffset))
                : 0
            lineNumberRuler?.needsDisplay = true
            parent.onScroll?(progress)
        }
    }
}

@MainActor
private final class MarkdownTextView: NSTextView {
    var onImportDocument: ((URL) -> Bool)?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        markdownURL(from: sender.draggingPasteboard) == nil ? super.draggingEntered(sender) : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        markdownURL(from: sender.draggingPasteboard) == nil ? super.draggingUpdated(sender) : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = markdownURL(from: sender.draggingPasteboard) else {
            return super.performDragOperation(sender)
        }
        return onImportDocument?(url) ?? false
    }

    private func markdownURL(from pasteboard: NSPasteboard) -> URL? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [
            .urlReadingFileURLsOnly: true
        ]
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
        return urls?.first { url in
            let pathExtension = url.pathExtension.lowercased()
            return pathExtension == "md" || pathExtension == "markdown"
        }
    }
}

/// UTF-16 行首缓存；滚动只二分查找，编辑仅重新扫描相邻受影响的行。
struct MarkdownLineStartIndex {
    private(set) var starts = [0]
    private(set) var scannedCharacterCount = 0

    init(_ source: NSString) {
        starts = [0] + Self.lineEnds(in: source, from: 0, to: source.length)
        scannedCharacterCount = source.length
    }

    func lineIndex(at character: Int) -> Int {
        var lower = 0
        var upper = starts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if starts[middle] <= character { lower = middle + 1 }
            else { upper = middle }
        }
        return max(0, lower - 1)
    }

    mutating func update(_ source: NSString, editedRange: NSRange, changeInLength delta: Int) {
        let oldEnd = NSMaxRange(editedRange) - delta
        let first = lineIndex(at: max(0, editedRange.location - 1))
        // 包含编辑边界两侧，正确处理 CR 与 LF 合并或拆开。
        let last = min(starts.count, lineIndex(at: oldEnd + 1) + 1)
        let begin = starts[first]
        let end = last < starts.count ? starts[last] + delta : source.length
        var replacement = Self.lineEnds(in: source, from: begin, to: end)
        if last < starts.count, replacement.last == end { replacement.removeLast() }
        if delta != 0 {
            for position in last..<starts.count { starts[position] += delta }
        }
        starts.replaceSubrange((first + 1)..<last, with: replacement)
        scannedCharacterCount = max(0, end - begin)
    }

    private static func lineEnds(in source: NSString, from begin: Int, to end: Int) -> [Int] {
        var result: [Int] = []
        var cursor = begin
        while cursor < end {
            var lineEnd = 0
            var contentsEnd = 0
            source.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd,
                                for: NSRange(location: cursor, length: 0))
            if lineEnd > contentsEnd { result.append(lineEnd) }
            guard lineEnd > cursor else { break }
            cursor = lineEnd
        }
        return result
    }
}

@MainActor
final class MarkdownLineNumberRulerView: NSRulerView {
    weak var textView: NSTextView?
    var numberColor = NSColor.secondaryLabelColor
    var rulerBackgroundColor = NSColor.clear
    private var lineIndex: MarkdownLineStartIndex

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.textView = textView
        lineIndex = MarkdownLineStartIndex(textView.string as NSString)
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = markdownLineNumberRulerWidth
        NotificationCenter.default.addObserver(
            self, selector: #selector(storageDidEdit(_:)),
            name: NSTextStorage.didProcessEditingNotification, object: textView.textStorage
        )
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func storageDidEdit(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage,
              storage.editedMask.contains(.editedCharacters) else { return }
        lineIndex.update(storage.string as NSString, editedRange: storage.editedRange,
                         changeInLength: storage.changeInLength)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        rulerBackgroundColor.setFill()
        dirtyRect.fill()
        drawHashMarksAndLabels(in: dirtyRect)
    }

    override func drawHashMarksAndLabels(in dirtyRect: NSRect) {
        guard let textView,
              let layoutManager = textView.layoutManager,
              let textContainer = textView.textContainer else { return }

        let origin = textView.textContainerOrigin
        let visibleRect = textView.visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        layoutManager.ensureLayout(forBoundingRect: visibleRect, in: textContainer)
        let visibleGlyphs = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        let visibleCharacters = layoutManager.characterRange(forGlyphRange: visibleGlyphs, actualGlyphRange: nil)
        let source = textView.string as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: numberColor
        ]

        if source.length == 0 {
            let point = convert(
                NSPoint(x: 0, y: textView.textContainerOrigin.y),
                from: textView
            )
            drawLineNumber(1, y: point.y, attributes: attributes)
            return
        }

        var currentLine = lineIndex.lineIndex(at: visibleCharacters.location)
        while currentLine < lineIndex.starts.count {
            let characterIndex = lineIndex.starts[currentLine]
            guard characterIndex < source.length,
                  characterIndex <= NSMaxRange(visibleCharacters) else { break }
            // 可见范围可能从折行的中段开始；逻辑行首不在视口时不强制布局它。
            if characterIndex >= visibleCharacters.location {
                let glyphIndex = layoutManager.glyphIndexForCharacter(at: characterIndex)
                let fragment = layoutManager.lineFragmentRect(
                    forGlyphAt: glyphIndex, effectiveRange: nil, withoutAdditionalLayout: true
                )
                let point = convert(NSPoint(x: 0, y: fragment.minY + origin.y), from: textView)
                if point.y + fragment.height >= dirtyRect.minY, point.y <= dirtyRect.maxY {
                    drawLineNumber(currentLine + 1, y: point.y, attributes: attributes)
                }
            }
            currentLine += 1
        }
        if lineIndex.starts.last == source.length,
           NSMaxRange(visibleCharacters) == source.length,
           layoutManager.extraLineFragmentTextContainer === textContainer {
            let extra = layoutManager.extraLineFragmentRect
            let point = convert(NSPoint(x: 0, y: extra.minY + origin.y), from: textView)
            if point.y + extra.height >= dirtyRect.minY, point.y <= dirtyRect.maxY {
                drawLineNumber(lineIndex.starts.count, y: point.y, attributes: attributes)
            }
        }
    }

    private func drawLineNumber(
        _ lineNumber: Int,
        y: CGFloat,
        attributes: [NSAttributedString.Key: Any]
    ) {
        let label = NSString(string: String(lineNumber))
        let size = label.size(withAttributes: attributes)
        label.draw(
            at: NSPoint(x: ruleThickness - size.width - 7, y: y + 1),
            withAttributes: attributes
        )
    }
}

struct MarkdownWebPreviewPalette: Equatable, Codable {
    let primaryText: String
    let secondaryText: String
    let weakText: String
    let accent: String
    let surface: String
    let border: String
    let background: String
}

private extension ThemeColorToken {
    var cssRGBA: String {
        "rgba(\(Int(red * 255)), \(Int(green * 255)), \(Int(blue * 255)), \(opacity))"
    }

    var opaqueCSS: String {
        "rgb(\(Int((red * 255).rounded())), \(Int((green * 255).rounded())), \(Int((blue * 255).rounded())))"
    }

    func opaqueCSS(over background: ThemeColorToken) -> String {
        let r = Int(((red * opacity + background.red * (1 - opacity)) * 255).rounded())
        let g = Int(((green * opacity + background.green * (1 - opacity)) * 255).rounded())
        let b = Int(((blue * opacity + background.blue * (1 - opacity)) * 255).rounded())
        return "rgb(\(r), \(g), \(b))"
    }
}

private struct MarkdownOutlineDrawer: View {
    let state: MarkdownOutlineState
    let activeAnchor: String?
    let theme: ThemeDefinition
    let reduceTransparency: Bool
    let onSelect: (MarkdownHeading) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.interactiveAccent.color)
                Text("目录")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(theme.text.primary.color)
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 48)

            Rectangle()
                .fill(theme.card.border.color.opacity(0.52))
                .frame(height: 1)

            Group {
                switch state {
                case let .available(headings):
                    if headings.isEmpty {
                        Text("预览中还没有可用标题")
                            .font(.system(size: 11.5))
                            .foregroundStyle(theme.text.secondary.color)
                            .padding(16)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 4) {
                                ForEach(headings) { heading in
                                    outlineRow(heading)
                                }
                            }
                            .padding(10)
                        }
                    }

                case let .restricted(message):
                    VStack(alignment: .leading, spacing: 8) {
                        Image(systemName: "eye.slash")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(theme.interactiveAccent.color)
                        Text(message)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(theme.text.secondary.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(16)
                    .accessibilityIdentifier("markdown.outline.restricted")
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .frame(maxWidth: .infinity)
        .background(
            (reduceTransparency ? theme.panel.fallback.color : theme.card.fill.color.opacity(0.96))
        )
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(theme.card.border.color.opacity(0.7))
                .frame(width: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Markdown 目录")
    }

    private func outlineRow(_ heading: MarkdownHeading) -> some View {
        let isActive = activeAnchor == heading.id
        return Button {
            onSelect(heading)
        } label: {
            Text(heading.title)
                .font(.system(size: 12, weight: isActive ? .bold : .medium))
                .foregroundStyle(isActive ? theme.interactiveAccent.color : theme.text.primary.color)
                .lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .padding(.horizontal, 9)
                .background(
                    isActive ? theme.interactiveAccent.color.opacity(0.14) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(ThemePressButtonStyle(theme: theme, reduceMotion: reduceMotion))
        .padding(.leading, CGFloat(max(0, heading.level - 1)) * 12)
        .accessibilityIdentifier("markdown.outline.item.\(heading.id)")
        .accessibilityLabel("跳转到 \(heading.title)")
        .accessibilityValue(isActive ? "当前标题" : "")
    }
}

/// WebKit 与目录状态之间的唯一桥接点。标题只从已渲染的 DOM 获取，绝不回写
/// `MarkdownPreviewModel.source`，因此目录行为不会改动用户的 Markdown 文本。
enum MarkdownPreviewOutlineBridge {
    static let messageName = "touchMarkdownOutline"

    static func headings(from messageBody: Any) -> [RenderedMarkdownHeading] {
        guard let values = messageBody as? [[String: Any]] else { return [] }
        return values.compactMap { value in
            guard let level = value["level"] as? Int,
                  let title = value["title"] as? String,
                  let anchor = value["anchor"] as? String else {
                return nil
            }
            return RenderedMarkdownHeading(level: level, title: title, anchor: anchor)
        }
    }

    static func scrollToHeadingScript(anchor: String) -> String {
        let encodedAnchor = (try? JSONEncoder().encode(anchor)) ?? Data("\"\"".utf8)
        let literal = String(data: encodedAnchor, encoding: .utf8) ?? "\"\""
        return "document.getElementById(\(literal))?.scrollIntoView({ behavior: 'smooth', block: 'start' });"
    }
}

/// 所有 WebKit 任务及终止状态仅在主线程访问；后台操作只持有 URL 和取消状态。
@MainActor
final class MarkdownReaderSchemeHandler: NSObject, WKURLSchemeHandler {
    struct Resource: Sendable {
        let data: Data
        let mime: String
    }

    typealias Loader = @Sendable (URL, @Sendable () -> Bool) throws -> Resource
    private struct Pending {
        let task: any WKURLSchemeTask
        let operation: MarkdownResourceReadOperation
    }
    private let queue: OperationQueue
    private let loader: Loader
    private var pending: [ObjectIdentifier: Pending] = [:]

    init(loader: @escaping Loader = MarkdownReaderSchemeHandler.readResource) {
        self.loader = loader
        queue = OperationQueue()
        queue.name = "me.touch.markdown.resources"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        super.init()
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let identifier = ObjectIdentifier(urlSchemeTask)
        pending.removeValue(forKey: identifier)?.operation.cancel()
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(CocoaError(.fileReadUnsupportedScheme))
            return
        }
        let operation = MarkdownResourceReadOperation(url: url, loader: loader) { [weak self] operation, result in
            Task { @MainActor [weak self] in
                self?.complete(identifier, operation: operation, url: url, result: result)
            }
        }
        pending[identifier] = Pending(task: urlSchemeTask, operation: operation)
        queue.addOperation(operation)
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        pending.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.operation.cancel()
    }

    func cancelAll() {
        let tasks = pending.values
        pending.removeAll()
        for task in tasks { task.operation.cancel() }
        queue.cancelAllOperations()
    }

    private func complete(
        _ identifier: ObjectIdentifier, operation: MarkdownResourceReadOperation,
        url: URL, result: Result<Resource, Error>
    ) {
        func isActive() -> Bool {
            pending[identifier]?.operation === operation && !operation.isCancelled
        }
        guard isActive(), let task = pending[identifier]?.task else { return }
        switch result {
        case let .success(resource):
            task.didReceive(URLResponse(url: url, mimeType: resource.mime,
                                       expectedContentLength: resource.data.count, textEncodingName: nil))
            // 回调可能同步导致导航或 stop，必须逐次重新验证。
            guard isActive() else { return }
            task.didReceive(resource.data)
            guard isActive() else { return }
            pending.removeValue(forKey: identifier)
            task.didFinish()
        case let .failure(error):
            pending.removeValue(forKey: identifier)
            task.didFailWithError(error)
        }
    }

    nonisolated static func readResource(url: URL, isCancelled: @Sendable () -> Bool) throws -> Resource {
        let file: URL
        if url.host == "assets" {
            let directory = MarkdownReaderResources.directoryURL.resolvingSymlinksInPath()
            file = directory.appendingPathComponent(url.path).standardizedFileURL.resolvingSymlinksInPath()
            guard file.path.hasPrefix(directory.path + "/") else { throw CocoaError(.fileReadNoPermission) }
        } else if let image = MarkdownDocuments.imageURL(for: url) {
            let resolved = image.resolvingSymlinksInPath()
            guard let imageType = UTType(filenameExtension: resolved.pathExtension),
                  imageType.conforms(to: .image) else { throw CocoaError(.fileReadNoPermission) }
            file = resolved
        } else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let limit = 32 * 1024 * 1024
        let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, (values.fileSize ?? 0) <= limit else {
            throw CocoaError(.fileReadTooLarge)
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var data = Data()
        // 分块读取提供取消点，且文件在检查后增长也不能越过原有上限。
        while true {
            guard !isCancelled() else { throw CancellationError() }
            let chunk = try handle.read(upToCount: min(256 * 1024, limit - data.count + 1)) ?? Data()
            guard !chunk.isEmpty else { break }
            guard chunk.count <= limit - data.count else { throw CocoaError(.fileReadTooLarge) }
            data.append(chunk)
        }
        guard !isCancelled() else { throw CancellationError() }
        let mime: String
        switch file.pathExtension.lowercased() {
        case "js": mime = "application/javascript"
        case "css": mime = "text/css"
        case "woff2": mime = "font/woff2"
        case "woff": mime = "font/woff"
        default: mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        }
        return Resource(data: data, mime: mime)
    }
}

private final class MarkdownResourceReadOperation: Operation, @unchecked Sendable {
    private let url: URL
    private let loader: MarkdownReaderSchemeHandler.Loader
    private let completion: @Sendable (MarkdownResourceReadOperation, Result<MarkdownReaderSchemeHandler.Resource, Error>) -> Void

    init(url: URL, loader: @escaping MarkdownReaderSchemeHandler.Loader,
         completion: @escaping @Sendable (MarkdownResourceReadOperation, Result<MarkdownReaderSchemeHandler.Resource, Error>) -> Void) {
        self.url = url
        self.loader = loader
        self.completion = completion
        super.init()
    }

    override func main() {
        guard !isCancelled else { return }
        let result = Result { try loader(url, { self.isCancelled }) }
        guard !isCancelled else { return }
        completion(self, result)
    }
}

enum MarkdownReaderPage {
    // 使样式、脚本、公式字体与页面同源；文档资源使用 payload 中独立的文件基址。
    static let baseURL = URL(string: "touch-markdown://assets/")!
    static let html = """
    <!doctype html>
    <html lang="zh-CN"><head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src touch-markdown://assets/; style-src touch-markdown: 'unsafe-inline'; img-src touch-markdown: https: http: data:; font-src touch-markdown:; connect-src 'none'; base-uri touch-markdown:; form-action 'none'">
    <link rel="stylesheet" href="touch-markdown://assets/reader.css">
    </head><body>
    <article aria-label="Markdown 正文"></article>
    <dialog id="image-viewer" aria-label="图片预览"><figure><img alt=""><figcaption></figcaption></figure><button type="button">关闭图片预览 · Esc</button></dialog>
    <script src="touch-markdown://assets/reader.js"></script>
    </body></html>
    """
}

private struct MarkdownRenderPayload: Codable, Equatable {
    let source: String
    let document: String
    let baseURL: String
    let fontSize: Double
    let dark: Bool
    let reduceMotion: Bool
    let palette: MarkdownWebPreviewPalette
}

@MainActor
private struct MarkdownWebPreview: NSViewRepresentable {
    let source: String
    let documentURL: URL?
    let fontSize: Double
    let isDark: Bool
    let reduceMotion: Bool
    let palette: MarkdownWebPreviewPalette
    let onRenderedHeadings: ([RenderedMarkdownHeading]) -> Void
    let onActiveHeading: (String?) -> Void
    let onOpenDocument: (URL) -> Bool
    let onStatus: (String) -> Void
    let scrollAnchor: String?
    let scrollRevision: Int
    let scrollProgress: CGFloat?
    let searchQuery: String
    let searchRevision: Int
    let searchesBackwards: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.setURLSchemeHandler(MarkdownReaderSchemeHandler(), forURLScheme: "touch-markdown")
        for name in [MarkdownPreviewOutlineBridge.messageName, "touchMarkdownAction"] {
            configuration.userContentController.add(context.coordinator, name: name)
        }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsMagnification = true
        webView.setValue(false, forKey: "drawsBackground")
        webView.setAccessibilityIdentifier("markdown.web-content")
        context.coordinator.webView = webView
        webView.loadHTMLString(MarkdownReaderPage.html, baseURL: MarkdownReaderPage.baseURL)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.update()
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.renderTask?.cancel()
        (webView.configuration.urlSchemeHandler(forURLScheme: "touch-markdown") as? MarkdownReaderSchemeHandler)?.cancelAll()
        for name in [MarkdownPreviewOutlineBridge.messageName, "touchMarkdownAction"] {
            webView.configuration.userContentController.removeScriptMessageHandler(forName: name)
        }
        webView.navigationDelegate = nil
        webView.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: MarkdownWebPreview
        weak var webView: WKWebView?
        var renderTask: Task<Void, Never>?
        private var ready = false
        private var lastPayload: MarkdownRenderPayload?
        private var lastAnchor: String?
        private var lastScrollRevision = -1
        private var lastProgress: CGFloat?
        private var lastSearch = ""
        private var lastSearchRevision = -1

        init(parent: MarkdownWebPreview) { self.parent = parent }

        func update() {
            guard ready, let webView else { return }
            let payload = MarkdownRenderPayload(
                source: parent.source,
                document: parent.documentURL?.absoluteString ?? "untitled",
                baseURL: MarkdownDocuments.resourceBaseURL(for: parent.documentURL).absoluteString,
                fontSize: parent.fontSize,
                dark: parent.isDark,
                reduceMotion: parent.reduceMotion,
                palette: parent.palette
            )
            if lastPayload != payload {
                let isFirstRender = lastPayload == nil
                lastPayload = payload
                renderTask?.cancel()
                renderTask = Task { [weak self, weak webView] in
                    if !isFirstRender { try? await Task.sleep(for: .milliseconds(140)) }
                    guard !Task.isCancelled, let self, let webView,
                          let encoded = try? JSONEncoder().encode(payload),
                          let literal = String(data: encoded, encoding: .utf8) else { return }
                    webView.evaluateJavaScript("void window.touchMarkdown.render(\(literal)).catch(error => window.webkit.messageHandlers.touchMarkdownAction.postMessage({action:'renderError', message:String(error)}));") { [weak self] _, error in
                        if let error { self?.parent.onStatus("预览失败：\(error.localizedDescription)") }
                    }
                }
            }
            if lastAnchor != parent.scrollAnchor || lastScrollRevision != parent.scrollRevision {
                lastAnchor = parent.scrollAnchor
                lastScrollRevision = parent.scrollRevision
                if let anchor = parent.scrollAnchor {
                    let script = MarkdownPreviewOutlineBridge.scrollToHeadingScript(anchor: anchor)
                    webView.evaluateJavaScript(parent.reduceMotion ? script.replacingOccurrences(of: "'smooth'", with: "'instant'") : script)
                }
            }
            if let progress = parent.scrollProgress, progress != lastProgress {
                lastProgress = progress
                webView.evaluateJavaScript("window.touchMarkdown.scrollTo(\(Double(progress)));")
            }
            if lastSearch != parent.searchQuery || lastSearchRevision != parent.searchRevision {
                lastSearch = parent.searchQuery
                lastSearchRevision = parent.searchRevision
                let config = WKFindConfiguration()
                config.caseSensitive = false
                config.wraps = true
                config.backwards = parent.searchesBackwards
                webView.find(parent.searchQuery, configuration: config) { [weak self] result in
                    guard let self, !parent.searchQuery.isEmpty else { return }
                    parent.onStatus(result.matchFound ? "已定位匹配内容" : "没有找到匹配内容")
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame else { return }
            if message.name == MarkdownPreviewOutlineBridge.messageName {
                parent.onRenderedHeadings(MarkdownPreviewOutlineBridge.headings(from: message.body))
            } else if let value = message.body as? [String: Any] {
                switch value["action"] as? String {
                case "ready": ready = true; update()
                case "activeHeading": parent.onActiveHeading(value["anchor"] as? String)
                case "copy":
                    if let text = value["text"] as? String {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    }
                case "rendered": break
                case "renderError": parent.onStatus("预览失败：\(value["message"] as? String ?? "未知渲染错误")")
                default: break
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            guard navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url else {
                decisionHandler(.allow)
                return
            }
            decisionHandler(.cancel)
            if ["https", "http", "mailto"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            } else if url.scheme == "touch-markdown" || url.isFileURL {
                let file = URL(fileURLWithPath: url.path)
                if MarkdownDocuments.accepts(file) {
                    if !parent.onOpenDocument(file) { parent.onStatus("无法打开链接的 Markdown 文档。") }
                } else {
                    parent.onStatus("此链接不是 Markdown 文档。")
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 脚本资源丢失时显示可诊断状态，避免一张无法解释的空白页。
            webView.evaluateJavaScript("typeof window.touchMarkdown === 'object'") { [weak self] value, error in
                if error != nil || (value as? Bool) != true {
                    self?.parent.onStatus("预览资源未能加载，请重新打开文档或重新安装应用。")
                }
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            ready = false
            lastPayload = nil
            webView.loadHTMLString(MarkdownReaderPage.html, baseURL: MarkdownReaderPage.baseURL)
        }
    }
}
