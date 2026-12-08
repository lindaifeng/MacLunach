import AppKit
import CoreGraphics
import CryptoKit
import ImageIO
import ScreenCaptureKit
import ScreenshotFeature
import SwiftUI
import TouchFeatureAPI
import UniformTypeIdentifiers

/// 将以 point 表示的截图选区扩展到完整的物理像素边界。
///
/// ScreenCaptureKit 最终输出的是整数像素。如果选区边缘落在半个像素上，直接使用原始 point
/// 尺寸会让捕获结果与钉图窗口相差一个像素，Window Server 随后只能对整张图做轻微缩放。
typealias ScreenshotPixelGeometry = ScreenshotCapturePixelGeometry

@MainActor
final class ScreenshotEnvironment: ObservableObject {
    @Published private(set) var permissionState: ScreenshotPermissionState
    /// 截图 XPC 服务是否处于熔断状态。熔断后下一次请求会自动做半开探测恢复，
    /// 这里只负责把状态显示给用户，避免功能看似可用却静默失败。
    @Published private(set) var isServiceIsolated = false

    let coordinator: ScreenshotCoordinator
    private let client: ScreenshotClient

    init(
        defaults: UserDefaults = .standard,
        themeStore: ThemeStore? = nil,
        authorization: (any ScreenRecordingAuthorizing)? = nil,
        captureService: (any ScreenshotCapturing)? = nil,
        clipboardWriter: (any ScreenshotClipboardWriting)? = nil,
        annotationPresenter: (any ScreenshotArtifactAnnotationPresenting)? = nil,
        floatingThumbnailPresenter: (any ScreenshotFloatingThumbnailPresenting)? = nil,
        configurationProvider: ScreenshotCoordinator.ConfigurationProvider? = nil,
        client: ScreenshotClient = ScreenshotClient(),
        selectionFactory: @escaping ScreenshotCoordinator.SelectionFactory = {
            SelectionOverlayController(preferredDisplayID: $0)
        },
        translationRequestHandler: @escaping ScreenshotCoordinator.TranslationRequestHandler = { _ in },
        registerShortcuts: @escaping ScreenshotCoordinator.ShortcutAction = {},
        unregisterShortcuts: @escaping ScreenshotCoordinator.ShortcutAction = {}
    ) {
        self.client = client
        let authorizer = authorization ?? SystemScreenRecordingAuthorizer(defaults: defaults)
        let captureService = captureService ?? XPCScreenCaptureService(client: client)
        let resolvedClipboardWriter = clipboardWriter ?? ScreenshotPasteboardWriter()
        let extensionPasteboardWriter = ScreenshotPasteboardWriter()
        let resolvedConfigurationProvider = configurationProvider ?? {
            FeatureConfigurationStore(defaults: defaults).load().screenshot
        }
        permissionState = authorizer.status
        coordinator = ScreenshotCoordinator(
            authorization: authorizer,
            captureService: captureService,
            clipboardWriter: resolvedClipboardWriter,
            pinPresenter: ScreenshotPinWindowManager(
                configurationProvider: { resolvedConfigurationProvider().pin }
            ),
            annotationPresenter: annotationPresenter
                ?? BuiltInScreenshotArtifactAnnotationPresenter(
                    client: client,
                    themeStore: themeStore ?? ThemeStore(defaults: defaults)
            ),
            floatingThumbnailPresenter: floatingThumbnailPresenter ?? FloatingThumbnailController(),
            extensionRouter: SystemScreenshotCaptureExtensionRouter(
                pasteboardWriter: extensionPasteboardWriter,
                client: client,
                historyConfigurationProvider: {
                    FeatureConfigurationStore(defaults: defaults).load().screenshot.history
                },
                configurationProvider: {
                    FeatureConfigurationStore(defaults: defaults).load().screenshot
                }
            ),
            selectionFactory: selectionFactory,
            configurationProvider: resolvedConfigurationProvider,
            translationRequestHandler: translationRequestHandler,
            invalidateService: { await client.shutdown() },
            registerShortcuts: registerShortcuts,
            unregisterShortcuts: unregisterShortcuts
        )
    }

    func refreshPermissionState() {
        permissionState = coordinator.permissionState
    }

    /// 刷新截图服务的熔断状态显示。设置页出现时调用一次即可。
    func refreshServiceState() async {
        isServiceIsolated = await client.isIsolated
    }

    func openSystemSettings() {
        coordinator.openSystemSettings()
    }
}

// MARK: - 滚动截图与 GIF 录制

private struct ContinuousPreviewImage: @unchecked Sendable { let image: CGImage }

private final class CaptureExtensionFrameSampler: @unchecked Sendable {
    let pointFrame: CGRect
    let pixelScale: CGFloat
    let displays: [ScreenshotDisplayDescriptor]
    private let id: UUID
    private let client: ScreenshotClient

    private init(_ descriptor: ScreenshotContinuousSessionDescriptor, client: ScreenshotClient) {
        pointFrame = CGRect(x: descriptor.pointFrame.x, y: descriptor.pointFrame.y, width: descriptor.pointFrame.width, height: descriptor.pointFrame.height)
        pixelScale = descriptor.pixelScale
        displays = descriptor.displays
        id = descriptor.id
        self.client = client
    }

    static func make(target: ScreenshotCaptureTarget, windowShadow: ScreenshotWindowShadow,
                     maximumPixelDimension: Int? = nil, client: ScreenshotClient) async throws -> CaptureExtensionFrameSampler {
        let request = ScreenshotContinuousCaptureRequest(target: target, windowShadow: windowShadow, maximumPixelDimension: maximumPixelDimension)
        let descriptor = try await client.beginContinuousCapture(request)
        return .init(descriptor, client: client)
    }

    func capture() async throws -> CGImage {
        try Task.checkCancellation()
        do {
            let artifact = try await client.nextContinuousFrame(id: id)
            let decoded = try await Task.detached(priority: .userInitiated) {
                let paths = try ScreenshotFeaturePaths.applicationSupport()
                let url = try paths.resolve(relativePath: artifact.relativePath)
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
                    throw ScreenshotFeatureError.encodingFailed
                }
                return ContinuousPreviewImage(image: image)
            }.value
            try Task.checkCancellation()
            return decoded.image
        } catch {
            if error as? ScreenshotFeatureError == .serviceTimedOut { await client.shutdown() }
            throw error
        }
    }

    func close() async { try? await client.endContinuousCapture(id: id) }
}

private actor ScrollingCaptureProcessor {
    struct Update: @unchecked Sendable {
        var result: ScrollingAppendResult
        var preview: CGImage?
    }

    private var stitcher: ScrollingImageStitcher

    init(firstFrame: CGImage) throws {
        stitcher = try ScrollingImageStitcher(firstFrame: firstFrame)
    }

    func append(_ frame: CGImage) throws -> Update {
        let result = try stitcher.append(frame)
        let preview: CGImage?
        if case .extended = result {
            preview = try stitcher.makePreview(maximumWidth: 264, maximumHeight: 368)
        } else {
            preview = nil
        }
        return Update(result: result, preview: preview)
    }

    func initialPreview() throws -> CGImage {
        try stitcher.makePreview(maximumWidth: 264, maximumHeight: 368)
    }

    func finalImage() throws -> CGImage {
        try stitcher.makeImage()
    }
}

/// 无可用位置时返回 nil，不能以覆盖选区的角落作为回退。
enum CaptureExtensionControlsPlacement {
    struct Layout {
        let frame: CGRect
        let isCompact: Bool
    }

    static func origin(for target: CGRect, size: CGSize, visible: CGRect, margin: CGFloat = 12) -> CGPoint? {
        let alignedY = min(max(target.midY - size.height / 2, visible.minY), visible.maxY - size.height)
        let alignedX = min(max(target.midX - size.width / 2, visible.minX), visible.maxX - size.width)
        let candidates = [
            CGPoint(x: target.maxX + margin, y: alignedY),
            CGPoint(x: target.minX - size.width - margin, y: alignedY),
            CGPoint(x: alignedX, y: target.maxY + margin),
            CGPoint(x: alignedX, y: target.minY - size.height - margin),
            CGPoint(x: visible.maxX - size.width, y: visible.minY),
            CGPoint(x: visible.minX, y: visible.minY)
        ]
        return candidates.first {
            let rect = CGRect(origin: $0, size: size)
            return visible.contains(rect) && !rect.intersects(target)
        }
    }

    static func layout(for target: CGRect, fullSize: CGSize, visibleFrames: [CGRect]) -> Layout? {
        for (size, compact) in [(fullSize, false), (CGSize(width: 280, height: 76), true)] {
            for visible in visibleFrames {
                if let origin = origin(for: target, size: size, visible: visible) {
                    return Layout(frame: CGRect(origin: origin, size: size), isCompact: compact)
                }
            }
        }
        return nil
    }
}

private final class CaptureExtensionHUDPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
private final class CaptureExtensionHUDState: ObservableObject {
    @Published var preview: NSImage?
    @Published var status = "正在建立首帧…"
    @Published var detail = ""
    @Published var isCompleting = false
}

private struct CaptureExtensionHUDView: View {
    @ObservedObject var state: CaptureExtensionHUDState
    let title: String
    let compact: Bool
    let theme: ThemeDefinition
    let finish: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 8) {
            if !compact {
                Text(title).font(.system(size: 15, weight: .semibold))
                if let preview = state.preview {
                    Image(nsImage: preview).resizable().scaledToFit().frame(maxHeight: 184)
                }
            }
            Text(state.status).font(.system(size: 12, weight: .medium)).lineLimit(1)
            if !compact { Text(state.detail).font(.system(size: 11)).foregroundStyle(theme.text.secondary.color).lineLimit(3) }
            HStack(spacing: 8) {
                SettingsActionButton("取消", symbol: "xmark", theme: theme, compact: true, action: cancel)
                    .keyboardShortcut(.cancelAction)
                SettingsActionButton("完成", symbol: "checkmark", theme: theme, compact: true, action: finish)
                    .keyboardShortcut(.defaultAction)
            }
            .disabled(state.isCompleting)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(theme.text.primary.color)
        .background(theme.panel.fallback.color, in: RoundedRectangle(cornerRadius: 11))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .help(state.detail)
    }
}

@MainActor
private final class CaptureExtensionHUDController {
    enum Kind { case scrolling, gif }
    var onFinish: (() -> Void)?
    var onCancel: (() -> Void)?
    private let borderPanel: NSPanel
    private let controlsPanel: CaptureExtensionHUDPanel
    private let state = CaptureExtensionHUDState()
    private var escapeHotKey: GlobalHotKeyController?
    private var localKeyMonitor: Any?

    init(frame: CGRect, kind: Kind) throws {
        let fullSize = CGSize(width: 210, height: 326)
        let screens = NSScreen.screens.sorted { $0.frame.intersects(frame) && !$1.frame.intersects(frame) }
        guard let layout = CaptureExtensionControlsPlacement.layout(
            for: frame, fullSize: fullSize, visibleFrames: screens.map(\.visibleFrame)
        ) else {
            throw ScreenshotCoordinatorError.noCaptureControlsSpace
        }
        let theme = ThemeRegistry.shared.definition(for: ThemeStore().theme)
        borderPanel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        controlsPanel = CaptureExtensionHUDPanel(contentRect: layout.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let border = NSView(frame: CGRect(origin: .zero, size: frame.size))
        border.wantsLayer = true
        border.layer?.borderWidth = 2
        border.layer?.borderColor = theme.accent.nsColor.cgColor
        borderPanel.contentView = border
        borderPanel.ignoresMouseEvents = true
        for panel in [borderPanel, controlsPanel] {
            panel.level = .screenSaver
            panel.hidesOnDeactivate = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.isMovableByWindowBackground = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        }
        controlsPanel.contentView = NSHostingView(rootView: CaptureExtensionHUDView(
            state: state, title: kind == .scrolling ? "滚动截图" : "GIF 录制",
            compact: layout.isCompact, theme: theme,
            finish: { [weak self] in self?.onFinish?() }, cancel: { [weak self] in self?.onCancel?() }
        ))
    }

    func show() {
        borderPanel.orderFrontRegardless()
        controlsPanel.makeKeyAndOrderFront(nil)
        installKeyboardShortcuts()
    }
    func update(preview: CGImage?, status: String, detail: String) {
        if let preview { state.preview = NSImage(cgImage: preview, size: .zero) }
        state.status = status
        state.detail = detail
    }
    func setCompleting(_ value: Bool) {
        state.isCompleting = value
        if value {
            removeKeyboardShortcuts()
            // 完成后不再采集；保存对话框出现前撤下选区与采集控制栏。
            borderPanel.orderOut(nil)
            controlsPanel.orderOut(nil)
        } else {
            // 保存失败时只恢复重试操作，已经结束的选区不能重新出现。
            controlsPanel.makeKeyAndOrderFront(nil)
            installKeyboardShortcuts()
        }
    }
    func dismiss() {
        removeKeyboardShortcuts()
        borderPanel.orderOut(nil)
        controlsPanel.orderOut(nil)
    }

    private func installKeyboardShortcuts() {
        removeKeyboardShortcuts()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.state.isCompleting else { return event }
            if event.keyCode == 53 {
                self.onCancel?()
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76 {
                self.onFinish?()
                return nil
            }
            return event
        }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            let hotKey = GlobalHotKeyController(identifier: 9_903)
            try? hotKey.start(shortcut: .init(modifiers: [], key: "escape")) { [weak self] _ in
                guard let self, !self.state.isCompleting else { return }
                self.onCancel?()
            }
            escapeHotKey = hotKey
        }
    }

    private func removeKeyboardShortcuts() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        escapeHotKey?.stop()
        escapeHotKey = nil
    }
}

/// 只在导出成功后登记历史；不保留配置立即删除本会话的内部文件。
@MainActor
struct CaptureExtensionOutputFinalizer {
    var export: (ScreenshotArtifact, URL) async throws -> Void
    var register: (ScreenshotArtifact, ScreenshotHistoryConfiguration) async throws -> Void
    var remove: (ScreenshotArtifact) throws -> Void

    func finishScrolling(
        copy: () throws -> Void,
        chooseDestination: () throws -> URL?,
        createArtifact: () async throws -> ScreenshotArtifact,
        history: ScreenshotHistoryConfiguration
    ) async throws -> URL? {
        try Task.checkCancellation()
        try copy()
        guard let destination = try chooseDestination() else { return nil }
        try Task.checkCancellation()
        let artifact = try await createArtifact()
        try await finish(artifact, destination: destination, history: history)
        return destination
    }

    func finish(_ artifact: ScreenshotArtifact, destination: URL?, history: ScreenshotHistoryConfiguration) async throws {
        try Task.checkCancellation()
        if let destination { try await export(artifact, destination) }
        try Task.checkCancellation()
        if history.isEnabled {
            try await register(artifact, history)
        } else if !history.keepsFilesWhenDisabled {
            try remove(artifact)
        }
    }
}

@MainActor
final class SystemScreenshotCaptureExtensionRouter: ScreenshotCaptureExtensionRouting {
    private let pasteboardWriter: ScreenshotPasteboardWriter
    private let client: ScreenshotClient
    private let historyConfigurationProvider: @MainActor () -> ScreenshotHistoryConfiguration
    /// 读取截图配置（保存位置、输出格式等），使滚动截图与普通截图遵循同一套偏好。
    private let configurationProvider: @MainActor () -> ScreenshotFeatureConfiguration
    private var hud: CaptureExtensionHUDController?
    private var activeTask: Task<Void, Never>?
    private var continuation: CheckedContinuation<FeatureActionResult, any Error>?
    private var scrollingProcessor: ScrollingCaptureProcessor?
    private var gifEncoder: GIFRecordingEncoder?
    private var gifRecordingStartedAt: TimeInterval?
    private var currentSampler: CaptureExtensionFrameSampler?
    private var outputURL: URL?
    private var completionTask: Task<Void, Never>?
    private var sessionID: UUID?
    private var isCompleting = false
    private var isStarting = false

    init(
        pasteboardWriter: ScreenshotPasteboardWriter = ScreenshotPasteboardWriter(),
        client: ScreenshotClient = ScreenshotClient(),
        historyConfigurationProvider: @escaping @MainActor () -> ScreenshotHistoryConfiguration = { .init() },
        configurationProvider: @escaping @MainActor () -> ScreenshotFeatureConfiguration = { .init() }
    ) {
        self.pasteboardWriter = pasteboardWriter
        self.client = client
        self.historyConfigurationProvider = historyConfigurationProvider
        self.configurationProvider = configurationProvider
    }

    func start(_ request: ScreenshotCaptureExtensionRequest) async throws -> FeatureActionResult {
        guard !isStarting, continuation == nil, activeTask == nil, completionTask == nil else {
            throw ScreenshotCoordinatorError.busy
        }
        isStarting = true
        defer { isStarting = false }
        let sampler = try await CaptureExtensionFrameSampler.make(
            target: request.target,
            windowShadow: request.windowShadow,
            maximumPixelDimension: request.kind == .gifRecording ? 1280 : nil, client: client
        )
        if Task.isCancelled { await sampler.close(); throw CancellationError() }
        let kind: CaptureExtensionHUDController.Kind = request.kind == .scrollingCapture ? .scrolling : .gif
        let hud: CaptureExtensionHUDController
        do { hud = try CaptureExtensionHUDController(frame: sampler.pointFrame, kind: kind) }
        catch { await sampler.close(); throw error }
        let sessionID = UUID()
        self.sessionID = sessionID
        currentSampler = sampler
        hud.onFinish = { [weak self] in self?.complete(sessionID: sessionID) }
        hud.onCancel = { [weak self] in self?.cancel(sessionID: sessionID) }
        self.hud = hud
        hud.show()

        do {
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.continuation = continuation
                    switch request.kind {
                    case .scrollingCapture:
                        beginScrolling(using: sampler, sessionID: sessionID)
                    case .gifRecording:
                        beginGIF(using: sampler, sessionID: sessionID)
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in self?.cancel(sessionID: sessionID) }
            }
        } catch {
            if self.sessionID == sessionID { tearDownUI() }
            throw error
        }
    }

    func cancel() {
        guard let sessionID else { return }
        cancel(sessionID: sessionID)
    }

    private func cancel(sessionID: UUID) {
        guard self.sessionID == sessionID else { return }
        activeTask?.cancel()
        activeTask = nil
        completionTask?.cancel()
        completionTask = nil
        if let encoder = gifEncoder {
            Task { await encoder.cancel() }
        }
        if let outputURL { try? FileManager.default.removeItem(at: outputURL) }
        tearDownUI()
        continuation?.resume(throwing: CancellationError())
        continuation = nil
        resetState()
    }

    private func beginScrolling(using sampler: CaptureExtensionFrameSampler, sessionID: UUID) {
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let first = try await sampler.capture()
                let processor = try ScrollingCaptureProcessor(firstFrame: first)
                scrollingProcessor = processor
                let initial = try await processor.initialPreview()
                try Task.checkCancellation()
                guard self.sessionID == sessionID else { return }
                hud?.update(
                    preview: initial,
                    status: "请在选区内单向滚动",
                    detail: "已捕获 \(first.height) px"
                )
                while !Task.isCancelled {
                    // 采样间隔从 70 ms 收紧到 50 ms：同样一次滚动被切成更多帧，
                    // 相邻两帧的位移更小，不容易超出重叠窗口而被整帧拒绝。
                    try await Task.sleep(for: .milliseconds(50))
                    let frame = try await sampler.capture()
                    let update = try await processor.append(frame)
                    try Task.checkCancellation()
                    guard self.sessionID == sessionID else { return }
                    if !applyScrolling(update) { return }
                }
            } catch is CancellationError {
                return
            } catch {
                fail(error, sessionID: sessionID)
            }
        }
    }

    @discardableResult
    private func applyScrolling(_ update: ScrollingCaptureProcessor.Update) -> Bool {
        switch update.result {
        case .duplicate:
            hud?.update(preview: nil, status: "请继续滚动", detail: "等待新内容")
        case let .extended(newRows, totalHeight):
            hud?.update(
                preview: update.preview,
                status: "正在拼接",
                detail: "+\(newRows) px · 共 \(totalHeight) px"
            )
        case .reverseIgnored:
            hud?.update(preview: nil, status: "等待画面稳定", detail: "当前画面未加入长截图")
        case .needsSlowerScrolling:
            hud?.update(preview: nil, status: "请稍慢滚动", detail: "正在校验上下画面")
        case let .reachedLengthLimit(totalHeight):
            hud?.update(preview: update.preview, status: "已达到安全长度", detail: "当前约 \(totalHeight) px，请点击完成")
            return false
        }
        return true
    }

    private func beginGIF(using sampler: CaptureExtensionFrameSampler, sessionID: UUID) {
        do {
            let url = try makeOutputURL(extension: "gif", prefix: "GIF")
            outputURL = url
            let encoder = try GIFRecordingEncoder(
                outputURL: url,
                framesPerSecond: 15,
                maximumDuration: 30
            )
            gifEncoder = encoder
            activeTask = Task { [weak self] in
                guard let self else { return }
                let frameInterval: TimeInterval = 1.0 / 15.0
                let startedAt = ProcessInfo.processInfo.systemUptime
                gifRecordingStartedAt = startedAt
                var nextFrameElapsed: TimeInterval = 0
                do {
                    while !Task.isCancelled {
                        let nowElapsed = ProcessInfo.processInfo.systemUptime - startedAt
                        if nowElapsed < nextFrameElapsed {
                            try await Task.sleep(for: .seconds(nextFrameElapsed - nowElapsed))
                        }
                        let frame = try await sampler.capture()
                        try Task.checkCancellation()
                        guard self.sessionID == sessionID, !isCompleting else { return }
                        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
                        let decision = try await encoder.append(frame, at: elapsed)
                        try Task.checkCancellation()
                        guard self.sessionID == sessionID else { return }
                        switch decision {
                        case .skipped:
                            nextFrameElapsed = elapsed + 0.01
                        case let .appended(frameCount):
                            nextFrameElapsed = (floor(elapsed / frameInterval) + 1) * frameInterval
                            let seconds = min(30, Int(elapsed))
                            hud?.update(
                                preview: frame,
                                status: "正在录制 · \(frameCount) 帧",
                                detail: String(format: "00:%02d / 00:30", seconds)
                            )
                        case .reachedDurationLimit:
                            complete(sessionID: sessionID)
                            return
                        }
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled, self.sessionID == sessionID, !isCompleting else { return }
                    fail(error, sessionID: sessionID)
                }
            }
        } catch {
            fail(error, sessionID: sessionID)
        }
    }

    private func complete(sessionID: UUID) {
        guard self.sessionID == sessionID, !isCompleting else { return }
        isCompleting = true
        hud?.setCompleting(true)
        activeTask?.cancel()
        activeTask = nil
        hud?.update(preview: nil, status: "正在生成…", detail: "请稍候")

        let processor = scrollingProcessor
        let encoder = gifEncoder
        let gifStopElapsed = gifRecordingStartedAt.map { ProcessInfo.processInfo.systemUptime - $0 }
        let sampler = currentSampler
        let sessionOutputURL = outputURL
        completionTask = Task { [weak self] in
            guard let self else { return }
            var generatedURL: URL? = encoder == nil ? nil : sessionOutputURL
            do {
                try Task.checkCancellation()
                guard self.sessionID == sessionID else { throw CancellationError() }
                guard let sampler else { throw ScreenshotFeatureError.targetUnavailable }
                let finalizer = makeOutputFinalizer()
                let history = historyConfigurationProvider()
                if let processor {
                    let image = try await processor.finalImage()
                    try Task.checkCancellation()
                    let configuration = configurationProvider()
                    // 安全作用域覆盖选择、导出和历史登记的整个过程。
                    let resolved = try ScreenshotSaveDestination.resolve(configuration.saveLocation)
                    defer { resolved.securityScoped?.stopAccessingSecurityScopedResource() }
                    let suggestedURL = ScreenshotSaveDestination.nextAvailableURL(
                        in: resolved.directory,
                        fileName: configuration.suggestedFileName(fileExtension: "png")
                    )
                    let destination = try await finalizer.finishScrolling(
                        copy: { try self.pasteboardWriter.writeImage(image, scaleFactor: sampler.pixelScale) },
                        chooseDestination: {
                            self.hud?.update(preview: nil, status: "请选择保存位置", detail: suggestedURL.deletingLastPathComponent().path)
                            return ScreenshotSavePrompt.chooseDestination(suggestedURL: suggestedURL, contentType: UTType.png.identifier)
                        },
                        createArtifact: {
                            try Task.checkCancellation()
                            let url = try self.makeOutputURL(extension: "png", prefix: "Scrolling")
                            generatedURL = url
                            self.outputURL = url
                            let scaleFactor = Double(sampler.pixelScale)
                            return try await Task.detached {
                                try Self.writePNG(image, scaleFactor: scaleFactor, to: url)
                                return try Self.makeArtifact(image: image, url: url, sampler: sampler)
                            }.value
                        },
                        history: history
                    )
                    outputURL = nil
                    hud?.update(preview: nil, status: destination == nil ? "已复制到剪贴板" : "已保存", detail: destination?.path ?? "未保存文件或历史")
                } else if let encoder {
                    let result = try await encoder.finish(at: gifStopElapsed)
                    try Task.checkCancellation()
                    guard self.sessionID == sessionID else { throw CancellationError() }
                    let url = result.outputURL
                    // 隐私设置不保留文件时，不向剪贴板暴露即将失效的文件 URL。
                    try pasteboardWriter.writeGIF(at: url, includesFileURL: history.isEnabled || history.keepsFilesWhenDisabled)
                    let artifact = try await Task.detached {
                        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                            throw ScreenshotFeatureError.encodingFailed
                        }
                        return try Self.makeArtifact(image: image, url: url, sampler: sampler, contentType: UTType.gif.identifier)
                    }.value
                    try await finalizer.finish(artifact, destination: nil, history: history)
                    outputURL = nil
                } else {
                    throw ScreenshotFeatureError.encodingFailed
                }
                guard self.sessionID == sessionID else { return }
                finishSuccessfully(sessionID: sessionID)
            } catch is CancellationError {
                if let generatedURL { try? FileManager.default.removeItem(at: generatedURL) }
                cancel(sessionID: sessionID)
            } catch {
                if let generatedURL { try? FileManager.default.removeItem(at: generatedURL) }
                guard self.sessionID == sessionID else { return }
                outputURL = nil
                if processor != nil {
                    // 长图仍在内存，允许再次完成选择保存；不能把导出失败伪装成成功。
                    isCompleting = false
                    completionTask = nil
                    hud?.setCompleting(false)
                    hud?.update(preview: nil, status: "保存失败，请重试", detail: ScreenshotRecognitionErrorMessage.text(for: error))
                } else {
                    fail(error, sessionID: sessionID)
                }
            }
        }
    }

    private func makeOutputFinalizer() -> CaptureExtensionOutputFinalizer {
        CaptureExtensionOutputFinalizer(
            export: { [client] artifact, destination in
                _ = try await client.exportArtifact(artifact, to: destination, allowsOverwrite: true)
            },
            register: { [client] artifact, history in try await client.registerArtifact(artifact, history: history) },
            remove: { artifact in
                let paths = try ScreenshotFeaturePaths.applicationSupport()
                try FileManager.default.removeItem(at: paths.resolve(relativePath: artifact.relativePath))
            }
        )
    }

    private func finishSuccessfully(sessionID: UUID) {
        guard self.sessionID == sessionID else { return }
        tearDownUI()
        continuation?.resume(returning: .completed)
        continuation = nil
        resetState()
    }

    private func fail(_ error: any Error, sessionID: UUID) {
        guard self.sessionID == sessionID else { return }
        activeTask?.cancel()
        activeTask = nil
        completionTask?.cancel()
        completionTask = nil
        if let encoder = gifEncoder {
            let url = outputURL
            Task {
                await encoder.cancel()
                if let url { try? FileManager.default.removeItem(at: url) }
            }
        } else if let outputURL {
            try? FileManager.default.removeItem(at: outputURL)
        }
        tearDownUI()
        continuation?.resume(throwing: error)
        continuation = nil
        resetState()
    }

    private func tearDownUI() {
        hud?.dismiss()
        hud = nil
    }

    private func resetState() {
        if let sampler = currentSampler { Task { await sampler.close() } }
        activeTask = nil
        scrollingProcessor = nil
        gifEncoder = nil
        gifRecordingStartedAt = nil
        currentSampler = nil
        outputURL = nil
        completionTask = nil
        sessionID = nil
        isCompleting = false
    }

    private func makeOutputURL(extension fileExtension: String, prefix: String) throws -> URL {
        let paths = try ScreenshotFeaturePaths.applicationSupport()
        try FileManager.default.createDirectory(
            at: paths.capturesURL,
            withIntermediateDirectories: true
        )
        return paths.capturesURL
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)")
            .appendingPathExtension(fileExtension)
    }

    nonisolated private static func writePNG(_ image: CGImage, scaleFactor: Double = 1, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ScreenshotFeatureError.encodingFailed
        }
        let dpi = max(1, scaleFactor) * 72.0
        let properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
            throw ScreenshotFeatureError.encodingFailed
        }
    }

    nonisolated private static func makeArtifact(
        image: CGImage,
        url: URL,
        sampler: CaptureExtensionFrameSampler,
        contentType: String = UTType.png.identifier
    ) throws -> ScreenshotArtifact {
        let paths = try ScreenshotFeaturePaths.applicationSupport()
        let relativePath = try paths.relativePath(for: url)
        let digest = try sha256(of: url)
        let scale = max(1, sampler.pixelScale)
        return ScreenshotArtifact(
            id: UUID(),
            createdAt: Date(),
            captureMode: .region,
            relativePath: relativePath,
            thumbnailRelativePath: nil,
            pointSize: .init(
                width: Double(image.width) / Double(scale),
                height: Double(image.height) / Double(scale)
            ),
            pixelSize: .init(width: Double(image.width), height: Double(image.height)),
            uniformTypeIdentifier: contentType,
            sha256: digest,
            displays: sampler.displays
        )
    }

    /// 分块计算摘要，避免把超长 PNG 再完整读入一份 `Data` 造成峰值内存翻倍。
    nonisolated private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: 1_048_576), !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
