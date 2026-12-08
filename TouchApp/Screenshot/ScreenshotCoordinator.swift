import AppKit
import ImageIO
import ScreenshotFeature
import SwiftUI
import TouchFeatureAPI
import UniformTypeIdentifiers

public enum ScreenshotCoordinatorError: Error, Equatable, Sendable {
    case busy
    case noDisplaysAvailable
    case noCaptureControlsSpace
}

enum ScreenshotCaptureExtensionKind: Equatable, Sendable {
    case scrollingCapture
    case gifRecording
}

struct ScreenshotCaptureExtensionRequest: Equatable, Sendable {
    var kind: ScreenshotCaptureExtensionKind
    var target: ScreenshotCaptureTarget
    var windowShadow: ScreenshotWindowShadow
}

@MainActor
protocol ScreenshotCaptureExtensionRouting: AnyObject, Sendable {
    func start(_ request: ScreenshotCaptureExtensionRequest) async throws -> FeatureActionResult
    func cancel()
}

@MainActor
final class PendingScreenshotCaptureExtensionRouter: ScreenshotCaptureExtensionRouting {
    func start(_ request: ScreenshotCaptureExtensionRequest) async throws -> FeatureActionResult {
        switch request.kind {
        case .scrollingCapture:
            .requiresSetup(message: "滚动截图捕获链路尚未完成")
        case .gifRecording:
            .requiresSetup(message: "GIF 录制捕获链路尚未完成")
        }
    }

    func cancel() {}
}

@MainActor
protocol ScreenshotLauncherPresenting: AnyObject {
    var isLauncherVisible: Bool { get }
    func hideLauncher()
    func showLauncher()
}

@MainActor
protocol WorkspaceTextCapturing: AnyObject {
    func captureTextForWorkspace(preferredDisplayID: UInt32?) async throws -> ScreenTextCaptureResult
    func cancelWorkspaceTextCapture()
}

extension WorkspaceTextCapturing {
    func captureTextForWorkspace() async throws -> ScreenTextCaptureResult {
        try await captureTextForWorkspace(preferredDisplayID: nil)
    }
}

@MainActor
protocol ScreenshotTranslationFeedbackPresenting: AnyObject {
    var isVisible: Bool { get }
    func present(message: String, retry: @escaping @MainActor @Sendable () -> Void)
}

extension ScreenshotTranslationFeedbackPresenting {
    var isVisible: Bool { false }
}

@MainActor
final class ScreenshotTranslationFeedbackAlert: ScreenshotTranslationFeedbackPresenting {
    private var panel: NSPanel?
    private let title: String
    var isVisible: Bool { panel?.isVisible == true }

    init(title: String = "截图翻译") { self.title = title }

    func present(message: String, retry: @escaping @MainActor @Sendable () -> Void) {
        close()
        let theme = ThemeRegistry.shared.definition(for: ThemeStore().theme)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false
        panel.contentView = NSHostingView(
            rootView: TranslationFeedbackToastView(
                title: title,
                message: message,
                theme: theme,
                onRetry: { [weak self] in
                    self?.close()
                    retry()
                },
                onDismiss: { [weak self] in
                    self?.close()
                }
            )
        )
        self.panel = panel
        TouchScreenPlacement.center(panel)
        panel.orderFrontRegardless()
    }

    private func close() {
        panel?.orderOut(nil)
        panel = nil
    }
}

private struct TranslationFeedbackToastView: View {
    let title: String
    let message: String
    let theme: ThemeDefinition
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.interactiveAccent.color)
                Text(title)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(theme.text.primary.color)
                Spacer()
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(theme.text.weak.color)
                        .frame(width: 20, height: 20)
                        .background(theme.shortcut.fill.color, in: Circle())
                }
                .buttonStyle(.plain)
            }
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(theme.text.secondary.color)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                Spacer()
                Button("取消", action: onDismiss)
                    .font(.system(size: 11.5))
                    .foregroundStyle(theme.text.secondary.color)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(theme.shortcut.fill.color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .buttonStyle(.plain)
                Button("重新截图", action: onRetry)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(theme.interactiveAccent.color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(theme.panel.fallback.color)
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(theme.panel.edgeBorder.color, lineWidth: 1)
                }
        }
        .frame(width: 340)
    }
}

/// 截图保存目标解析：普通截图与滚动截图共用同一套「图片保存位置」语义。
enum ScreenshotSaveDestination {
    struct Resolved {
        let directory: URL
        let securityScoped: URL?
    }

    static func resolve(
        _ location: ScreenshotSaveLocation,
        fileManager: FileManager = .default
    ) throws -> Resolved {
        switch location {
        case .pluginDirectory, .downloads:
            // 兼容旧配置；旧的插件目录语义回退到下载目录。
            return Resolved(
                directory: try fileManager.url(
                    for: .downloadsDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                ),
                securityScoped: nil
            )
        case .desktop:
            return Resolved(
                directory: try fileManager.url(
                    for: .desktopDirectory,
                    in: .userDomainMask,
                    appropriateFor: nil,
                    create: true
                ),
                securityScoped: nil
            )
        case let .customBookmark(bookmark):
            var isStale = false
            let directory = try URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            let scoped = directory.startAccessingSecurityScopedResource() ? directory : nil
            return Resolved(directory: directory, securityScoped: scoped)
        }
    }

    /// 同名文件已存在时改用「名称 (n)」，避免覆盖用户已有文件。
    static func nextAvailableURL(
        in directory: URL,
        fileName: String,
        fileManager: FileManager = .default
    ) -> URL {
        let initial = directory.appendingPathComponent(fileName, isDirectory: false)
        guard fileManager.fileExists(atPath: initial.path) else { return initial }

        let source = URL(fileURLWithPath: fileName)
        let extensionName = source.pathExtension
        let baseName = source.deletingPathExtension().lastPathComponent
        for suffix in 1...999 {
            let candidateName = extensionName.isEmpty
                ? "\(baseName) (\(suffix))"
                : "\(baseName) (\(suffix)).\(extensionName)"
            let candidate = directory.appendingPathComponent(candidateName, isDirectory: false)
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
        }
        return directory.appendingPathComponent("\(UUID().uuidString)-\(fileName)")
    }
}

/// 保存位置选择弹窗：普通截图的「保存」与滚动截图的「完成」共用同一入口。
@MainActor
enum ScreenshotSavePrompt {
    static func chooseDestination(suggestedURL: URL, contentType: String) -> URL? {
        let panel = NSSavePanel()
        panel.title = "保存截图"
        panel.directoryURL = suggestedURL.deletingLastPathComponent()
        panel.nameFieldStringValue = suggestedURL.lastPathComponent
        panel.canCreateDirectories = true
        if let type = UTType(contentType) {
            panel.allowedContentTypes = [type]
        }
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}

final class ScreenshotCoordinator: ScreenshotActionRouting, WorkspaceTextCapturing {
    typealias ServiceInvalidation = @Sendable () async -> Void
    typealias ShortcutAction = @MainActor @Sendable () -> Void
    typealias SelectionFactory = @MainActor (_ preferredDisplayID: UInt32?) -> any ScreenshotSelectionPresenting
    typealias WorkspaceSelectionFactory = @MainActor (_ preferredDisplayID: UInt32?) -> any ScreenshotSelectionPresenting
    typealias PreparationFactory = @MainActor () -> any ScreenshotPreparationPresenting
    typealias WorkspacePreviewLoader = @Sendable (ScreenshotArtifact) async -> Data?
    typealias ColorPickerFactory = @MainActor () -> any ScreenshotColorPickerPresenting
    typealias ConfigurationProvider = @MainActor () -> ScreenshotFeatureConfiguration
    typealias SaveDestinationProvider = @MainActor (_ suggestedURL: URL, _ contentType: String) -> URL?
    typealias TranslationRequestHandler = @MainActor @Sendable (TextTranslationRequest) -> Void

    private enum CaptureFlowOutcome {
        case result(FeatureActionResult)
        case cancelled
    }

    private let authorization: any ScreenRecordingAuthorizing
    private let captureService: any ScreenshotCapturing
    private let clipboardWriter: any ScreenshotClipboardWriting
    private let colorClipboardWriter: any ScreenshotColorClipboardWriting
    private let recognizedTextClipboardWriter: any ScreenshotRecognizedTextClipboardWriting
    private let recognitionPresenter: any ScreenshotRecognitionPresenting
    private let pinPresenter: any ScreenshotPinPresenting
    private let annotationPresenter: any ScreenshotArtifactAnnotationPresenting
    private let floatingThumbnailPresenter: any ScreenshotFloatingThumbnailPresenting
    private let countdownPresenter: any ScreenshotCaptureCountdownPresenting
    private let extensionRouter: any ScreenshotCaptureExtensionRouting
    private let selectionFactory: SelectionFactory
    private let workspaceSelectionFactory: WorkspaceSelectionFactory
    private let preparationFactory: PreparationFactory
    private let workspacePreviewLoader: WorkspacePreviewLoader
    private let colorPickerFactory: ColorPickerFactory
    private let configurationProvider: ConfigurationProvider
    private let saveDestinationProvider: SaveDestinationProvider
    private let translationRequestHandler: TranslationRequestHandler
    private let translationFeedbackPresenter: any ScreenshotTranslationFeedbackPresenting
    private let captureFeedbackPresenter: any ScreenshotTranslationFeedbackPresenting
    var hasVisibleCaptureFeedback: Bool {
        captureFeedbackPresenter.isVisible
            || translationFeedbackPresenter.isVisible
            || recognitionPresenter.hasVisiblePanels
            || annotationPresenter.hasActivePresentation
    }
    var hasVisibleFloatingSurfaces: Bool {
        pinPresenter.hasVisiblePins || floatingThumbnailPresenter.hasVisibleThumbnails
    }
    var isCaptureActive: Bool { captureTask != nil || workspaceTextCaptureTask != nil }
    private let invalidateService: ServiceInvalidation
    private let registerShortcuts: ShortcutAction
    private let unregisterShortcuts: ShortcutAction

    private weak var launcher: (any ScreenshotLauncherPresenting)?
    private var captureTask: Task<CaptureFlowOutcome, any Error>?
    private var workspaceTextCaptureTask: Task<ScreenTextCaptureResult, any Error>?
    private var activeCaptureID: UUID?
    private var activeWorkspaceCaptureID: UUID?
    private var captureStartedAt: ContinuousClock.Instant?
    private var isWaitingForCountdown = false
    private var isPreparingSelectionContent = false
    private var isPresentingInteractiveSelection = false
    private var isPresentingInteractiveColorPicker = false
    private var activeSelectionPresenter: (any ScreenshotSelectionPresenting)?
    private var activePreparationPresenter: (any ScreenshotPreparationPresenting)?
    private var activeColorPickerPresenter: (any ScreenshotColorPickerPresenting)?
    private var isEnabled = true
    private var pendingTranslationRetry = false
    private var sessionArtifacts: [ScreenshotArtifact] = []

    init(
        authorization: any ScreenRecordingAuthorizing,
        captureService: any ScreenshotCapturing,
        clipboardWriter: any ScreenshotClipboardWriting = ScreenshotPasteboardWriter(),
        colorClipboardWriter: any ScreenshotColorClipboardWriting = SystemScreenshotColorClipboardWriter(),
        recognizedTextClipboardWriter: any ScreenshotRecognizedTextClipboardWriting = SystemScreenshotRecognizedTextClipboardWriter(),
        recognitionPresenter: any ScreenshotRecognitionPresenting = ScreenshotRecognitionResultPanel(),
        pinPresenter: any ScreenshotPinPresenting = ScreenshotPinWindowManager(),
        annotationPresenter: any ScreenshotArtifactAnnotationPresenting = SystemScreenshotArtifactAnnotationPresenter(),
        floatingThumbnailPresenter: any ScreenshotFloatingThumbnailPresenting = FloatingThumbnailController(),
        countdownPresenter: any ScreenshotCaptureCountdownPresenting = CaptureCountdownPanel(),
        extensionRouter: any ScreenshotCaptureExtensionRouting = PendingScreenshotCaptureExtensionRouter(),
        selectionFactory: @escaping SelectionFactory = {
            SelectionOverlayController(preferredDisplayID: $0)
        },
        workspaceSelectionFactory: @escaping WorkspaceSelectionFactory = {
            SelectionOverlayController(
                completionActionOverride: .recognizeText,
                automaticallyCompletesOnMouseUp: true,
                preferredDisplayID: $0
            )
        },
        preparationFactory: @escaping PreparationFactory = { CapturePreparationPanel() },
        workspacePreviewLoader: @escaping WorkspacePreviewLoader = {
            await ScreenshotWorkspacePreviewDataLoader.load($0)
        },
        colorPickerFactory: ColorPickerFactory? = nil,
        configurationProvider: @escaping ConfigurationProvider = { .init() },
        saveDestinationProvider: SaveDestinationProvider? = nil,
        translationRequestHandler: @escaping TranslationRequestHandler = { _ in },
        translationFeedbackPresenter: any ScreenshotTranslationFeedbackPresenting = ScreenshotTranslationFeedbackAlert(),
        captureFeedbackPresenter: any ScreenshotTranslationFeedbackPresenting = ScreenshotTranslationFeedbackAlert(title: "截取屏幕"),
        invalidateService: @escaping ServiceInvalidation = {},
        registerShortcuts: @escaping ShortcutAction = {},
        unregisterShortcuts: @escaping ShortcutAction = {}
    ) {
        self.authorization = authorization
        self.captureService = captureService
        self.clipboardWriter = clipboardWriter
        self.colorClipboardWriter = colorClipboardWriter
        self.recognizedTextClipboardWriter = recognizedTextClipboardWriter
        self.recognitionPresenter = recognitionPresenter
        self.pinPresenter = pinPresenter
        self.annotationPresenter = annotationPresenter
        self.floatingThumbnailPresenter = floatingThumbnailPresenter
        self.countdownPresenter = countdownPresenter
        self.extensionRouter = extensionRouter
        self.selectionFactory = selectionFactory
        self.workspaceSelectionFactory = workspaceSelectionFactory
        self.preparationFactory = preparationFactory
        self.workspacePreviewLoader = workspacePreviewLoader
        self.colorPickerFactory = colorPickerFactory ?? {
            ColorPickerController(captureService: captureService)
        }
        self.configurationProvider = configurationProvider
        self.saveDestinationProvider = saveDestinationProvider ?? Self.chooseSaveDestination
        self.translationRequestHandler = translationRequestHandler
        self.translationFeedbackPresenter = translationFeedbackPresenter
        self.captureFeedbackPresenter = captureFeedbackPresenter
        self.invalidateService = invalidateService
        self.registerShortcuts = registerShortcuts
        self.unregisterShortcuts = unregisterShortcuts
    }

    var permissionState: ScreenshotPermissionState {
        authorization.status
    }

    func attachLauncher(_ launcher: any ScreenshotLauncherPresenting) {
        self.launcher = launcher
    }

    func featureState() -> FeatureState {
        guard isEnabled else { return .disabled }
        switch authorization.status {
        case .notRequested, .authorized:
            return .available
        case .denied, .restricted:
            return .restricted(message: "需要配置屏幕录制权限")
        }
    }

    func route(_ action: ScreenshotPluginAction) async throws -> FeatureActionResult {
        guard isEnabled else {
            return .requiresSetup(message: "截取屏幕功能已停用")
        }
        recoverInterruptedCaptureIfNeeded()
        guard captureTask == nil, workspaceTextCaptureTask == nil else {
            throw ScreenshotCoordinatorError.busy
        }

        switch action {
        case .captureDefaultMode:
            return try await captureDefaultMode()
        case .captureAllDisplays:
            return try await captureAllDisplays()
        case .pickColor:
            return try await pickColor()
        }
    }

    /// 供全局快捷键入口调用：若上一次框选、取色、倒计时或工作台框选尚未提交（或已被外部中断），
    /// 先立即取消并释放状态，使新的截图快捷键始终能即时响应，不会卡在 busy。
    /// 若已进入最终捕获/保存弹窗/长图与 GIF 录制阶段，则保持保护不打断。
    func prepareForGlobalShortcut() {
        recoverInterruptedCaptureIfNeeded()
        if workspaceTextCaptureTask != nil {
            if isPresentingInteractiveSelection || isPreparingSelectionContent {
                activeSelectionPresenter?.cancel()
                workspaceTextCaptureTask?.cancel()
                clearWorkspaceCaptureState()
            }
        }
        guard let id = activeCaptureID else { return }
        if isPresentingInteractiveSelection || isPresentingInteractiveColorPicker || isWaitingForCountdown {
            activeSelectionPresenter?.cancel()
            activeColorPickerPresenter?.cancel()
            countdownPresenter.cancel()
            captureTask?.cancel()
            finishCapture(id: id)
        } else if isPreparingSelectionContent {
            captureTask?.cancel()
            finishCapture(id: id)
        }
    }

    /// 自愈兜底：当选区或取色遮罩因系统行为已全部不可见，但任务尚未退出时，主动回收残留会话。
    func recoverInterruptedCaptureIfNeeded() {
        if isPresentingInteractiveSelection, activeSelectionPresenter?.hasVisiblePanels == false {
            activeSelectionPresenter?.cancel()
            if workspaceTextCaptureTask != nil {
                workspaceTextCaptureTask?.cancel()
                clearWorkspaceCaptureState()
            }
            if let id = activeCaptureID {
                captureTask?.cancel()
                finishCapture(id: id)
            }
        }
        if isPresentingInteractiveColorPicker, activeColorPickerPresenter?.hasVisiblePanels == false {
            activeColorPickerPresenter?.cancel()
            if let id = activeCaptureID {
                captureTask?.cancel()
                finishCapture(id: id)
            }
        }
    }

    @discardableResult
    func requestAuthorization() -> ScreenshotPermissionState {
        if authorization.status == .notRequested {
            return authorization.requestAccess()
        }
        return authorization.status
    }

    func openSystemSettings() {
        authorization.openSystemSettings()
    }

    /// 供翻译和 OCR 工作台使用的专用选区识别流程。
    /// 截图产物只作为临时识别输入，完成（或失败）后在返回前请求服务删除，
    /// 工作台只保留一份内存预览，不进入截图历史。
    func captureTextForWorkspace(preferredDisplayID: UInt32? = nil) async throws -> ScreenTextCaptureResult {
        // 必须在任何 XPC await 或应用激活之前冻结触发屏幕。
        let targetDisplayID = preferredDisplayID ?? TouchScreenPlacement.activeDisplayID
        guard isEnabled else {
            throw ScreenTextCaptureError.unavailable("截取屏幕功能已停用")
        }
        guard authorization.status == .authorized else {
            throw ScreenTextCaptureError.permissionRequired
        }
        recoverInterruptedCaptureIfNeeded()
        guard captureTask == nil, workspaceTextCaptureTask == nil else {
            throw ScreenTextCaptureError.busy
        }

        let workspaceCaptureID = UUID()
        let captureService = captureService
        let workspacePreviewLoader = workspacePreviewLoader
        let configuration = configurationProvider()
        activeWorkspaceCaptureID = workspaceCaptureID
        captureStartedAt = ContinuousClock.now
        isPreparingSelectionContent = true
        let task = Task { @MainActor [weak self] () throws -> ScreenTextCaptureResult in
            try Task.checkCancellation()
            guard let self, self.activeWorkspaceCaptureID == workspaceCaptureID else { throw CancellationError() }
            let preparation = self.preparationFactory()
            self.activePreparationPresenter = preparation
            preparation.show { [weak self] in
                guard self?.activeWorkspaceCaptureID == workspaceCaptureID else { return }
                self?.workspaceTextCaptureTask?.cancel()
            }
            defer { preparation.hide() }
            return try await TouchScreenPlacement.$hotKeyDisplayID.withValue(targetDisplayID) {
                try await withFrozenSelection(using: captureService) { content in
                    let presenter = self.workspaceSelectionFactory(targetDisplayID)
                    try await presenter.prepare(from: content)
                    try Task.checkCancellation()
                    preparation.hide()
                    if self.activeWorkspaceCaptureID == workspaceCaptureID { self.activePreparationPresenter = nil }
                    if self.activeWorkspaceCaptureID == workspaceCaptureID {
                        self.isPreparingSelectionContent = false
                        self.activeSelectionPresenter = presenter
                        self.isPresentingInteractiveSelection = true
                    }
                    defer {
                        if self.activeWorkspaceCaptureID == workspaceCaptureID {
                            self.isPresentingInteractiveSelection = false
                            self.activeSelectionPresenter = nil
                        }
                    }

                    guard let selection = await presenter.select(from: content) else {
                        let presentationError = presenter.presentationError
                        if presentationError == nil, self.activeWorkspaceCaptureID == workspaceCaptureID {
                            self.clearWorkspaceCaptureState()
                        }
                        if let error = presentationError { throw error }
                        throw ScreenTextCaptureError.cancelled
                    }
                    try Task.checkCancellation()

                let request = ScreenshotCaptureRequest(
                    mode: .ocrRegion,
                    delay: .none,
                    target: selection.target,
                    windowShadow: selection.windowShadow,
                    output: configuration.output,
                    history: .init(isEnabled: false, keepsFilesWhenDisabled: false),
                    frozenContent: content.frozenArtifacts.isEmpty ? nil : content
                )
                guard let artifact = try await captureService.captureArtifact(request) else {
                    throw ScreenTextCaptureError.noText
                }

                do {
                    let previewImageData = await workspacePreviewLoader(artifact)
                    try Task.checkCancellation()
                    let result = try await captureService.recognize(.init(
                        artifact: artifact,
                        configuration: configuration.ocr
                    ))
                    let text = result.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { throw ScreenTextCaptureError.noText }
                    let captureResult = ScreenTextCaptureResult(
                        text: text,
                        previewImageData: previewImageData
                    )
                    await deleteTemporaryArtifact(artifact, using: captureService)
                    return captureResult
                } catch {
                    await deleteTemporaryArtifact(artifact, using: captureService)
                    throw error
                }
            }
        }
        }
        workspaceTextCaptureTask = task
        defer {
            if activeWorkspaceCaptureID == workspaceCaptureID {
                clearWorkspaceCaptureState()
            }
        }

        do {
            return try await task.value
        } catch is CancellationError {
            throw ScreenTextCaptureError.cancelled
        } catch let error as ScreenTextCaptureError {
            throw error
        } catch let error as ScreenshotFeatureError {
            switch error {
            case .permissionDenied: throw ScreenTextCaptureError.permissionRequired
            case .cancelled: throw ScreenTextCaptureError.cancelled
            case .serviceTimedOut: throw ScreenTextCaptureError.timedOut
            case let .recognitionFailed(message):
                throw ScreenTextCaptureError.unavailable(message)
            default: throw ScreenTextCaptureError.unavailable(error.localizedDescription)
            }
        } catch {
            throw ScreenTextCaptureError.unavailable(error.localizedDescription)
        }
    }

    func recentScreenshots() async throws -> [ScreenshotArtifact] {
        let history = try await captureService.recentArtifacts()
        var seen = Set<UUID>()
        return Array((sessionArtifacts + history).sorted { $0.createdAt > $1.createdAt }
            .filter { seen.insert($0.id).inserted }.prefix(20))
    }

    func recentScreenshotActions() -> FloatingThumbnailActions {
        floatingThumbnailActions(configuration: configurationProvider())
    }

    func cancelWorkspaceTextCapture() {
        guard workspaceTextCaptureTask != nil else { return }
        activeSelectionPresenter?.cancel()
        workspaceTextCaptureTask?.cancel()
        clearWorkspaceCaptureState()
        pendingTranslationRetry = false
    }

    private func clearWorkspaceCaptureState() {
        workspaceTextCaptureTask = nil
        activeWorkspaceCaptureID = nil
        if activeCaptureID == nil {
            activePreparationPresenter?.hide()
            activePreparationPresenter = nil
            activeSelectionPresenter = nil
            isPresentingInteractiveSelection = false
            isPreparingSelectionContent = false
            captureStartedAt = nil
        }
    }

    func activate() async {
        isEnabled = true
        registerShortcuts()
    }

    func deactivate() async {
        guard isEnabled else { return }
        isEnabled = false
        activePreparationPresenter?.hide()
        activePreparationPresenter = nil
        activeSelectionPresenter?.cancel()
        activeColorPickerPresenter?.cancel()
        recognitionPresenter.dismiss()
        floatingThumbnailPresenter.dismissAll()
        countdownPresenter.cancel()
        extensionRouter.cancel()
        captureTask?.cancel()
        workspaceTextCaptureTask?.cancel()
        unregisterShortcuts()
        await invalidateService()
    }

    private func captureDefaultMode() async throws -> FeatureActionResult {
        // 快捷键/卡片点击时的屏幕是本次请求上下文的一部分。后续枚举内容、
        // 隐藏启动器或激活应用都不能再改变它。
        let preferredDisplayID = TouchScreenPlacement.activeDisplayID
        guard requestAuthorization() == .authorized else {
            return .requiresSetup(message: "请允许一念录制屏幕")
        }

        hideLauncherIfNeeded()
        let captureID = UUID()
        let presenter = selectionFactory(preferredDisplayID)
        activeSelectionPresenter = presenter
        captureStartedAt = ContinuousClock.now
        let captureService = captureService
        let countdownPresenter = countdownPresenter
        let extensionRouter = extensionRouter
        let configuration = configurationProvider()
        isWaitingForCountdown = configuration.defaultDelay != .none
        isPreparingSelectionContent = configuration.defaultDelay == .none
        let task = Task { @MainActor [weak self] () throws -> CaptureFlowOutcome in
            try Task.checkCancellation()
            guard let self, self.activeCaptureID == captureID else { throw CancellationError() }
            if configuration.defaultDelay != .none {
                if self.activeCaptureID == captureID { self.isWaitingForCountdown = true }
                defer { if self.activeCaptureID == captureID { self.isWaitingForCountdown = false } }
                try await countdownPresenter.wait(for: configuration.defaultDelay)
            }
            try Task.checkCancellation()
            guard self.activeCaptureID == captureID else { throw CancellationError() }
            presenter.configure(configuration: configuration)
            if self.activeCaptureID == captureID { self.isPreparingSelectionContent = true }
            let preparation = self.preparationFactory()
            self.activePreparationPresenter = preparation
            preparation.show { [weak self] in
                guard self?.activeCaptureID == captureID else { return }
                self?.captureTask?.cancel()
            }
            defer { preparation.hide() }
            return try await withFrozenSelection(using: captureService) { content in
                try await presenter.prepare(from: content)
                try Task.checkCancellation()
                preparation.hide()
                if self.activeCaptureID == captureID { self.activePreparationPresenter = nil }
                if self.activeCaptureID == captureID {
                    self.isPreparingSelectionContent = false
                    self.isPresentingInteractiveSelection = true
                }
                let selection = await presenter.select(from: content)
                if self.activeCaptureID == captureID {
                    self.isPresentingInteractiveSelection = false
                }
                guard let selection else {
                    if let error = presenter.presentationError { throw error }
                    // 选区遮罩已经关闭：在后台清理冻结帧之前立即释放捕获锁，
                    // 保证用户按 Esc/中断后紧接着再次按快捷键也能立刻进入新一轮截图。
                    self.finishCapture(id: captureID)
                    return CaptureFlowOutcome.cancelled
                }
                let preferredPinFrame = Self.pinFrame(for: selection.target, content: content, windowShadow: selection.windowShadow)
                try Task.checkCancellation()

                switch selection.completionAction {
                case .scrollingCapture:
                    let result = try await extensionRouter.start(.init(
                        kind: .scrollingCapture,
                        target: selection.target,
                        windowShadow: selection.windowShadow
                    ))
                    return .result(result)
                case .gifRecording:
                    let result = try await extensionRouter.start(.init(
                        kind: .gifRecording,
                        target: selection.target,
                        windowShadow: selection.windowShadow
                    ))
                    return .result(result)
                case .copy, .save, .pin, .recognizeText, .translate:
                    break
                }

                let request = ScreenshotCaptureRequest(
                    mode: selection.completionAction == .recognizeText || selection.completionAction == .translate
                        ? .ocrRegion
                        : Self.mode(for: selection.target),
                    // 可见倒计时已在主进程完成。XPC 收到请求后必须立即捕获，
                    // 否则会出现双重等待，且 HUD 关闭时间无法与最终帧严格对齐。
                    delay: .none,
                    target: selection.target,
                    windowShadow: selection.windowShadow,
                    // 钉图是持续显示、反复缩放的视觉产物，不能继承 JPEG/HEIF 的有损导出设置。
                    // 始终保留无损原始像素；用户的格式偏好仍只影响复制、保存和历史导出。
                    output: selection.completionAction == .pin
                        ? .init(format: .png, quality: 1)
                        : configuration.output,
                    annotations: selection.annotations,
                    history: selection.completionAction == .translate
                        ? .init(isEnabled: false, keepsFilesWhenDisabled: false)
                        : configuration.history,
                    frozenContent: content.frozenArtifacts.isEmpty ? nil : content
                )
                let artifact = try await captureService.captureArtifact(request)
                if let artifact, selection.completionAction != .translate {
                    self.sessionArtifacts.insert(artifact, at: 0)
                    self.sessionArtifacts = Array(self.sessionArtifacts.prefix(20))
                }
                switch selection.completionAction {
                case .copy:
                    if let artifact {
                        try await self.performPostCaptureActions(for: artifact, configuration: configuration)
                    }
                case .save:
                    if let artifact {
                        try await self.save(artifact, configuration: configuration, asksForDestination: true)
                    }
                case .pin:
                    if let artifact {
                        var frame = preferredPinFrame
                        if let original = frame,
                           selection.annotations.contains(where: { $0.kind == .beautify }) ||
                           abs(original.width / max(1, original.height) - artifact.pointSize.width / max(1, artifact.pointSize.height)) > 0.001 {
                            frame = CGRect(x: original.minX, y: original.maxY - artifact.pointSize.height,
                                width: artifact.pointSize.width, height: artifact.pointSize.height)
                        }
                        try self.pinPresenter.pin(artifact, preferredFrame: frame)
                    }
                case .recognizeText:
                    if let artifact {
                        try await self.recognizeAndPresent(artifact, configuration: configuration)
                    }
                case .translate:
                    if let artifact {
                        try await self.recognizeAndTranslate(artifact, configuration: configuration)
                    }
                case .scrollingCapture, .gifRecording:
                    break
                }
                return .result(.completed)
            }
        }
        activeCaptureID = captureID
        captureTask = task

        do {
            let outcome = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
                Task { @MainActor in
                    presenter.cancel()
                    countdownPresenter.cancel()
                    extensionRouter.cancel()
                }
            }
            finishCapture(id: captureID)
            return finish(outcome)
        } catch ScreenshotCoordinatorError.noCaptureControlsSpace {
            finishCapture(id: captureID)
            captureFeedbackPresenter.present(message: "选区外没有控制栏空间，请缩小选区或连接另一块显示器后重新截图。") { [weak self] in
                self?.retryCaptureAfterFeedback()
            }
            return .completed
        } catch is CancellationError {
            finishCapture(id: captureID)
            return .completed
        } catch let error as ScreenshotFeatureError where error == .cancelled {
            finishCapture(id: captureID)
            return .completed
        } catch {
            finishCapture(id: captureID)
            throw error
        }
    }

    private func retryCaptureAfterFeedback() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await route(.captureDefaultMode)
                if case .requiresSetup = result {
                    NotificationCenter.default.post(name: .openTouchSettings, object: TouchSettingsDestination(section: .permissions))
                } else {
                    NotificationCenter.default.post(name: .touchScreenshotDidComplete, object: nil)
                }
            } catch {
                captureFeedbackPresenter.present(message: ScreenshotRecognitionErrorMessage.text(for: error)) { [weak self] in
                    self?.retryCaptureAfterFeedback()
                }
            }
        }
    }

    private func captureAllDisplays() async throws -> FeatureActionResult {
        guard requestAuthorization() == .authorized else {
            return .requiresSetup(message: "请允许一念录制屏幕")
        }

        hideLauncherIfNeeded()
        let captureID = UUID()
        captureStartedAt = ContinuousClock.now
        let captureService = captureService
        let countdownPresenter = countdownPresenter
        let configuration = configurationProvider()
        let task = Task { @MainActor [weak self] () throws -> CaptureFlowOutcome in
            guard let self else { throw CancellationError() }
            if self.activeCaptureID == captureID { self.isPreparingSelectionContent = true }
            let content = try await captureService.availableSelectionContent()
            if self.activeCaptureID == captureID { self.isPreparingSelectionContent = false }
            let displayIDs = content.displays.map(\.id)
            guard !displayIDs.isEmpty else {
                throw ScreenshotCoordinatorError.noDisplaysAvailable
            }
            if configuration.defaultDelay != .none {
                if self.activeCaptureID == captureID { self.isWaitingForCountdown = true }
                defer { if self.activeCaptureID == captureID { self.isWaitingForCountdown = false } }
                try await countdownPresenter.wait(for: configuration.defaultDelay)
                try Task.checkCancellation()
            }
            let request = ScreenshotCaptureRequest(
                mode: .allDisplays,
                delay: .none,
                target: .allDisplays(displayIDs: displayIDs),
                windowShadow: configuration.windowShadow,
                output: configuration.output,
                history: configuration.history
            )
            if let artifact = try await captureService.captureArtifact(request) {
                try await self.performPostCaptureActions(for: artifact, configuration: configuration)
            }
            return CaptureFlowOutcome.result(.completed)
        }
        activeCaptureID = captureID
        captureTask = task

        do {
            let outcome = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
                Task { @MainActor in countdownPresenter.cancel() }
            }
            finishCapture(id: captureID)
            return finish(outcome)
        } catch is CancellationError {
            finishCapture(id: captureID)
            return .completed
        } catch let error as ScreenshotFeatureError where error == .cancelled {
            finishCapture(id: captureID)
            return .completed
        } catch {
            finishCapture(id: captureID)
            throw error
        }
    }

    private func performPostCaptureActions(
        for artifact: ScreenshotArtifact,
        configuration: ScreenshotFeatureConfiguration
    ) async throws {
        if !sessionArtifacts.contains(where: { $0.id == artifact.id }) {
            sessionArtifacts.insert(artifact, at: 0)
            sessionArtifacts = Array(sessionArtifacts.prefix(20))
        }
        let policy = ScreenshotPostCapturePolicy(configuration: configuration)
        if policy.showsThumbnail {
            ScreenshotThumbnailPerformanceRecorder.shared.begin()
        }
        do {
            if policy.copiesToClipboard {
                try clipboardWriter.write(artifact)
            }
            if policy.savesToConfiguredLocation {
                try await save(artifact, configuration: configuration)
            }
            if policy.beginsAnnotation {
                try annotationPresenter.presentForAnnotation(artifact)
            }
            if policy.showsThumbnail {
                floatingThumbnailPresenter.present(
                    artifact: artifact,
                    timeout: configuration.thumbnailTimeout,
                    actions: floatingThumbnailActions(configuration: configuration)
                )
            }
        } catch {
            ScreenshotThumbnailPerformanceRecorder.shared.cancel()
            throw error
        }
    }

    private func floatingThumbnailActions(
        configuration: ScreenshotFeatureConfiguration
    ) -> FloatingThumbnailActions {
        let captureService = captureService
        return FloatingThumbnailActions(
            annotate: { [annotationPresenter] artifact in
                try annotationPresenter.presentForAnnotation(artifact)
            },
            pin: configuration.showsPinAction ? { [pinPresenter] artifact in
                try pinPresenter.pin(artifact)
            } : nil,
            copy: { [clipboardWriter] artifact in
                try clipboardWriter.write(artifact)
            },
            recognize: { [weak self] artifact in
                Task { @MainActor [weak self] in
                    try? await self?.recognizeAndPresent(artifact, configuration: configuration)
                }
            },
            save: { [weak self] artifact in
                guard let self else { throw ScreenshotFeatureError.cancelled }
                try await self.save(artifact, configuration: configuration, asksForDestination: true)
            },
            export: { artifact, destinationURL in
                try await captureService.exportArtifact(artifact, to: destinationURL)
            },
            delete: { [weak self] artifact in
                try await captureService.deleteArtifact(artifact)
                self?.sessionArtifacts.removeAll { $0.id == artifact.id }
            }
        )
    }

    private func save(
        _ artifact: ScreenshotArtifact,
        configuration: ScreenshotFeatureConfiguration,
        asksForDestination: Bool = false
    ) async throws {
        let resolved: ScreenshotSaveDestination.Resolved
        do {
            resolved = try ScreenshotSaveDestination.resolve(configuration.saveLocation)
        } catch {
            throw ScreenshotFeatureError.storageFailed(message: "截图保存目录不可用：\(error)")
        }
        let directory = resolved.directory
        let securityScopedDirectory = resolved.securityScoped

        defer { securityScopedDirectory?.stopAccessingSecurityScopedResource() }
        let fileName = configuration.suggestedFileName(
            fileExtension: URL(fileURLWithPath: artifact.relativePath).pathExtension,
            at: artifact.createdAt
        )
        let suggestedURL = nextAvailableURL(
            in: directory.standardizedFileURL,
            fileName: fileName
        )
        let destination: URL
        if asksForDestination {
            guard let selectedURL = saveDestinationProvider(suggestedURL, artifact.uniformTypeIdentifier) else {
                return
            }
            destination = selectedURL
        } else {
            destination = suggestedURL
        }
        _ = try await captureService.exportArtifact(
            artifact,
            to: destination,
            allowsOverwrite: asksForDestination
        )
    }


    private static func chooseSaveDestination(suggestedURL: URL, contentType: String) -> URL? {
        ScreenshotSavePrompt.chooseDestination(suggestedURL: suggestedURL, contentType: contentType)
    }

    static func pinFrame(
        for target: ScreenshotCaptureTarget,
        content: ScreenshotSelectionContent,
        windowShadow: ScreenshotWindowShadow = .excluded,
        screens: [NSScreen] = NSScreen.screens
    ) -> CGRect? {
        let targetRect: ScreenshotRect
        let displayID: UInt32
        switch target {
        case let .region(id, rect):
            displayID = id
            targetRect = rect
        case let .window(windowID):
            guard let window = content.windows.first(where: { $0.id == windowID }),
                  let display = content.displays.first(where: {
                      CGRect(x: $0.frame.x, y: $0.frame.y, width: $0.frame.width, height: $0.frame.height)
                          .intersects(CGRect(x: window.frame.x, y: window.frame.y, width: window.frame.width, height: window.frame.height))
                  }) else { return nil }
            displayID = display.id
            targetRect = content.windowSelectionRect(id: window.id, shadow: windowShadow) ?? window.frame
        case let .display(id):
            guard let display = content.displays.first(where: { $0.id == id }) else { return nil }
            displayID = id
            targetRect = display.frame
        case .interactive, .allDisplays:
            return nil
        }

        guard let descriptor = content.displays.first(where: { $0.id == displayID }),
              let screen = screens.first(where: { screen in
                  (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
              }) else { return nil }
        let positionedRect: ScreenshotRect
        if case .region = target {
            let localRect = CGRect(
                x: CGFloat(targetRect.x - descriptor.frame.x),
                y: CGFloat(targetRect.y - descriptor.frame.y),
                width: CGFloat(targetRect.width),
                height: CGFloat(targetRect.height)
            )
            guard let alignedLocalRect = ScreenshotPixelGeometry.alignedLocalRect(
                localRect,
                displayPointSize: CGSize(
                    width: CGFloat(descriptor.frame.width),
                    height: CGFloat(descriptor.frame.height)
                ),
                displayPixelSize: CGSize(
                    width: CGFloat(descriptor.pixelSize.width),
                    height: CGFloat(descriptor.pixelSize.height)
                ),
                scaleFactor: CGFloat(descriptor.scaleFactor)
            ) else { return nil }
            positionedRect = .init(
                x: descriptor.frame.x + Double(alignedLocalRect.minX),
                y: descriptor.frame.y + Double(alignedLocalRect.minY),
                width: Double(alignedLocalRect.width),
                height: Double(alignedLocalRect.height)
            )
        } else {
            positionedRect = targetRect
        }

        let xOffset = CGFloat(positionedRect.x - descriptor.frame.x)
        let yOffsetFromTop = CGFloat(positionedRect.y - descriptor.frame.y)
        return CGRect(
            x: screen.frame.minX + xOffset,
            y: screen.frame.maxY - yOffsetFromTop - CGFloat(positionedRect.height),
            width: CGFloat(positionedRect.width),
            height: CGFloat(positionedRect.height)
        )
    }

    private func nextAvailableURL(in directory: URL, fileName: String) -> URL {
        ScreenshotSaveDestination.nextAvailableURL(in: directory, fileName: fileName)
    }

    private func recognizeAndPresent(
        _ artifact: ScreenshotArtifact,
        configuration: ScreenshotFeatureConfiguration
    ) async throws {
        let captureService = captureService
        let recognizedTextClipboardWriter = recognizedTextClipboardWriter
        let recognize: ScreenshotRecognitionPresenting.RetryAction = {
            let result = try await captureService.recognize(.init(
                artifact: artifact,
                configuration: configuration.ocr
            ))
            if configuration.ocr.copiesRecognizedText, !result.fullText.isEmpty {
                try recognizedTextClipboardWriter.writeRecognizedText(result.fullText)
            }
            return result
        }
        do {
            let result = try await recognize()
            recognitionPresenter.present(
                artifact: artifact,
                presentation: .result(result),
                retry: recognize
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ScreenshotFeatureError where error == .cancelled {
            throw error
        } catch {
            recognitionPresenter.present(
                artifact: artifact,
                presentation: .failure(message: ScreenshotRecognitionErrorMessage.text(for: error)),
                retry: recognize
            )
        }
    }

    private func recognizeAndTranslate(
        _ artifact: ScreenshotArtifact,
        configuration: ScreenshotFeatureConfiguration
    ) async throws {
        do {
            let result = try await captureService.recognize(.init(
                artifact: artifact,
                configuration: configuration.ocr
            ))
            try Task.checkCancellation()
            let text = result.fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                presentTranslationFeedback("未识别到可翻译的文字，请重新选择区域。")
                await deleteTemporaryArtifact(artifact, using: captureService)
                return
            }
            translationRequestHandler(.init(
                text: text,
                source: .screenCapture,
                recognizedLanguageCode: nil
            ))
        } catch is CancellationError {
            presentTranslationFeedback("识别已取消，请重新选择区域。")
        } catch let error as ScreenshotFeatureError where error == .cancelled {
            presentTranslationFeedback("识别已取消，请重新选择区域。")
        } catch {
            presentTranslationFeedback(
                "\(ScreenshotRecognitionErrorMessage.text(for: error))，请重新选择区域。"
            )
        }
        await deleteTemporaryArtifact(artifact, using: captureService)
    }

    private func presentTranslationFeedback(_ message: String) {
        translationFeedbackPresenter.present(message: message) { [weak self] in
            self?.retryTranslationCapture()
        }
    }

    private func retryTranslationCapture() {
        guard captureTask == nil else {
            pendingTranslationRetry = true
            return
        }
        Task { @MainActor [weak self] in
            _ = try? await self?.route(.captureDefaultMode)
        }
    }

    private func pickColor() async throws -> FeatureActionResult {
        guard requestAuthorization() == .authorized else {
            return .requiresSetup(message: "请允许一念录制屏幕")
        }

        hideLauncherIfNeeded()
        let captureID = UUID()
        let presenter = colorPickerFactory()
        activeColorPickerPresenter = presenter
        captureStartedAt = ContinuousClock.now
        let captureService = captureService
        let colorClipboardWriter = colorClipboardWriter
        let task = Task { @MainActor [weak self] () throws -> CaptureFlowOutcome in
            guard let self else { throw CancellationError() }
            if self.activeCaptureID == captureID { self.isPreparingSelectionContent = true }
            let content = try await captureService.availableSelectionContent()
            if self.activeCaptureID == captureID {
                self.isPreparingSelectionContent = false
                self.isPresentingInteractiveColorPicker = true
            }
            let color = await presenter.pick(from: content)
            if self.activeCaptureID == captureID {
                self.isPresentingInteractiveColorPicker = false
            }
            guard let color else {
                self.finishCapture(id: captureID)
                return CaptureFlowOutcome.cancelled
            }
            try Task.checkCancellation()
            try colorClipboardWriter.write(color)
            return .result(.completed)
        }
        activeCaptureID = captureID
        captureTask = task

        do {
            let outcome = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
                Task { @MainActor in presenter.cancel() }
            }
            finishCapture(id: captureID)
            return finish(outcome)
        } catch is CancellationError {
            finishCapture(id: captureID)
            return .completed
        } catch let error as ScreenshotFeatureError where error == .cancelled {
            finishCapture(id: captureID)
            return .completed
        } catch {
            finishCapture(id: captureID)
            throw error
        }
    }

    private func hideLauncherIfNeeded() {
        if launcher?.isLauncherVisible == true {
            launcher?.hideLauncher()
        }
    }

    private func finish(_ outcome: CaptureFlowOutcome) -> FeatureActionResult {
        switch outcome {
        case .cancelled:
            // 用户主动按 Escape 或点击取消时，截图流程应安静结束，不能把启动器
            // 强行带回前台打断用户正在使用的应用。
            return .completed
        case .result(let result):
            return result
        }
    }

    private static func mode(for target: ScreenshotCaptureTarget) -> ScreenshotCaptureMode {
        switch target {
        case .region:
            .region
        case .window:
            .window
        case .display:
            .fullScreen
        case .allDisplays:
            .allDisplays
        case .interactive:
            .region
        }
    }

    private func finishCapture(id: UUID) {
        guard activeCaptureID == id else { return }
        activePreparationPresenter?.hide()
        activePreparationPresenter = nil
        activeSelectionPresenter = nil
        activeColorPickerPresenter = nil
        activeCaptureID = nil
        captureTask = nil
        isWaitingForCountdown = false
        isPreparingSelectionContent = false
        isPresentingInteractiveSelection = false
        isPresentingInteractiveColorPicker = false
        captureStartedAt = nil
        if pendingTranslationRetry {
            pendingTranslationRetry = false
            retryTranslationCapture()
        }
    }
}

private func deleteTemporaryArtifact(
    _ artifact: ScreenshotArtifact,
    using captureService: any ScreenshotCapturing
) async {
    await deleteTemporaryArtifacts([artifact], using: captureService)
}

private func deleteTemporaryArtifacts(
    _ artifacts: [ScreenshotArtifact],
    using captureService: any ScreenshotCapturing
) async {
    guard !artifacts.isEmpty else { return }
    // 清理任务不能继承工作台任务的取消状态。多屏冻结帧并发删除，减少取消/完成后的等待窗口。
    let cleanupTask = Task.detached(priority: .utility) {
        await withTaskGroup(of: Void.self) { group in
            for artifact in artifacts {
                group.addTask {
                    do { try await captureService.deleteArtifact(artifact) }
                    catch { NSLog("清理临时截图失败：%@", String(describing: error)) }
                }
            }
        }
    }
    await cleanupTask.value
}

private enum ScreenshotWorkspacePreviewDataLoader {
    static func load(_ artifact: ScreenshotArtifact) async -> Data? {
        await Task.detached(priority: .utility) {
            loadSynchronously(artifact)
        }.value
    }

    private static func loadSynchronously(_ artifact: ScreenshotArtifact) -> Data? {
        guard let paths = try? ScreenshotFeaturePaths.applicationSupport() else { return nil }

        if let thumbnailRelativePath = artifact.thumbnailRelativePath,
           let thumbnailURL = try? paths.resolve(relativePath: thumbnailRelativePath),
           let thumbnailData = try? Data(contentsOf: thumbnailURL),
           !thumbnailData.isEmpty {
            return thumbnailData
        }

        guard let sourceURL = try? paths.resolve(relativePath: artifact.relativePath) else {
            return nil
        }
        return downsampledPNGData(from: sourceURL, maximumPixelSize: 720)
    }

    private static func downsampledPNGData(
        from sourceURL: URL,
        maximumPixelSize: Int
    ) -> Data? {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

@MainActor
private func withFrozenSelection<T>(using service: any ScreenshotCapturing,
    operation: @MainActor (ScreenshotSelectionContent) async throws -> T) async throws -> T {
    let content = try await service.freezeSelectionContent()
    do {
        let result = try await operation(content)
        await deleteTemporaryArtifacts(content.frozenArtifacts, using: service)
        return result
    } catch {
        await deleteTemporaryArtifacts(content.frozenArtifacts, using: service)
        throw error
    }
}
