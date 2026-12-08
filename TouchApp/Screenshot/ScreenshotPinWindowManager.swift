import AppKit
import ImageIO
import ScreenshotFeature

@MainActor
protocol ScreenshotPinPresenting: AnyObject {
    var hasVisiblePins: Bool { get }
    func pin(_ artifact: ScreenshotArtifact, preferredFrame: CGRect?) throws
}

extension ScreenshotPinPresenting {
    var hasVisiblePins: Bool { false }
    func pin(_ artifact: ScreenshotArtifact) throws {
        try pin(artifact, preferredFrame: nil)
    }
}

enum ScreenshotPinError: Error, Equatable {
    case imageUnreadable(relativePath: String)
}

/// 钉图的纯布局计算。图片区域保持原始宽高比，缩放由滚轮实时驱动。
struct ScreenshotPinLayout: Equatable {
    static let controlBarHeight: CGFloat = 0
    /// 钉图的初始几何必须严格等于选区；不能用人为最小尺寸把小选区放大。
    static let minimumImageSize = CGSize(width: 1, height: 1)
    /// 允许高分辨率截图放大到接近原始像素尺寸，避免 4K/5K 截图只能以缩小后的模糊状态查看。
    static let maximumImageSize = CGSize(width: 8_192, height: 8_192)

    let baseImageSize: CGSize

    static func scale(current: Double, wheelDelta: CGFloat, precise: Bool) -> Double {
        let sensitivity = precise ? 0.008 : 0.012
        return min(8, max(0.25, current * exp(Double(wheelDelta) * sensitivity)))
    }

    /// `NSEvent.magnification` 是相对上一帧的增量。使用指数累计可以让放大与缩小保持对称，
    /// 同时避免直接相加在小尺寸时过于迟钝、在大尺寸时又跳变过快。
    static func scale(current: Double, magnification: CGFloat) -> Double {
        min(8, max(0.25, current * exp(Double(magnification))))
    }

    var aspectRatio: CGFloat {
        baseImageSize.width / max(1, baseImageSize.height)
    }

    func imageSize(scale requestedScale: Double) -> CGSize {
        let scale = CGFloat(min(8, max(0.25, requestedScale)))
        let proposed = CGSize(
            width: baseImageSize.width * scale,
            height: baseImageSize.height * scale
        )
        let fit = min(
            1,
            Self.maximumImageSize.width / max(1, proposed.width),
            Self.maximumImageSize.height / max(1, proposed.height)
        )
        return CGSize(
            width: max(Self.minimumImageSize.width, proposed.width * fit),
            height: max(Self.minimumImageSize.height, proposed.height * fit)
        )
    }

    func contentSize(scale: Double) -> CGSize {
        let image = imageSize(scale: scale)
        return CGSize(width: image.width, height: image.height + Self.controlBarHeight)
    }

    func contentSize(forRequestedWidth requestedWidth: CGFloat) -> CGSize {
        let width = min(Self.maximumImageSize.width, max(Self.minimumImageSize.width, requestedWidth))
        let imageHeight = min(
            Self.maximumImageSize.height,
            max(Self.minimumImageSize.height, width / max(0.01, aspectRatio))
        )
        return CGSize(width: width, height: imageHeight + Self.controlBarHeight)
    }
}

/// 钉图始终使用磁盘中的原图像素渲染；当前截图流程传入的选区则是初始位置与大小的真值。
///
/// 即使历史元数据或跨显示器 scale 让选区与原图物理像素不再严格对应，也不能改变用户刚刚
/// 选定的矩形。此时只调整采样策略，不能把窗口改成原图的原生 point 尺寸。
struct ScreenshotPinImageMetrics: Equatable {
    enum SamplingMode: Equatable {
        case nativePixels
        case scaled
    }

    static func nativePointSize(pixelSize: CGSize, backingScale: CGFloat) -> CGSize {
        let scale = max(1, backingScale)
        return CGSize(
            width: max(1, pixelSize.width / scale),
            height: max(1, pixelSize.height / scale)
        )
    }

    static func initialImageSize(
        sourcePixelSize: CGSize,
        backingScale: CGFloat,
        preferredFrame: CGRect?
    ) -> CGSize {
        if let preferredFrame,
           preferredFrame.width > 0,
           preferredFrame.height > 0 {
            return preferredFrame.size
        }
        return nativePointSize(pixelSize: sourcePixelSize, backingScale: backingScale)
    }

    static func samplingMode(
        sourcePixelSize: CGSize,
        renderedPointSize: CGSize,
        backingScale: CGFloat
    ) -> SamplingMode {
        matchesSourcePixels(
            renderedPointSize: renderedPointSize,
            sourcePixelSize: sourcePixelSize,
            backingScale: backingScale
        ) ? .nativePixels : .scaled
    }

    static func matchesSourcePixels(
        renderedPointSize: CGSize,
        sourcePixelSize: CGSize,
        backingScale: CGFloat
    ) -> Bool {
        let scale = max(1, backingScale)
        let renderedPixels = CGSize(
            width: renderedPointSize.width * scale,
            height: renderedPointSize.height * scale
        )
        // 只有真正的 1:1 物理像素映射才能关闭插值。此前允许 1px 以上误差，会把轻微缩放
        // 错判为原生比例，细线和文字边缘因此仍显得发糊。
        let pixelTolerance: CGFloat = 0.01
        return abs(renderedPixels.width - sourcePixelSize.width) <= pixelTolerance
            && abs(renderedPixels.height - sourcePixelSize.height) <= pixelTolerance
    }
}

/// 管理独立的置顶截图窗口。每张钉图拥有自己的窗口状态，互不共享缩放和透明度。
@MainActor
final class ScreenshotPinWindowManager: NSObject, ScreenshotPinPresenting {
    typealias PathsProvider = () throws -> ScreenshotFeaturePaths
    typealias ConfigurationProvider = () -> ScreenshotPinConfiguration

    private let pathsProvider: PathsProvider
    private let configurationProvider: ConfigurationProvider
    private var controllers: [UUID: ScreenshotPinWindowController] = [:]

    var hasVisiblePins: Bool {
        controllers.values.contains { $0.window?.isVisible == true }
    }

    init(
        pathsProvider: @escaping PathsProvider = { try ScreenshotFeaturePaths.applicationSupport() },
        configurationProvider: @escaping ConfigurationProvider = { .init() }
    ) {
        self.pathsProvider = pathsProvider
        self.configurationProvider = configurationProvider
    }

    func pin(_ artifact: ScreenshotArtifact, preferredFrame: CGRect?) throws {
        if let existing = controllers[artifact.id] {
            existing.showWindow(nil)
            existing.window?.orderFrontRegardless()
            return
        }
        let imageURL = try pathsProvider().resolve(relativePath: artifact.relativePath)
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(
                source,
                0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ) else {
            throw ScreenshotPinError.imageUnreadable(relativePath: artifact.relativePath)
        }

        let controller = ScreenshotPinWindowController(
            artifactID: artifact.id,
            image: image,
            preferredFrame: preferredFrame,
            configuration: configurationProvider()
        )
        controller.onClose = { [weak self] id in
            self?.controllers.removeValue(forKey: id)
        }
        controllers[artifact.id] = controller
        controller.showWindow(nil)
    }
}

@MainActor
private final class ScreenshotPinWindowController: NSWindowController, NSWindowDelegate {
    let artifactID: UUID
    var onClose: ((UUID) -> Void)?

    private let sourcePixelSize: CGSize
    private var previousBackingScale: CGFloat
    private var layout: ScreenshotPinLayout
    private weak var pinContentView: ScreenshotPinContentView?
    private var isApplyingSize = false
    private var scaleEventMonitor: Any?

    init(
        artifactID: UUID,
        image: CGImage,
        preferredFrame: CGRect?,
        configuration: ScreenshotPinConfiguration
    ) {
        self.artifactID = artifactID
        let targetScreen = Self.targetScreen(for: preferredFrame)
        let backingScale = targetScreen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let sourcePixelSize = CGSize(width: image.width, height: image.height)
        self.sourcePixelSize = sourcePixelSize
        self.previousBackingScale = backingScale
        let logicalSize = ScreenshotPinImageMetrics.nativePointSize(
            pixelSize: sourcePixelSize,
            backingScale: backingScale
        )
        let sourceSizedFrame = ScreenshotPinImageMetrics.initialImageSize(
            sourcePixelSize: sourcePixelSize,
            backingScale: backingScale,
            preferredFrame: preferredFrame
        )
        let initialImageSize = preferredFrame == nil
            ? Self.initialSize(source: sourceSizedFrame)
            : sourceSizedFrame
        layout = ScreenshotPinLayout(baseImageSize: initialImageSize)
        let initialContentSize = CGSize(
            width: initialImageSize.width,
            height: initialImageSize.height + ScreenshotPinLayout.controlBarHeight
        )
        let panel = ScreenshotPinPanel(
            contentRect: CGRect(origin: .zero, size: initialContentSize),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        let contentView = ScreenshotPinContentView(
            image: image,
            logicalSize: logicalSize,
            initialOpacity: configuration.defaultOpacity
        )
        panel.contentView = contentView
        panel.identifier = NSUserInterfaceItemIdentifier("screenshot.pin.\(artifactID.uuidString)")
        panel.title = "钉图"
        panel.setAccessibilityLabel("置顶截图")
        panel.level = .floating
        panel.collectionBehavior = configuration.appearsAcrossSpaces
            ? [.canJoinAllSpaces, .fullScreenAuxiliary]
            : [.fullScreenAuxiliary]
        panel.isMovableByWindowBackground = false
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.minSize = CGSize(
            width: ScreenshotPinLayout.minimumImageSize.width,
            height: ScreenshotPinLayout.minimumImageSize.height + ScreenshotPinLayout.controlBarHeight
        )
        panel.maxSize = CGSize(
            width: ScreenshotPinLayout.maximumImageSize.width,
            height: ScreenshotPinLayout.maximumImageSize.height + ScreenshotPinLayout.controlBarHeight
        )

        super.init(window: panel)
        pinContentView = contentView
        panel.delegate = self
        contentView.onClose = { [weak panel] in panel?.close() }
        contentView.onNativeScale = { [weak self] in self?.restoreNativeScale() }
        contentView.onFitToScreen = { [weak self] in self?.fitToScreen() }
        contentView.onScaleChanged = { [weak self] value, anchor in
            self?.applyScale(value, anchorInContent: anchor)
        }
        installScrollMonitor(for: panel)
        position(
            panel,
            preferredFrame: preferredFrame,
            targetScreen: targetScreen
        )
    }

    required init?(coder: NSCoder) { nil }

    func windowWillClose(_ notification: Notification) {
        removeScaleMonitor()
        onClose?(artifactID)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !isApplyingSize else { return frameSize }
        return layout.contentSize(forRequestedWidth: frameSize.width)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        refreshForCurrentScreen()
    }

    func windowDidChangeBackingProperties(_ notification: Notification) {
        refreshForCurrentScreen()
    }

    private func applyScale(_ scale: Double, anchorInContent: CGPoint) {
        guard let panel = window else { return }
        let contentSize = layout.contentSize(scale: min(8, max(0.25, scale)))
        let oldSize = panel.frame.size
        let anchor = CGPoint(
            x: panel.frame.minX + anchorInContent.x,
            y: panel.frame.minY + anchorInContent.y
        )
        let normalizedX = min(1, max(0, anchorInContent.x / max(1, oldSize.width)))
        let normalizedY = min(1, max(0, anchorInContent.y / max(1, oldSize.height)))
        let newFrame = Self.pixelAlignedFrame(
            CGRect(
                x: anchor.x - contentSize.width * normalizedX,
                y: anchor.y - contentSize.height * normalizedY,
                width: contentSize.width,
                height: contentSize.height
            ),
            on: panel.screen
        )
        isApplyingSize = true
        panel.setFrame(newFrame, display: true, animate: false)
        isApplyingSize = false
    }

    private func restoreNativeScale() {
        guard let panel = window else { return }
        layout = ScreenshotPinLayout(baseImageSize: ScreenshotPinImageMetrics.nativePointSize(
            pixelSize: sourcePixelSize, backingScale: panel.backingScaleFactor))
        pinContentView?.resetScale()
        applyScale(1, anchorInContent: CGPoint(x: panel.frame.width / 2, y: panel.frame.height / 2))
        pinContentView?.updateContentsScale()
    }

    private func fitToScreen() {
        guard let panel = window else { return }
        let native = ScreenshotPinImageMetrics.nativePointSize(pixelSize: sourcePixelSize, backingScale: panel.backingScaleFactor)
        let available = panel.screen?.visibleFrame.size ?? native
        let fit = min(1, (available.width - 40) / max(1, native.width), (available.height - 40) / max(1, native.height))
        layout = ScreenshotPinLayout(baseImageSize: CGSize(width: native.width * fit, height: native.height * fit))
        pinContentView?.resetScale()
        applyScale(1, anchorInContent: CGPoint(x: panel.frame.width / 2, y: panel.frame.height / 2))
    }

    private func refreshForCurrentScreen() {
        guard let panel = window else { return }
        let wasNative = ScreenshotPinImageMetrics.matchesSourcePixels(renderedPointSize: panel.frame.size,
            sourcePixelSize: sourcePixelSize, backingScale: previousBackingScale)
        previousBackingScale = panel.backingScaleFactor
        if wasNative { restoreNativeScale() }
        pinContentView?.updateContentsScale()
    }

    /// 图片视图、透明度控件等子视图可能各自吞掉滚轮或捏合事件。缩放是钉图窗口的核心交互，
    /// 因此在窗口层统一捕获，只要指针位于此钉图内，滚轮和触控板捏合都能缩放。
    private func installScrollMonitor(for panel: NSPanel) {
        scaleEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .magnify]
        ) { [weak self, weak panel] event in
            guard let self,
                  let panel,
                  event.window === panel,
                  let contentView = self.pinContentView else {
                return event
            }

            let handled = switch event.type {
            case .scrollWheel:
                contentView.handleScaleScroll(event)
            case .magnify:
                contentView.handleMagnification(event)
            default:
                false
            }
            return handled ? nil : event
        }
    }

    private func removeScaleMonitor() {
        guard let scaleEventMonitor else { return }
        NSEvent.removeMonitor(scaleEventMonitor)
        self.scaleEventMonitor = nil
    }

    private func position(_ panel: NSPanel, preferredFrame: CGRect?, targetScreen: NSScreen?) {
        if let preferredFrame,
           preferredFrame.width > 0,
           preferredFrame.height > 0 {
            // 选区的位置和尺寸都是用户截图意图的唯一真值。图像的真实像素只影响采样，
            // 不能让钉图从选区左上角或选区大小偏离，更不能退回到屏幕右上角。
            panel.setFrame(Self.pixelAlignedFrame(
                CGRect(
                    x: preferredFrame.minX,
                    y: preferredFrame.maxY - panel.frame.height,
                    width: panel.frame.width,
                    height: panel.frame.height
                ),
                on: targetScreen
            ), display: true)
            return
        }
        // 没有选区来源（例如从历史记录单独钉住）时，才在来源显示器的右上角给出默认位置。
        guard let visibleFrame = (targetScreen ?? NSScreen.main)?.visibleFrame else {
            panel.center()
            return
        }
        let margin: CGFloat = 24
        panel.setFrameOrigin(CGPoint(
            x: visibleFrame.maxX - panel.frame.width - margin,
            y: visibleFrame.maxY - panel.frame.height - margin
        ))
    }

    private static func targetScreen(for preferredFrame: CGRect?) -> NSScreen? {
        guard let preferredFrame else { return TouchScreenPlacement.mouseScreen }
        return NSScreen.screens.first(where: { $0.frame.intersects(preferredFrame) })
            ?? TouchScreenPlacement.mouseScreen
    }

    private static func pixelAlignedFrame(_ frame: CGRect, on screen: NSScreen?) -> CGRect {
        let scale = screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        func aligned(_ value: CGFloat) -> CGFloat {
            (value * scale).rounded() / scale
        }
        return CGRect(
            x: aligned(frame.minX),
            y: aligned(frame.minY),
            width: max(1 / scale, aligned(frame.width)),
            height: max(1 / scale, aligned(frame.height))
        )
    }

    private static func initialSize(source: CGSize) -> CGSize {
        guard source.width > 0, source.height > 0 else {
            return CGSize(width: 320, height: 200)
        }
        // 使用当前主屏幕可见区域的 75% 而非硬编码小值，避免大截图因缩放 >50%
        // 经过线性插值后文字和细线模糊。屏幕不可用时回退到保守的默认值。
        let screenFrame = NSScreen.main?.visibleFrame
        let maximum = CGSize(
            width: max(720, (screenFrame?.width ?? 1440) * 0.75),
            height: max(520, (screenFrame?.height ?? 900) * 0.75)
        )
        let scale = min(1, maximum.width / source.width, maximum.height / source.height)
        return CGSize(
            width: max(ScreenshotPinLayout.minimumImageSize.width, source.width * scale),
            height: max(ScreenshotPinLayout.minimumImageSize.height, source.height * scale)
        )
    }

}

private final class ScreenshotPinPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ScreenshotPinContentView: NSView {
    var onScaleChanged: ((Double, CGPoint) -> Void)?
    var onNativeScale: (() -> Void)?
    var onFitToScreen: (() -> Void)?
    var onClose: (() -> Void)?

    private let imageView: ScreenshotPinImageView
    private let opacityControl = PinOpacityControl()
    private var currentScale = 1.0
    private var contextMenuPanel: NSPanel?
    private var contextMenuEventMonitor: Any?
    private var contextMenuObserverTokens: [NSObjectProtocol] = []

    init(image: CGImage, logicalSize: CGSize, initialOpacity: Double) {
        imageView = ScreenshotPinImageView(image: image, logicalSize: logicalSize)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        configureImageView()
        configureOpacityControl()
        let opacity = min(1, max(0.15, initialOpacity))
        imageView.alphaValue = CGFloat(opacity)
        opacityControl.setValue(opacity)
        imageView.onDoubleClick = { [weak self] in self?.onClose?() }
    }

    required init?(coder: NSCoder) { nil }

    func resetScale() { currentScale = 1 }

    func updateContentsScale() {
        imageView.updateContentsScale()
    }

    private func configureImageView() {
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    private func configureOpacityControl() {
        opacityControl.translatesAutoresizingMaskIntoConstraints = false
        opacityControl.onValueChanged = { [weak self] value in
            self?.imageView.alphaValue = CGFloat(min(1, max(0.15, value)))
        }
        addSubview(opacityControl)
        NSLayoutConstraint.activate([
            opacityControl.centerXAnchor.constraint(equalTo: centerXAnchor),
            opacityControl.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            opacityControl.widthAnchor.constraint(equalToConstant: 104),
            opacityControl.heightAnchor.constraint(equalToConstant: 22)
        ])
    }

    @discardableResult
    func handleScaleScroll(_ event: NSEvent) -> Bool {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY * 8
        guard abs(delta) > 0.01 else {
            return false
        }
        currentScale = ScreenshotPinLayout.scale(
            current: currentScale,
            wheelDelta: delta,
            precise: event.hasPreciseScrollingDeltas
        )
        onScaleChanged?(currentScale, convert(event.locationInWindow, from: nil))
        return true
    }

    override func scrollWheel(with event: NSEvent) {
        if !handleScaleScroll(event) {
            super.scrollWheel(with: event)
        }
    }

    @discardableResult
    func handleMagnification(_ event: NSEvent) -> Bool {
        guard abs(event.magnification) > 0.0001 else {
            return false
        }
        currentScale = ScreenshotPinLayout.scale(
            current: currentScale,
            magnification: event.magnification
        )
        onScaleChanged?(currentScale, convert(event.locationInWindow, from: nil))
        return true
    }

    override func magnify(with event: NSEvent) {
        if !handleMagnification(event) {
            super.magnify(with: event)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        dismissContextMenu()
        guard let hostWindow = window else { return }

        let menuSize = CGSize(width: 190, height: 156)
        let clickOnScreen = hostWindow.convertPoint(toScreen: event.locationInWindow)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(clickOnScreen) }) ?? hostWindow.screen
        let visibleFrame = screen?.visibleFrame ?? hostWindow.frame
        let origin = CGPoint(
            x: min(max(clickOnScreen.x, visibleFrame.minX + 6), visibleFrame.maxX - menuSize.width - 6),
            y: min(max(clickOnScreen.y - menuSize.height, visibleFrame.minY + 6), visibleFrame.maxY - menuSize.height - 6)
        )
        let menuPanel = ScreenshotPinContextMenuPanel(
            contentRect: CGRect(origin: origin, size: menuSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let menuView = ScreenshotPinContextMenuView(frame: CGRect(origin: .zero, size: menuSize))
        menuView.onNativeScale = { [weak self] in self?.dismissContextMenu(); self?.onNativeScale?() }
        menuView.onFitToScreen = { [weak self] in self?.dismissContextMenu(); self?.onFitToScreen?() }
        menuView.onCopy = { [weak self] in
            guard let self else { return }
            dismissContextMenu()
            if !imageView.copyToPasteboard() {
                NSSound.beep()
            }
        }
        menuView.onClose = { [weak self] in
            guard let self else { return }
            dismissContextMenu()
            onClose?()
        }
        menuView.onDismiss = { [weak self] in self?.dismissContextMenu() }

        menuPanel.setAccessibilityIdentifier("screenshot.pin.menu")
        menuPanel.contentView = menuView
        menuPanel.level = .popUpMenu
        menuPanel.backgroundColor = .clear
        menuPanel.isOpaque = false
        menuPanel.hasShadow = true
        menuPanel.isMovableByWindowBackground = false
        menuPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        contextMenuPanel = menuPanel
        contextMenuEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .keyDown]
        ) { [weak self, weak menuPanel] monitoredEvent in
            guard let self, let menuPanel else { return monitoredEvent }
            if monitoredEvent.type == .keyDown, monitoredEvent.keyCode == 53 {
                dismissContextMenu()
                return nil
            }
            if monitoredEvent.window !== menuPanel {
                dismissContextMenu()
            }
            return monitoredEvent
        }
        let center = NotificationCenter.default
        contextMenuObserverTokens.append(center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: menuPanel,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissContextMenu() }
        })
        contextMenuObserverTokens.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissContextMenu() }
        })
        menuPanel.makeKeyAndOrderFront(nil)
        menuPanel.makeFirstResponder(menuView)
    }

    private func dismissContextMenu() {
        if let contextMenuEventMonitor {
            NSEvent.removeMonitor(contextMenuEventMonitor)
            self.contextMenuEventMonitor = nil
        }
        for token in contextMenuObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        contextMenuObserverTokens.removeAll()
        contextMenuPanel?.orderOut(nil)
        contextMenuPanel = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            dismissContextMenu()
        }
        super.viewWillMove(toWindow: newWindow)
    }
}

private final class ScreenshotPinContextMenuPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ScreenshotPinContextMenuView: NSView {
    private let theme = ThemeRegistry.shared.definition(for: ThemeStore().theme)
    var onCopy: (() -> Void)?
    var onNativeScale: (() -> Void)?
    var onFitToScreen: (() -> Void)?
    var onClose: (() -> Void)?
    var onDismiss: (() -> Void)?

    private enum Row: Int {
        case copy
        case nativeScale
        case fitToScreen
        case close
    }

    private var hoveredRow: Row? {
        didSet {
            if oldValue != hoveredRow { needsDisplay = true }
        }
    }
    private var trackingAreaReference: NSTrackingArea?

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = theme.panel.fallback.nsColor.cgColor
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.menu)
        setAccessibilityLabel("钉图菜单")
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "原始比例 100%", target: self, selector: #selector(accessibilityNativeScale)),
            NSAccessibilityCustomAction(name: "适合当前屏幕", target: self, selector: #selector(accessibilityFitToScreen))
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        if let trackingAreaReference { removeTrackingArea(trackingAreaReference) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaReference = area
        super.updateTrackingAreas()
    }

    override func mouseMoved(with event: NSEvent) {
        hoveredRow = row(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        hoveredRow = nil
    }

    override func mouseUp(with event: NSEvent) {
        switch row(at: convert(event.locationInWindow, from: nil)) {
        case .copy: onCopy?()
        case .nativeScale: onNativeScale?()
        case .fitToScreen: onFitToScreen?()
        case .close: onClose?()
        case nil: onDismiss?()
        }
    }

    @objc private func accessibilityNativeScale() -> Bool {
        guard let onNativeScale else { return false }
        onNativeScale()
        return true
    }
    @objc private func accessibilityFitToScreen() -> Bool {
        guard let onFitToScreen else { return false }
        onFitToScreen()
        return true
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: onDismiss?()
        case 125: hoveredRow = Row(rawValue: ((hoveredRow?.rawValue ?? -1) + 1) % 4)
        case 126: hoveredRow = Row(rawValue: ((hoveredRow?.rawValue ?? 0) + 3) % 4)
        case 36, 76:
            switch hoveredRow ?? .copy {
            case .copy: onCopy?()
            case .nativeScale: onNativeScale?()
            case .fitToScreen: onFitToScreen?()
            case .close: onClose?()
            }
        default: super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rowHeight = bounds.height / 4
        if let hoveredRow {
            let highlight = CGRect(x: 5, y: CGFloat(hoveredRow.rawValue) * rowHeight + 4, width: bounds.width - 10, height: rowHeight - 8)
            theme.shortcut.fill.nsColor.setFill()
            NSBezierPath(roundedRect: highlight, xRadius: 6, yRadius: 6).fill()
        }
        NSColor.white.withAlphaComponent(0.10).setFill()
        NSRect(x: 12, y: rowHeight, width: bounds.width - 24, height: 0.7).fill()
        drawTitle("复制", row: .copy)
        drawTitle("原始比例 100%", row: .nativeScale)
        drawTitle("适合当前屏幕", row: .fitToScreen)
        drawTitle("关闭钉图", row: .close)
    }

    private func drawTitle(_ title: String, row: Row) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: theme.text.primary.nsColor,
            .paragraphStyle: paragraph
        ]
        let rowHeight = bounds.height / 4
        let textRect = CGRect(
            x: 14,
            y: CGFloat(row.rawValue) * rowHeight + (rowHeight - 17) / 2,
            width: bounds.width - 28,
            height: 17
        )
        title.draw(in: textRect, withAttributes: attributes)
    }

    private func row(at point: CGPoint) -> Row? {
        guard bounds.contains(point) else { return nil }
        return Row(rawValue: min(3, max(0, Int(point.y / (bounds.height / 4)))))
    }
}

@MainActor
private final class PinOpacityControl: NSView {
    var onValueChanged: ((Double) -> Void)?

    private let slider = NSSlider(value: 1, minValue: 0.15, maxValue: 1, target: nil, action: nil)
    private let icon = NSImageView(image: NSImage(
        systemSymbolName: "circle.lefthalf.filled",
        accessibilityDescription: "不透明度"
    ) ?? NSImage())
    private var trackingAreaReference: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 11
        slider.target = self
        slider.action = #selector(changeOpacity(_:))
        slider.isContinuous = true
        slider.controlSize = .mini
        slider.identifier = NSUserInterfaceItemIdentifier("screenshot.pin.opacity")
        slider.setAccessibilityIdentifier("screenshot.pin.opacity")
        slider.setAccessibilityLabel("钉图不透明度")
        slider.toolTip = "不透明度"
        slider.translatesAutoresizingMaskIntoConstraints = false
        icon.contentTintColor = .white
        icon.symbolConfiguration = .init(pointSize: 10, weight: .medium)
        icon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(icon)
        addSubview(slider)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 12),
            icon.heightAnchor.constraint(equalToConstant: 12),
            slider.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            slider.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        updateHighlight(false)
    }

    required init?(coder: NSCoder) { nil }

    func setValue(_ value: Double) {
        slider.doubleValue = min(slider.maxValue, max(slider.minValue, value))
        slider.toolTip = "不透明度 \(Int((slider.doubleValue * 100).rounded()))%"
    }

    override func updateTrackingAreas() {
        if let trackingAreaReference { removeTrackingArea(trackingAreaReference) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseEnteredAndExited],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaReference = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { updateHighlight(true) }
    override func mouseExited(with event: NSEvent) { updateHighlight(false) }

    @objc private func changeOpacity(_ sender: NSSlider) {
        sender.toolTip = "不透明度 \(Int((sender.doubleValue * 100).rounded()))%"
        onValueChanged?(sender.doubleValue)
    }

    private func updateHighlight(_ highlighted: Bool) {
        alphaValue = highlighted ? 1 : 0.38
        layer?.backgroundColor = NSColor.black.withAlphaComponent(highlighted ? 0.46 : 0.20).cgColor
        layer?.borderWidth = highlighted ? 0.8 : 0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
    }
}

/// 直接把原始 `CGImage` 交给最终合成图层，避免 AppKit 先创建一张视图 backing bitmap，
/// 再由 WindowServer 对该中间位图做第二次缩放。后者在非 Retina 屏幕或窗口恰好跨屏时会把
/// 文字边缘软化，即使源图和窗口实际都是 1:1 像素。
@MainActor
private final class ScreenshotPinImageView: NSView {
    private let image: CGImage
    private let logicalSize: CGSize

    init(image: CGImage, logicalSize: CGSize) {
        self.image = image
        self.logicalSize = logicalSize
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        configureLayer()
        identifier = NSUserInterfaceItemIdentifier("screenshot.pin.image")
        setAccessibilityLabel("钉住的高清截图")
        setAccessibilityHelp("原始分辨率 \(image.width) × \(image.height) 像素")
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateContentsScale()
    }

    func updateContentsScale() {
        guard let layer else { return }
        layer.contentsScale = window?.backingScaleFactor
            ?? window?.screen?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2
        updateSampling(on: layer)
    }

    override func layout() {
        super.layout()
        if let layer {
            updateSampling(on: layer)
        }
    }

    private func configureLayer() {
        guard let layer else { return }
        layer.contents = image
        layer.contentsGravity = .resize
        layer.drawsAsynchronously = false
        layer.allowsEdgeAntialiasing = false
        layer.backgroundColor = NSColor.clear.cgColor
        updateContentsScale()
    }

    private func updateSampling(on layer: CALayer) {
        let samplingMode = ScreenshotPinImageMetrics.samplingMode(
            sourcePixelSize: CGSize(width: image.width, height: image.height),
            renderedPointSize: bounds.size,
            backingScale: layer.contentsScale
        )
        switch samplingMode {
        case .nativePixels:
            layer.minificationFilter = .nearest
            layer.magnificationFilter = .nearest
        case .scaled:
            layer.minificationFilter = .linear
            layer.magnificationFilter = .linear
        }
    }

    @discardableResult
    func copyToPasteboard() -> Bool {
        let bitmap = NSBitmapImageRep(cgImage: image)
        bitmap.size = logicalSize
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            return false
        }
        let nsImage = NSImage(size: logicalSize)
        nsImage.addRepresentation(bitmap)
        guard let tiff = nsImage.tiffRepresentation else {
            return false
        }

        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        item.setData(tiff, forType: .tiff)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            onDoubleClick?()
            return
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        guard topDragRegion.contains(localPoint) else { return }
        window?.performDrag(with: event)
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(topDragRegion, cursor: .openHand)
    }

    private var topDragRegion: CGRect {
        CGRect(x: bounds.minX, y: max(bounds.minY, bounds.maxY - 28), width: bounds.width, height: min(28, bounds.height))
    }

    var onDoubleClick: (() -> Void)?
}
