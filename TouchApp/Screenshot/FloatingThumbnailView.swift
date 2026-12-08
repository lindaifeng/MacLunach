import AppKit
import SwiftUI
import ScreenshotFeature

@MainActor
final class FloatingThumbnailView: NSView, NSDraggingSource {
    var onRequestClose: (() -> Void)?
    var onSuspensionChanged: ((Bool) -> Void)?
    private var isHovering = false
    private var menuIsOpen = false
    private var isBusy = false
    private var feedbackView: NSView?
    private var retryAction: (() -> Void)?
    var hasFeedback: Bool { feedbackView != nil }
    var isSuspended: Bool { isHovering || menuIsOpen || isBusy || hasFeedback || interaction.isDragging }
    private var trackingAreaReference: NSTrackingArea?

    override func updateTrackingAreas() {
        if let trackingAreaReference { removeTrackingArea(trackingAreaReference) }
        let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingAreaReference = area
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { isHovering = true; suspensionChanged() }
    override func mouseExited(with event: NSEvent) { isHovering = false; suspensionChanged() }
    private func suspensionChanged() { onSuspensionChanged?(isSuspended) }

    override func layout() {
        super.layout()
        feedbackView?.frame = bounds
    }

    private func showFailure(_ error: Error, retry: @escaping () -> Void) {
        retryAction = retry
        feedbackView?.removeFromSuperview()
        let theme = ThemeRegistry.shared.definition(for: ThemeStore().theme)
        let view = NSHostingView(rootView: FloatingThumbnailFailureView(message: ScreenshotRecognitionErrorMessage.text(for: error), theme: theme,
            retry: { [weak self] in self?.retryAction?() }, close: { [weak self] in self?.onRequestClose?() }))
        view.frame = bounds
        addSubview(view)
        feedbackView = view
        suspensionChanged()
    }

    private func beginAction() {
        isBusy = true
        feedbackView?.removeFromSuperview()
        feedbackView = nil
        retryAction = nil
        suspensionChanged()
    }

    private func finishAction() { isBusy = false; suspensionChanged() }

    private let artifact: ScreenshotArtifact
    private let imageView = NSImageView()
    private var sourceURL: URL
    private var actions: FloatingThumbnailActions
    private var interaction = FloatingThumbnailInteractionState()
    private var mouseDownPoint = CGPoint.zero
    private var singleClickTask: Task<Void, Never>?
    private var promiseDelegate: ScreenshotFilePromiseDelegate?

    init(
        artifact: ScreenshotArtifact,
        image: NSImage,
        sourceURL: URL,
        actions: FloatingThumbnailActions
    ) {
        self.artifact = artifact
        self.sourceURL = sourceURL
        self.actions = actions
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        layer?.borderWidth = 0.5
        layer?.backgroundColor = ScreenshotChromePalette.hudSurface.withAlphaComponent(0.92).cgColor

        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            imageView.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("截图缩略图，单击标注，双击钉住")
        setAccessibilityIdentifier("screenshot.floating-thumbnail.content")
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async {
            ScreenshotThumbnailPerformanceRecorder.shared.endAfterRenderedFrame()
        }
    }

    func update(image: NSImage, sourceURL: URL, actions: FloatingThumbnailActions) {
        imageView.image = image
        self.sourceURL = sourceURL
        self.actions = actions
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        window?.makeFirstResponder(self)
        singleClickTask?.cancel()
        interaction.cancelPendingSingleClick()
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        interaction.pointerDown()
        suspensionChanged()
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let distance = hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y)
        guard interaction.pointerMoved(distance: distance) == .beginDrag else { return }
        singleClickTask?.cancel()
        suspensionChanged()
        beginFilePromiseDrag(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        switch interaction.pointerUp(clickCount: event.clickCount) {
        case .scheduleSingleClick:
            scheduleSingleClick()
        case .performDoubleClick:
            singleClickTask?.cancel()
            perform(actions.pin)
        case .none, .beginDrag:
            break
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            singleClickTask?.cancel()
            singleClickTask = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func rightMouseDown(with event: NSEvent) {
        singleClickTask?.cancel()
        singleClickTask = nil
        menuIsOpen = true
        suspensionChanged()
        NSMenu.popUpContextMenu(contextMenu(), with: event, for: self)
        menuIsOpen = false
        suspensionChanged()
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "c" {
            singleClickTask?.cancel()
            perform(actions.copy)
            return
        }
        switch event.keyCode {
        case 36, 49:
            singleClickTask?.cancel()
            perform(actions.annotate)
        case 51, 117:
            singleClickTask?.cancel()
            performAsync(actions.delete, closesAfterSuccess: true)
        case 53:
            singleClickTask?.cancel()
            onRequestClose?()
        default:
            super.keyDown(with: event)
        }
    }

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        .copy
    }

    private func scheduleSingleClick() {
        singleClickTask?.cancel()
        singleClickTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(NSEvent.doubleClickInterval))
            guard !Task.isCancelled, var state = self?.interaction, state.consumeSingleClick() else { return }
            self?.interaction = state
            self?.perform(self?.actions.annotate)
        }
    }

    private func beginFilePromiseDrag(with event: NSEvent) {
        guard let export = actions.export else {
            NSSound.beep()
            return
        }
        let delegate = ScreenshotFilePromiseDelegate(
            artifact: artifact,
            fileName: sourceURL.lastPathComponent,
            export: export
        )
        promiseDelegate = delegate
        let provider = NSFilePromiseProvider(
            fileType: artifact.uniformTypeIdentifier,
            delegate: delegate
        )
        let draggingItem = NSDraggingItem(pasteboardWriter: provider)
        let previewSize = bounds.size
        draggingItem.setDraggingFrame(bounds, contents: imageView.image)
        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
        if previewSize.width <= 0 || previewSize.height <= 0 {
            session.animatesToStartingPositionsOnCancelOrFail = false
        }
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        _ = interaction.pointerUp(clickCount: 0)
        suspensionChanged()
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        addItem(title: "保存…", action: #selector(save), enabled: actions.save != nil, to: menu)
        menu.addItem(.separator())
        addItem(title: "文字识别", action: #selector(recognize), enabled: actions.recognize != nil, to: menu)
        if actions.pin != nil { addItem(title: "钉住截图", action: #selector(pin), enabled: true, to: menu) }
        addItem(title: "复制", action: #selector(copyImage), enabled: actions.copy != nil, to: menu)
        menu.addItem(.separator())
        addItem(title: "删除", action: #selector(deleteArtifact), enabled: actions.delete != nil, to: menu)
        return menu
    }

    private func addItem(title: String, action: Selector, enabled: Bool, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = enabled
        menu.addItem(item)
    }

    @objc private func save() { performAsync(actions.save) }
    @objc private func recognize() { actions.recognize?(artifact) }
    @objc private func pin() { perform(actions.pin) }
    @objc private func copyImage() { perform(actions.copy) }
    @objc private func deleteArtifact() { performAsync(actions.delete, closesAfterSuccess: true) }

    private func perform(
        _ action: ((ScreenshotArtifact) throws -> Void)?,
        closesAfterSuccess: Bool = false
    ) {
        guard let action, !isBusy else { return }
        beginAction()
        defer { finishAction() }
        do {
            try action(artifact)
            if closesAfterSuccess { onRequestClose?() }
        } catch {
            showFailure(error) { [weak self] in self?.perform(action, closesAfterSuccess: closesAfterSuccess) }
        }
    }

    private func performAsync(
        _ action: FloatingThumbnailActions.AsyncAction?,
        closesAfterSuccess: Bool = false
    ) {
        guard let action, !isBusy else { return }
        beginAction()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { finishAction() }
            do {
                try await action(artifact)
                if closesAfterSuccess { onRequestClose?() }
            } catch {
                showFailure(error) { [weak self] in self?.performAsync(action, closesAfterSuccess: closesAfterSuccess) }
            }
        }
    }

}

private final class ScreenshotFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate, @unchecked Sendable {
    private final class CompletionBox: @unchecked Sendable {
        let completion: (Error?) -> Void

        init(_ completion: @escaping (Error?) -> Void) {
            self.completion = completion
        }
    }

    private let artifact: ScreenshotArtifact
    private let fileName: String
    private let export: FloatingThumbnailActions.ExportAction
    private let queue = OperationQueue()

    init(
        artifact: ScreenshotArtifact,
        fileName: String,
        export: @escaping FloatingThumbnailActions.ExportAction
    ) {
        self.artifact = artifact
        self.fileName = fileName
        self.export = export
        queue.maxConcurrentOperationCount = 1
        super.init()
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        fileName
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let artifact = artifact
        let destination = url.appendingPathComponent(fileName)
        let export = export
        let completion = CompletionBox(completionHandler)
        Task { [self] in
            _ = self
            do {
                _ = try await export(artifact, destination)
                completion.completion(nil)
            } catch {
                completion.completion(error)
            }
        }
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue {
        queue
    }
}

private struct FloatingThumbnailFailureView: View {
    let message: String
    let theme: ThemeDefinition
    let retry: () -> Void
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("操作未完成").font(.system(size: 13, weight: .semibold)).foregroundStyle(theme.text.primary.color)
            Text(message).font(.system(size: 11)).foregroundStyle(theme.text.secondary.color).lineLimit(3)
            HStack {
                Button("重试", action: retry).foregroundStyle(theme.interactiveAccent.color)
                Spacer()
                Button("关闭", action: close).foregroundStyle(theme.text.secondary.color)
            }.buttonStyle(.plain).font(.system(size: 12, weight: .medium))
        }
        .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.panel.fallback.color)
        .accessibilityIdentifier("screenshot.thumbnail.failure")
    }
}
