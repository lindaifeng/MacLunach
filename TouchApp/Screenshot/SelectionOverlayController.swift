import AppKit
import ImageIO
import ScreenshotFeature
import TouchFeatureAPI

@MainActor
protocol ScreenshotSelectionPresenting: AnyObject, Sendable {
    var presentationError: ScreenshotFeatureError? { get }
    var hasVisiblePanels: Bool { get }
    func configure(configuration: ScreenshotFeatureConfiguration)
    func prepare(from content: ScreenshotSelectionContent) async throws
    func select(from content: ScreenshotSelectionContent) async -> ScreenshotSelectionResult?
    func cancel()
}

extension ScreenshotSelectionPresenting {
    var presentationError: ScreenshotFeatureError? { nil }
    var hasVisiblePanels: Bool { true }
    func configure(configuration: ScreenshotFeatureConfiguration) {}
    func prepare(from content: ScreenshotSelectionContent) async throws {}
}

enum ScreenshotSelectionCompletionAction: Equatable, Sendable {
    case copy
    case save
    case pin
    case recognizeText
    case translate
    case scrollingCapture
    case gifRecording
}

struct ScreenshotSelectionResult: Equatable, Sendable {
    var target: ScreenshotCaptureTarget
    var completionAction: ScreenshotSelectionCompletionAction
    var windowShadow: ScreenshotWindowShadow
    var annotations: [ScreenshotAnnotation] = []
}

@MainActor
final class SelectionOverlayController: ScreenshotSelectionPresenting, SelectionToolbarViewDelegate {
    private enum DragSession {
        case create(anchor: CGPoint)
        case resize(handle: SelectionHandle)
        case move(lastPoint: CGPoint)
        case snapped(anchor: CGPoint, match: WindowSnapMatch)
        case annotationEndpoint(id: UUID, pointIndex: Int)
        case calloutBoxMove(id: UUID, lastPoint: CGPoint)
    }

    private(set) var presentationError: ScreenshotFeatureError?
    private var configuration = ScreenshotFeatureConfiguration()
    private var frozenImages: [UInt32: CGImage] = [:]
    private var preparedContent: ScreenshotSelectionContent?
    private var imagePreparationTask: Task<[UInt32: CGImage], any Error>?
    private var preparationGeneration = 0
    private var interfaceRegionResolvers: [UInt32: InterfaceRegionResolver] = [:]
    private var interfaceRegionTask: Task<[UInt32: InterfaceRegionResolver], Never>?
    private var interfaceRegionGeneration = 0
    private var panels: [SelectionOverlayPanel] = []
    private var views: [UInt32: SelectionOverlayView] = [:]
    private var continuation: CheckedContinuation<ScreenshotSelectionResult?, Never>?
    private var content = ScreenshotSelectionContent(displays: [], windows: [])
    private var resolver = WindowSnapResolver(windows: [])
    private var selection: CGRect?
    private var snappedWindow: WindowSnapMatch?
    private var activeDisplayID: UInt32?
    private var pointer = CGPoint.zero
    private var dragSession: DragSession?
    private var isSpacePressed = false
    private var isSelectionCommitted = false
    /// Tab 循环选中的堆叠窗口；nil 表示未循环（跟随最顶层）。
    private var cycledWindowID: UInt32?
    /// 悬停桌面等非窗口区域时给出的整屏候选是否处于生效状态。
    private var isFullScreenHover = false
    /// 仅用于检测 Option 状态变化并即时刷新悬停选区。
    private var isOptionPressed = false
    /// 吸附候选的稳定器（距离迟滞 + 时间迟滞）。
    private var selectionStabilizer = AdaptiveSelectionStabilizer()
    private var selectedToolbarItem: SelectionToolbarItem?
    private var windowShadowIncluded = true
    private var toolbarStatus = ""
    private var annotationHistory = SelectionAnnotationHistory()
    private var activeAnnotationID: UUID?
    private var pendingCalloutID: UUID?
    private var selectedAnnotationID: UUID?
    private var selectedSticker = SelectionSticker.smile.rawValue
    private var annotationOptions = SelectionAnnotationOptions()
    private let startsWithCommittedSelection: Bool
    private let completionActionOverride: ScreenshotSelectionCompletionAction?
    private let automaticallyCompletesOnMouseUp: Bool
    /// 一次截图请求在触发瞬间冻结的显示器。不能等 ScreenCaptureKit 枚举完成后
    /// 再读取鼠标或 key/main screen，否则应用激活会把外接屏请求误导回主屏。
    private let preferredDisplayID: UInt32?
    private var localKeyMonitor: Any?
    private var sessionObserverTokens: [NSObjectProtocol] = []
    private var workspaceObserverTokens: [NSObjectProtocol] = []
    private var inactiveEscapeHotKey: GlobalHotKeyController?
    private var didObserveActiveApplication = false

    var hasVisiblePanels: Bool {
        panels.contains { $0.isVisible }
    }

    init(
        startsWithCommittedSelection: Bool = false,
        completionActionOverride: ScreenshotSelectionCompletionAction? = nil,
        automaticallyCompletesOnMouseUp: Bool = false,
        preferredDisplayID: UInt32? = nil
    ) {
        self.startsWithCommittedSelection = startsWithCommittedSelection
        self.completionActionOverride = completionActionOverride
        self.automaticallyCompletesOnMouseUp = automaticallyCompletesOnMouseUp
        self.preferredDisplayID = preferredDisplayID
    }

    func configure(configuration: ScreenshotFeatureConfiguration) { self.configuration = configuration }

    func prepare(from content: ScreenshotSelectionContent) async throws {
        imagePreparationTask?.cancel()
        preparationGeneration &+= 1
        let generation = preparationGeneration
        preparedContent = nil
        frozenImages.removeAll()
        let decoder = Task.detached(priority: .userInitiated) {
            try FrozenSelectionImageLoader.load(content)
        }
        imagePreparationTask = decoder
        let images = try await withTaskCancellationHandler {
            try await decoder.value
        } onCancel: { decoder.cancel() }
        try Task.checkCancellation()
        guard generation == preparationGeneration else { throw CancellationError() }
        imagePreparationTask = nil
        frozenImages = images
        preparedContent = content
    }

    func select(from content: ScreenshotSelectionContent) async -> ScreenshotSelectionResult? {
        do {
            if preparedContent != content { try await prepare(from: content) }
            try Task.checkCancellation()
        } catch {
            if !(error is CancellationError) {
                presentationError = (error as? ScreenshotFeatureError) ?? .storageFailed(message: "冻结画面无法读取，请重新截图")
            }
            return nil
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                present(content)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func cancel() {
        preparationGeneration &+= 1
        imagePreparationTask?.cancel()
        imagePreparationTask = nil
        preparedContent = nil
        frozenImages.removeAll()
        finish(with: nil)
    }

    func mouseMoved(on displayID: UInt32, to point: CGPoint) {
        pointer = point
        if selectedToolbarItem == .colorPicker {
            updatePickedColor(on: displayID, at: point, copies: false)
            updateViews()
            return
        }
        if updatePendingCalloutEndpoint(to: point) {
            updateViews()
            return
        }
        // 自动吸附只在框选阶段生效；选区确认后进入标注/编辑阶段，
        // 鼠标移动不再改变选区，便于在框选图上用线条做标记。
        guard AdaptiveSelectionResolver.allowsHoverSelection(
            isSelectionCommitted: isSelectionCommitted,
            isDragging: dragSession != nil,
            hasSnappedWindow: snappedWindow != nil,
            selectionExists: selection != nil,
            isFullScreenHover: isFullScreenHover
        ) else {
            updateViews()
            return
        }
        activeDisplayID = displayID
        let matches = resolver.candidates(at: point)
        if let cycledWindowID,
           let match = matches.first(where: { $0.windowID == cycledWindowID }) {
            selectionStabilizer.reset()
            // Tab 循环选中的堆叠窗口仍覆盖指针：保持选中并随悬停收紧内部区域。
            selection = automaticSelection(at: point, displayID: displayID, window: match)
            snappedWindow = match
        } else if let match = matches.first {
            // 默认吸附窗口级：悬停在大界面块上时由界面区域自动收紧（Option 可强制整窗）。
            cycledWindowID = nil
            isFullScreenHover = false
            let frame = automaticSelection(at: point, displayID: displayID, window: match)
            let isCard = frame != match.frame
            let decision = selectionStabilizer.decide(
                candidate: AdaptiveHoverDecision(
                    frame: frame,
                    windowID: match.windowID,
                    level: isCard ? .card : .window
                ),
                pointer: point,
                prefersCandidate: NSEvent.modifierFlags.contains(.option)
            )
            selection = decision.frame
            snappedWindow = match
        } else {
            // 悬停在桌面等非窗口区域：给出整屏选区；按下即转入手动框选（拖拽优先）。
            selectionStabilizer.reset()
            cycledWindowID = nil
            snappedWindow = nil
            selection = bounds(for: displayID)
            isFullScreenHover = true
        }
        updateViews()
    }

    func mouseDown(on displayID: UInt32, at point: CGPoint) {
        pointer = point
        if selectedToolbarItem == .colorPicker {
            updatePickedColor(on: displayID, at: point, copies: true)
            updateViews()
            return
        }
        activeDisplayID = displayID
        if let selectedAnnotationID,
           let annotation = annotationHistory.annotations.first(where: { $0.id == selectedAnnotationID }),
           let pointIndex = annotation.editablePointIndex(at: point) {
            dragSession = .annotationEndpoint(id: selectedAnnotationID, pointIndex: pointIndex)
            toolbarStatus = annotation.kind == .callout ? "正在调整批注框大小" : "正在调整标注大小"
            updateViews()
            return
        }
        if let selectedAnnotationID,
           let annotation = annotationHistory.annotations.first(where: { $0.id == selectedAnnotationID }),
           annotation.containsCalloutBorder(point) {
            dragSession = .calloutBoxMove(id: selectedAnnotationID, lastPoint: point)
            toolbarStatus = "正在移动批注框"
            updateViews()
            return
        }
        if beginEditingSelectedCallout(on: displayID, at: point) {
            updateViews()
            return
        }
        if beginAnnotation(on: displayID, at: point) {
            updateViews()
            return
        }
        if isSelectionCommitted,
           selection?.contains(point) == true,
           selectedToolbarItem != nil {
            toolbarStatus = "该工具暂未完成，选区保持不变"
            updateViews()
            return
        }
        if !isSelectionCommitted, isFullScreenHover {
            // 悬停桌面给出的整屏候选：按下即转入手动框选，拖拽优先；
            // 未拖动松开后，下一次鼠标移动会重新给出整屏候选。
            selection = SelectionGeometry.dragRect(from: point, to: point, in: bounds(for: displayID))
            snappedWindow = nil
            dragSession = .create(anchor: point)
            updateViews()
            return
        }
        isSelectionCommitted = false
        toolbarStatus = ""
        if let match = snappedWindow {
            dragSession = .snapped(anchor: point, match: match)
            return
        }
        if isSpacePressed, selection != nil {
            dragSession = .move(lastPoint: point)
        } else if let selection,
           let handle = SelectionGeometry.handle(at: point, in: selection) {
            dragSession = .resize(handle: handle)
        } else if let selection, selectedToolbarItem == nil, SelectionGeometry.isPointOnBorder(point, of: selection) {
            dragSession = .move(lastPoint: point)
        } else if let selection, selection.contains(point) {
            // 点击在选区内部非边框区域：保留选区，不清除重拉，保护框内编辑逻辑
            dragSession = nil
        } else {
            selection = SelectionGeometry.dragRect(
                from: point,
                to: point,
                in: bounds(for: displayID)
            )
            snappedWindow = nil
            dragSession = .create(anchor: point)
        }
        updateViews()
    }

    func mouseDragged(on displayID: UInt32, to point: CGPoint) {
        pointer = point
        if updateActiveAnnotation(to: point) {
            updateViews()
            return
        }
        guard let session = dragSession else { return }

        if isSpacePressed, selection != nil {
            switch session {
            case .move:
                break
            default:
                dragSession = .move(lastPoint: point)
                updateViews()
                return
            }
        }

        let displayBounds = bounds(for: activeDisplayID ?? displayID)
        switch session {
        case let .create(anchor):
            selection = SelectionGeometry.dragRect(from: anchor, to: point, in: displayBounds)
        case let .resize(handle):
            if let selection {
                self.selection = SelectionGeometry.resize(
                    selection,
                    handle: handle,
                    to: point,
                    in: displayBounds
                )
            }
        case let .move(lastPoint):
            if let selection {
                self.selection = SelectionGeometry.move(
                    selection,
                    by: CGVector(dx: point.x - lastPoint.x, dy: point.y - lastPoint.y),
                    in: displayBounds
                )
                dragSession = .move(lastPoint: point)
            }
        case let .snapped(anchor, match):
            if resolver.shouldReleaseSnap(from: anchor, to: point) {
                snappedWindow = nil
                selection = SelectionGeometry.dragRect(
                    from: anchor,
                    to: point,
                    in: displayBounds
                )
                dragSession = .create(anchor: anchor)
            } else {
                selection = automaticSelection(at: point, displayID: displayID, window: match)
            }
        case let .annotationEndpoint(id, pointIndex):
            if let selection {
                let clipped = CGPoint(
                    x: min(max(point.x, selection.minX), selection.maxX),
                    y: min(max(point.y, selection.minY), selection.maxY)
                )
                _ = annotationHistory.update(id: id) { annotation in
                    guard annotation.points.indices.contains(pointIndex) else { return }
                    annotation.points[pointIndex] = clipped
                    if annotation.kind == .sticker, let center = annotation.points.first {
                        let halfExtent = max(abs(clipped.x - center.x), abs(clipped.y - center.y))
                        annotation.sticker?.size = Double(min(160, max(14, halfExtent * 2)))
                    }
                }
            }
        case let .calloutBoxMove(id, lastPoint):
            if let selection {
                _ = annotationHistory.update(id: id) { annotation in
                    guard annotation.points.count >= 4 else { return }
                    let box = CGRect(
                        x: min(annotation.points[2].x, annotation.points[3].x),
                        y: min(annotation.points[2].y, annotation.points[3].y),
                        width: abs(annotation.points[3].x - annotation.points[2].x),
                        height: abs(annotation.points[3].y - annotation.points[2].y)
                    )
                    let requested = CGVector(dx: point.x - lastPoint.x, dy: point.y - lastPoint.y)
                    let dx = min(max(requested.dx, selection.minX - box.minX), selection.maxX - box.maxX)
                    let dy = min(max(requested.dy, selection.minY - box.minY), selection.maxY - box.maxY)
                    for index in 1...3 {
                        annotation.points[index].x += dx
                        annotation.points[index].y += dy
                    }
                }
                dragSession = .calloutBoxMove(id: id, lastPoint: point)
            }
        }
        updateViews()
    }

    func mouseUp() {
        if finishActiveAnnotation() {
            updateViews()
            return
        }
        if case .annotationEndpoint = dragSession {
            dragSession = nil
            isSelectionCommitted = true
            toolbarStatus = "标注大小与位置已更新"
            updateViews()
            return
        }
        if case .calloutBoxMove = dragSession {
            dragSession = nil
            isSelectionCommitted = true
            toolbarStatus = "批注框位置已更新"
            updateViews()
            return
        }
        let completedSelectionDrag = dragSession.map { session in
            switch session {
            case .create, .resize, .move, .snapped:
                true
            case .annotationEndpoint, .calloutBoxMove:
                false
            }
        } ?? false
        dragSession = nil
        isSelectionCommitted = selection.map { $0.width > 0 && $0.height > 0 } ?? false
        if automaticallyCompletesOnMouseUp, completedSelectionDrag, isSelectionCommitted {
            completeSelection()
            return
        }
        updateViews()
    }

    func rightMouseDown(on displayID: UInt32, at point: CGPoint) {
        if let editingView = views.values.first(where: \.isEditingInlineText) {
            editingView.cancelInlineTextEditing()
            return
        }
        if let activeAnnotationID {
            annotationHistory.remove(id: activeAnnotationID)
            self.activeAnnotationID = nil
            dragSession = nil
            updateViews()
            return
        }
        if pendingCalloutID != nil {
            discardPendingCallout()
            updateViews()
            return
        }
        if isSelectionCommitted {
            isSelectionCommitted = false
            selection = nil
            snappedWindow = nil
            isFullScreenHover = false
            selectedToolbarItem = nil
            selectedAnnotationID = nil
            annotationHistory.reset()
            toolbarStatus = ""
            mouseMoved(on: displayID, to: point)
        } else {
            cancel()
        }
    }

    func keyDown(_ event: NSEvent) {
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "z" {
            if event.modifierFlags.contains(.shift) {
                redoAnnotation()
            } else {
                undoAnnotation()
            }
            return
        }
        switch event.keyCode {
        case 53:
            cancel()
        case 36, 52, 76:
            completeSelection()
        case 49:
            isSpacePressed = true
        case 48:
            // Tab 在指针处的堆叠窗口间循环切换。
            cycleStackedWindows()
        case 123:
            nudge(.left, accelerated: event.modifierFlags.contains(.shift))
        case 124:
            nudge(.right, accelerated: event.modifierFlags.contains(.shift))
        case 125:
            nudge(.down, accelerated: event.modifierFlags.contains(.shift))
        case 126:
            nudge(.up, accelerated: event.modifierFlags.contains(.shift))
        default:
            if let item = toolbarItem(for: event) {
                selectionToolbarItemChosen(item)
            }
        }
    }

    func keyUp(_ event: NSEvent) {
        if event.keyCode == 49 { isSpacePressed = false }
    }

    /// Option 按下/松开时立即刷新悬停选区：按住强制整窗，松开恢复界面区域收紧，
    /// 不必等待下一次鼠标移动。
    func flagsChanged(_ event: NSEvent) {
        let pressed = event.modifierFlags.contains(.option)
        guard pressed != isOptionPressed else { return }
        isOptionPressed = pressed
        guard dragSession == nil,
              let displayID = activeDisplayID else { return }
        mouseMoved(on: displayID, to: pointer)
    }

    private func rebuildWindowResolver(shadow: ScreenshotWindowShadow) {
        resolver = WindowSnapResolver(windows: content.windows.map { window in
            var window = window
            if let rect = content.windowSelectionRect(id: window.id, shadow: shadow) { window.frame = rect }
            return window
        })
        if let match = snappedWindow, let rect = content.windowSelectionRect(id: match.windowID, shadow: shadow) {
            let frame = CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
            let updatedMatch = WindowSnapMatch(windowID: match.windowID, frame: frame, title: match.title)
            snappedWindow = updatedMatch
            selection = automaticSelection(at: pointer, displayID: activeDisplayID, window: updatedMatch)
        }
    }

    private func automaticSelection(
        at point: CGPoint,
        displayID: UInt32?,
        window match: WindowSnapMatch
    ) -> CGRect {
        guard let displayID,
              let window = content.windows.first(where: { $0.id == match.windowID }) else {
            return match.frame
        }
        // Option 按住时强制整窗：忽略界面区域收紧，便于一次取到完整窗口。
        let interfaceRegion: CGRect?
        if NSEvent.modifierFlags.contains(.option) {
            interfaceRegion = nil
        } else {
            interfaceRegion = interfaceRegionResolvers[displayID]?.region(at: point)
        }
        return AdaptiveSelectionResolver.selection(
            at: point,
            window: window,
            presentedWindowFrame: match.frame,
            interfaceRegion: interfaceRegion
        ).frame
    }

    /// Tab 在指针处的堆叠窗口间循环：默认吸附最顶层，每按一次切到下一层窗口。
    private func cycleStackedWindows() {
        guard AdaptiveSelectionResolver.allowsHoverSelection(
            isSelectionCommitted: isSelectionCommitted,
            isDragging: dragSession != nil,
            hasSnappedWindow: snappedWindow != nil,
            selectionExists: selection != nil,
            isFullScreenHover: isFullScreenHover
        ), let displayID = activeDisplayID else { return }
        let matches = resolver.candidates(at: pointer)
        guard matches.count > 1 else { return }
        let currentIndex = cycledWindowID.flatMap { id in
            matches.firstIndex(where: { $0.windowID == id })
        } ?? 0
        let nextIndex = (currentIndex + 1) % matches.count
        let match = matches[nextIndex]
        selectionStabilizer.reset()
        cycledWindowID = match.windowID
        isFullScreenHover = false
        selection = automaticSelection(at: pointer, displayID: displayID, window: match)
        snappedWindow = match
        toolbarStatus = "Tab 切换堆叠窗口 \(nextIndex + 1)/\(matches.count)，Enter 确认"
        updateViews()
    }

    private func prepareInterfaceRegions() {
        interfaceRegionTask?.cancel()
        interfaceRegionResolvers.removeAll()
        interfaceRegionGeneration += 1
        let generation = interfaceRegionGeneration
        let images = content.displays.compactMap { display -> (UInt32, CGImage)? in
            guard let image = frozenImages[display.id] else { return nil }
            return (display.id, image)
        }
        guard !images.isEmpty else { return }
        // 窗口几何作为识别的硬边界：相邻窗口与桌面的背景色往往只差几个灰阶，
        // 纯靠颜色会把它们并成一个跨窗口的大区域，吸附结果就会与指针无关。
        let windowFrames = content.windows.compactMap { window -> CGRect? in
            guard window.isOnScreen else { return nil }
            return CGRect(
                x: window.frame.x,
                y: window.frame.y,
                width: window.frame.width,
                height: window.frame.height
            )
        }
        let task = Task.detached(priority: .utility) { [content] in
            var result: [UInt32: InterfaceRegionResolver] = [:]
            for (displayID, image) in images {
                guard !Task.isCancelled else { return result }
                guard let display = content.displays.first(where: { $0.id == displayID }),
                      let resolver = InterfaceRegionResolver(
                          image: image,
                          display: display,
                          windowFrames: windowFrames
                      ) else { continue }
                result[displayID] = resolver
            }
            return result
        }
        interfaceRegionTask = task
        Task { @MainActor [weak self] in
            guard let self else { return }
            let resolvers = await task.value
            guard !task.isCancelled, self.interfaceRegionGeneration == generation else { return }
            self.interfaceRegionResolvers = resolvers
            self.interfaceRegionTask = nil
            guard self.dragSession == nil, self.snappedWindow != nil,
                  let displayID = self.activeDisplayID else { return }
            // 异步识别完成后只更新自动选框，不改动手动拖拽或正在标注的选区。
            self.mouseMoved(on: displayID, to: self.pointer)
        }
    }

    private func present(_ content: ScreenshotSelectionContent) {
        closePanels()
        self.content = content
        presentationError = nil
        interfaceRegionResolvers.removeAll()
        prepareInterfaceRegions()
        rebuildWindowResolver(shadow: .included)
        selection = nil
        snappedWindow = nil
        activeDisplayID = nil
        dragSession = nil
        isSpacePressed = false
        isSelectionCommitted = false
        // 每次重新进入截图都要清空上一轮的吸附稳定状态与堆叠/整屏残留，
        // 否则第一次悬停会沿用上一张图的选框，表现为「粘滞」和「吸到别处」。
        selectionStabilizer.reset()
        cycledWindowID = nil
        isFullScreenHover = false
        isOptionPressed = false
        selectedToolbarItem = nil
        windowShadowIncluded = true
        toolbarStatus = ""
        annotationHistory.reset()
        activeAnnotationID = nil
        pendingCalloutID = nil
        selectedAnnotationID = nil

        // 应用被隐藏时窗口不会被绘制：先把应用恢复可见，遮罩才会真正出现在屏幕上。
        if NSApp.isHidden {
            NSApp.unhide(nil)
        }
        for display in content.displays {
            guard let screen = screen(for: display.id) else { continue }
            let panel = SelectionOverlayPanel(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            panel.setFrame(screen.frame, display: true)
            let view = SelectionOverlayView(display: display, controller: self, frozenImage: frozenImages[display.id], configuration: configuration)
            panel.contentView = view
            panel.identifier = NSUserInterfaceItemIdentifier("screenshot.selection.overlay")
            panel.title = "screenshot.selection.overlay"
            panel.setAccessibilityIdentifier("screenshot.selection.overlay")
            panel.setAccessibilityLabel("截图区域选择")
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            // NSPanel 默认 hidesOnDeactivate 为 true：后台协作激活稍有延迟或外部切换
            // 就会把遮罩静默隐藏，但 continuation 仍在挂起，导致后续快捷键永久落入 busy。
            panel.hidesOnDeactivate = false
            panel.isMovableByWindowBackground = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panels.append(panel)
            views[display.id] = view
            panel.orderFrontRegardless()
        }

        guard !panels.isEmpty else {
            finish(with: nil)
            return
        }

        // 截图快捷键来自后台时，必须等遮罩窗口全部就绪后再激活应用。
        // 若在此之前激活，WindowServer 可能短暂恢复刚隐藏的启动器表面。
        // 隐藏态也要走这条路径：只判 isActive 会漏掉「已隐藏但 isActive 仍为真」的
        // 组合，导致遮罩排在前面却不绘制，直到用户点 Dock 图标才出现。
        if CapturePresentationPolicy.needsActivation(
            isApplicationActive: NSApp.isActive,
            isApplicationHidden: NSApp.isHidden
        ) {
            activateApplicationForFeaturePanel()
            // 激活后重新排前一次，彻底排除「隐藏期间排前无效」的情况。
            for panel in panels {
                panel.orderFrontRegardless()
            }
        }
        didObserveActiveApplication = NSApp.isActive && !NSApp.isHidden

        let targetDisplayID = preferredDisplayID ?? TouchScreenPlacement.activeDisplayID
        let preferredID = Self.preferredDisplayID(
            in: content,
            mouseDisplayID: targetDisplayID
        )
            ?? content.displays.first(where: { $0.id == targetDisplayID })?.id
            ?? content.displays.first(where: { $0.id == CGMainDisplayID() })?.id
            ?? content.displays.first?.id
        if let preferredID, let view = views[preferredID], let panel = view.window {
            activeDisplayID = preferredID
            if startsWithCommittedSelection {
                let displayBounds = bounds(for: preferredID)
                selection = CGRect(
                    x: displayBounds.minX + displayBounds.width * 0.18,
                    y: displayBounds.minY + displayBounds.height * 0.2,
                    width: displayBounds.width * 0.56,
                    height: displayBounds.height * 0.46
                )
                pointer = CGPoint(x: selection?.maxX ?? 0, y: selection?.maxY ?? 0)
                isSelectionCommitted = true
                updateViews()
            }
            panel.makeFirstResponder(view)
            panel.makeKey()
        }
        installSessionMonitors()
    }

    static func preferredDisplayID(
        in content: ScreenshotSelectionContent,
        mouseDisplayID: UInt32?
    ) -> UInt32? {
        guard let mouseDisplayID else { return nil }
        return content.displays.first(where: { $0.id == mouseDisplayID })?.id
    }

    private func completeSelection(action: ScreenshotSelectionCompletionAction = .copy) {
        commitInlineTextEditing()
        discardPendingCallout()
        guard let selection, selection.width > 0, selection.height > 0,
              let displayID = activeDisplayID,
              let target = AdaptiveSelectionResolver.captureTarget(
                  selection: selection,
                  displayID: displayID,
                  displayBounds: bounds(for: displayID),
                  window: snappedWindow
              ) else { return }
        finish(with: ScreenshotSelectionResult(
            target: target,
            completionAction: completionActionOverride ?? action,
            windowShadow: windowShadowIncluded ? .included : .excluded,
            annotations: annotationHistory.annotations.map { $0.captureAnnotation(relativeTo: selection) }
        ))
    }

    private func nudge(_ direction: SelectionNudgeDirection, accelerated: Bool) {
        guard let selection, let displayID = activeDisplayID else { return }
        snappedWindow = nil
        isFullScreenHover = false
        isSelectionCommitted = true
        self.selection = SelectionGeometry.nudge(
            selection,
            direction: direction,
            accelerated: accelerated,
            in: bounds(for: displayID)
        )
        updateViews()
    }

    private func finish(with result: ScreenshotSelectionResult?) {
        guard let continuation else {
            closePanels()
            return
        }
        self.continuation = nil
        closePanels()
        preparedContent = nil
        frozenImages.removeAll()
        continuation.resume(returning: result)
    }

    private func closePanels() {
        removeSessionMonitors()
        interfaceRegionTask?.cancel()
        interfaceRegionTask = nil
        interfaceRegionGeneration += 1
        for view in views.values { view.prepareForClose() }
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
        views.removeAll()
    }

    private static var isRunningUnderTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    private static var shouldIgnoreExternalDeactivationForTesting: Bool {
        isRunningUnderTests
            || CommandLine.arguments.contains("--screenshot-selection-fixture")
    }

    private func handleEscapeKey() {
        if let editingView = views.values.first(where: \.isEditingInlineText) {
            editingView.cancelInlineTextEditing()
            return
        }
        cancel()
    }

    private func installSessionMonitors() {
        removeSessionMonitors()
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if event.keyCode == 53 {
                self.handleEscapeKey()
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 52 || event.keyCode == 76,
               !self.views.values.contains(where: \.isEditingInlineText),
               !(NSApp.keyWindow?.firstResponder is SelectionOverlayView) {
                self.completeSelection()
                return nil
            }
            return event
        }

        if !NSApp.isActive, !Self.isRunningUnderTests {
            let escapeHotKey = GlobalHotKeyController(identifier: 9_901)
            try? escapeHotKey.start(shortcut: .init(modifiers: [], key: "escape")) { [weak self] _ in
                self?.handleEscapeKey()
            }
            inactiveEscapeHotKey = escapeHotKey
        }

        let center = NotificationCenter.default
        sessionObserverTokens.append(center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.didObserveActiveApplication = true
                self.inactiveEscapeHotKey?.stop()
                self.inactiveEscapeHotKey = nil
                for panel in self.panels {
                    panel.orderFrontRegardless()
                }
                if let id = self.activeDisplayID,
                   let view = self.views[id],
                   let panel = view.window {
                    if !view.containsCurrentFirstResponder {
                        panel.makeFirstResponder(view)
                    }
                    panel.makeKey()
                }
            }
        })
        sessionObserverTokens.append(center.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancel() }
        })

        guard !Self.shouldIgnoreExternalDeactivationForTesting else { return }
        sessionObserverTokens.append(center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.didObserveActiveApplication else { return }
                self.cancel()
            }
        })

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let myPID = ProcessInfo.processInfo.processIdentifier
        workspaceObserverTokens.append(workspaceCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated {
                if let activatedPID, activatedPID != myPID {
                    self?.cancel()
                }
            }
        })
        for name in [
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification
        ] {
            workspaceObserverTokens.append(workspaceCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancel() }
            })
        }
    }

    private func removeSessionMonitors() {
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        inactiveEscapeHotKey?.stop()
        inactiveEscapeHotKey = nil
        for token in sessionObserverTokens {
            NotificationCenter.default.removeObserver(token)
        }
        sessionObserverTokens.removeAll()
        for token in workspaceObserverTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        workspaceObserverTokens.removeAll()
    }

    private func updateViews() {
        for (displayID, view) in views {
            let isActive = displayID == activeDisplayID
            view.update(
                selection: selection,
                pointer: pointer,
                scaleFactor: scaleFactor(for: displayID),
                showsLabel: isActive,
                showsToolbar: isActive && isSelectionCommitted && dragSession == nil,
                selectedToolbarItem: selectedToolbarItem,
                windowShadowIncluded: windowShadowIncluded,
                showsWindowShadow: snappedWindow != nil,
                toolbarStatus: toolbarStatus,
                annotationOptions: annotationOptions,
                annotations: annotationHistory.annotations,
                selectedAnnotationID: selectedAnnotationID
            )
            if isActive, !view.containsCurrentFirstResponder {
                view.window?.makeFirstResponder(view)
                view.window?.makeKey()
            }
        }
    }

    private func bounds(for displayID: UInt32) -> CGRect {
        guard let display = content.displays.first(where: { $0.id == displayID }) else { return .zero }
        return CGRect(
            x: display.frame.x,
            y: display.frame.y,
            width: display.frame.width,
            height: display.frame.height
        )
    }

    private func scaleFactor(for displayID: UInt32) -> CGFloat {
        CGFloat(content.displays.first(where: { $0.id == displayID })?.scaleFactor ?? 1)
    }

    private func screen(for displayID: UInt32) -> NSScreen? {
        if let matched = NSScreen.screens.first(where: { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                    as? NSNumber else { return false }
            return number.uint32Value == displayID
        }) {
            return matched
        }
        return TouchScreenPlacement.screen(displayID: displayID)
    }

    func selectionToolbar(_ toolbar: SelectionToolbarView, didChoose item: SelectionToolbarItem) {
        selectionToolbarItemChosen(item)
    }

    func selectionToolbar(_ toolbar: SelectionToolbarView, didChooseSticker value: String) {
        guard isSelectionCommitted else { return }
        commitInlineTextEditing()
        selectedSticker = value
        selectedToolbarItem = .sticker
        toolbarStatus = "已选择贴纸 \(value)，请在选区内点击"
        updateViews()
    }

    func selectionToolbar(_ toolbar: SelectionToolbarView, didChooseWatermark value: String) {
        guard isSelectionCommitted, let selection else { return }
        commitInlineTextEditing()
        annotationHistory.removeAll(where: { $0.kind == .watermark })
        annotationHistory.add(.init(
            kind: .watermark,
            points: [selection.origin, CGPoint(x: selection.maxX, y: selection.maxY)],
            style: .init(color: .red, lineWidth: 1),
            watermark: .init(
                value: value,
                fontSize: 16,
                opacity: 0.22,
                angleDegrees: -24,
                spacing: 72
            )
        ))
        selectedToolbarItem = nil
        toolbarStatus = "已添加“\(value)”水印，可用 Command+Z 撤销"
        updateViews()
    }

    func selectionToolbar(
        _ toolbar: SelectionToolbarView,
        didChooseBeautify preset: SelectionBeautifyPreset
    ) {
        guard isSelectionCommitted, let selection else { return }
        commitInlineTextEditing()
        annotationHistory.add(.init(
            kind: .beautify,
            points: [selection.origin, CGPoint(x: selection.maxX, y: selection.maxY)],
            style: .init(color: .red, lineWidth: 1),
            beautify: preset.style
        ))
        selectedToolbarItem = nil
        toolbarStatus = "已应用“\(preset.title)”美化，可用 Command+Z 撤销"
        updateViews()
    }

    func selectionToolbar(
        _ toolbar: SelectionToolbarView,
        setWindowShadowIncluded included: Bool
    ) {
        windowShadowIncluded = included
        rebuildWindowResolver(shadow: included ? .included : .excluded)
        toolbarStatus = included ? "已保留窗口阴影" : "已去除窗口阴影"
        updateViews()
    }

    func selectionToolbar(
        _ toolbar: SelectionToolbarView,
        didChange options: SelectionAnnotationOptions
    ) {
        annotationOptions = options
        for view in views.values {
            view.updateInlineTextStyle(fontSize: options.fontSize, color: options.color)
        }
        let editableIDs = Set([selectedAnnotationID, activeAnnotationID].compactMap { $0 })
        for editableID in editableIDs {
            _ = annotationHistory.update(id: editableID) { annotation in
                annotation.style.color = options.color
                switch annotation.kind {
                case .text, .note:
                    annotation.text?.fontSize = options.fontSize
                case .numberedMarker:
                    annotation.text?.fontSize = 14
                case .sticker:
                    annotation.sticker?.size = options.fontSize
                    if annotation.points.count >= 2, let center = annotation.points.first {
                        let half = CGFloat(options.fontSize) / 2
                        annotation.points[1] = CGPoint(x: center.x + half, y: center.y + half)
                    }
                case .callout:
                    annotation.style.color = .red
                    annotation.text?.fontSize = options.fontSize
                case .highlighter:
                    annotation.style.lineWidth = max(9, options.lineWidth)
                case .mosaic:
                    annotation.style.lineWidth = options.lineWidth * 3
                    annotation.mosaic?.blockSize = max(4, options.lineWidth * 2)
                default:
                    annotation.style.lineWidth = options.lineWidth
                }
                if annotation.kind == .callout,
                   let selection,
                   let rect = annotation.calloutBoxRect,
                   let text = annotation.text {
                    let size = SelectionCalloutLayout.size(
                        text: text.value,
                        fontSize: text.fontSize,
                        maximumSize: selection.size
                    )
                    let origin = CGPoint(
                        x: min(max(selection.minX, rect.minX), selection.maxX - size.width),
                        y: min(max(selection.minY, rect.minY), selection.maxY - size.height)
                    )
                    annotation.points[2] = origin
                    annotation.points[3] = CGPoint(x: origin.x + size.width, y: origin.y + size.height)
                }
            }
        }
        toolbarStatus = "标注样式已更新"
        updateViews()
    }

    private func selectionToolbarItemChosen(_ item: SelectionToolbarItem) {
        guard isSelectionCommitted else { return }
        if item != .cancel { commitInlineTextEditing() }
        if item != .callout { discardPendingCallout() }
        switch item {
        case .colorPicker:
            selectedToolbarItem = item
            toolbarStatus = "移动查看 RGB / HEX，点击复制 RGB，Option+点击复制 HEX"
            updateViews()
        case .cancel:
            cancel()
        case .copy, .save, .pin, .recognizeText, .translate, .scrollingCapture, .gifRecording:
            if let action = item.selectionCompletionAction {
                completeSelection(action: action)
            }
        default:
            if item.isImplementedAnnotationTool {
                selectedToolbarItem = item
                if item == .numberedMarker {
                    toolbarStatus = "已选择“数字点”，请在选区内点击"
                } else if item == .callout {
                    toolbarStatus = "已选择“批注”，请点击定位点"
                } else if item == .text || item == .note {
                    toolbarStatus = "已选择“\(item.title)”，请在选区内点击并输入"
                } else {
                    toolbarStatus = "已选择“\(item.title)”，请在选区内拖动"
                }
            } else {
                selectedToolbarItem = item
                toolbarStatus = "“\(item.title)”正在接入"
            }
            updateViews()
        }
    }

    private func updatePickedColor(on displayID: UInt32, at point: CGPoint, copies: Bool) {
        guard let selection, selection.contains(point),
              let display = content.displays.first(where: { $0.id == displayID }),
              let image = frozenImages[displayID],
              let color = FrozenScreenshotPixelSampler.color(image: image, display: display, point: point) else {
            toolbarStatus = "请在选区内取色"
            return
        }
        toolbarStatus = "\(color.rgbString)  \(color.hexString)"
        if copies {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let copiesHEX = NSApp.currentEvent?.modifierFlags.contains(.option) == true
            let succeeded = pasteboard.setString(copiesHEX ? color.hexString : color.rgbString, forType: .string)
            toolbarStatus += succeeded ? " · 已复制" : " · 复制失败，请重试"
        }
    }

    private func beginAnnotation(on displayID: UInt32, at point: CGPoint) -> Bool {
        guard isSelectionCommitted,
              let selection,
              selection.contains(point),
              let item = selectedToolbarItem else { return false }

        if item == .callout {
            if let pendingCalloutID {
                _ = annotationHistory.update(id: pendingCalloutID) { annotation in
                    guard annotation.points.count >= 2 else { return }
                    annotation.points[1] = point
                }
                self.pendingCalloutID = nil
                selectedAnnotationID = pendingCalloutID
                guard views[displayID]?.beginTextEditing(
                    at: point,
                    kind: .callout,
                    fontSize: annotationOptions.fontSize,
                    color: .red,
                    completion: { [weak self] value, frame in
                        self?.finishCalloutAnnotation(
                            id: pendingCalloutID,
                            value: value,
                            frame: frame
                        )
                    }
                ) == true else {
                    annotationHistory.remove(id: pendingCalloutID)
                    selectedAnnotationID = nil
                    return false
                }
                toolbarStatus = "正在输入批注，Command+Return 完成"
                return true
            }

            let id = UUID()
            annotationHistory.add(.init(
                id: id,
                kind: .callout,
                points: [point, point],
                style: .init(color: .red, lineWidth: annotationOptions.lineWidth),
                text: .init(value: "", fontSize: annotationOptions.fontSize)
            ))
            pendingCalloutID = id
            selectedAnnotationID = id
            toolbarStatus = "已放置定位点，移动鼠标后再次点击放置批注框"
            return true
        }

        if item == .numberedMarker {
            let id = UUID()
            let number = annotationHistory.annotations.filter { $0.kind == .numberedMarker }.count + 1
            annotationHistory.add(.init(
                id: id,
                kind: .numberedMarker,
                points: [point],
                style: .init(color: annotationOptions.color, lineWidth: annotationOptions.lineWidth),
                text: .init(value: String(number), fontSize: 14)
            ))
            selectedAnnotationID = id
            toolbarStatus = "已添加数字点 \(number)"
            return true
        }


        if item == .sticker {
            annotationHistory.add(.init(
                kind: .sticker,
                points: [
                    point,
                    CGPoint(
                        x: point.x + CGFloat(max(14, annotationOptions.fontSize)) / 2,
                        y: point.y + CGFloat(max(14, annotationOptions.fontSize)) / 2
                    )
                ],
                style: .init(color: .red, lineWidth: 1),
                sticker: .init(value: selectedSticker, size: max(14, annotationOptions.fontSize))
            ))
            toolbarStatus = "已添加贴纸 \(selectedSticker)"
            return true
        }

        if item == .text || item == .note {
            let kind: ScreenshotAnnotationKind = item == .note ? .note : .text
            guard views[displayID]?.beginTextEditing(
                at: point,
                kind: kind,
                fontSize: annotationOptions.fontSize,
                color: annotationOptions.color,
                completion: { [weak self] value, frame in
                    self?.finishTextAnnotation(kind: kind, value: value, frame: frame)
                }
            ) == true else { return false }
            toolbarStatus = kind == .note
                ? "正在输入备注，Command+Return 完成"
                : "正在输入文本，Return 完成"
            return true
        }

        guard let kind = item.drawableAnnotationKind else { return false }
        let style: ScreenshotAnnotationStyle
        switch kind {
        case .highlighter:
            style = .init(color: annotationOptions.color, lineWidth: max(9, annotationOptions.lineWidth))
        case .mosaic:
            style = .init(color: annotationOptions.color, lineWidth: annotationOptions.lineWidth * 3)
        default:
            style = .init(color: annotationOptions.color, lineWidth: annotationOptions.lineWidth)
        }
        let id = UUID()
        let points = kind == .freehand || kind == .highlighter || kind == .mosaic
            ? [point]
            : [point, point]
        annotationHistory.add(.init(
            id: id,
            kind: kind,
            points: points,
            style: style,
            mosaic: kind == .mosaic ? .init(blockSize: 9) : nil
        ))
        activeAnnotationID = id
        selectedAnnotationID = nil
        toolbarStatus = "正在绘制“\(item.title)”"
        return true
    }

    private func beginEditingSelectedCallout(on displayID: UInt32, at point: CGPoint) -> Bool {
        guard let selectedAnnotationID,
              let annotation = annotationHistory.annotations.first(where: {
                  $0.id == selectedAnnotationID
              }),
              annotation.containsCalloutContent(point),
              let frame = annotation.calloutBoxRect,
              let text = annotation.text else { return false }
        guard views[displayID]?.beginTextEditing(
            at: point,
            kind: .callout,
            fontSize: text.fontSize,
            color: .red,
            initialValue: text.value,
            initialFrame: frame,
            completion: { [weak self] value, updatedFrame in
                self?.finishCalloutAnnotation(
                    id: selectedAnnotationID,
                    value: value,
                    frame: updatedFrame
                )
            }
        ) == true else { return false }
        toolbarStatus = "正在编辑批注，Command+Return 完成"
        return true
    }

    private func finishTextAnnotation(
        kind: ScreenshotAnnotationKind,
        value: String?,
        frame: CGRect
    ) {
        guard let value else {
            toolbarStatus = "已取消输入"
            updateViews()
            return
        }
        let points: [CGPoint] = kind == .note
            ? [frame.origin, CGPoint(x: frame.maxX, y: frame.maxY)]
            : [frame.origin]
        let id = UUID()
        annotationHistory.add(.init(
            id: id,
            kind: kind,
            points: points,
            style: .init(color: annotationOptions.color, lineWidth: annotationOptions.lineWidth),
            text: .init(value: value, fontSize: kind == .note ? 14 : annotationOptions.fontSize)
        ))
        selectedAnnotationID = id
        toolbarStatus = kind == .note ? "已添加备注" : "已添加文本"
        updateViews()
    }

    private func finishCalloutAnnotation(id: UUID, value: String?, frame: CGRect) {
        guard let value else {
            annotationHistory.remove(id: id)
            selectedAnnotationID = nil
            toolbarStatus = "已取消批注"
            updateViews()
            return
        }
        _ = annotationHistory.update(id: id) { annotation in
            let anchor = annotation.points.first ?? frame.origin
            let connector = annotation.points.dropFirst().first ?? frame.origin
            let fontSize = annotation.text?.fontSize ?? annotationOptions.fontSize
            annotation.points = [
                anchor,
                connector,
                frame.origin,
                CGPoint(x: frame.maxX, y: frame.maxY)
            ]
            annotation.text = .init(value: value, fontSize: fontSize)
            annotation.style.color = .red
        }
        selectedAnnotationID = id
        toolbarStatus = "已添加批注"
        updateViews()
    }

    private func commitInlineTextEditing() {
        for view in views.values { view.commitInlineTextEditing() }
    }

    private func updatePendingCalloutEndpoint(to point: CGPoint) -> Bool {
        guard let pendingCalloutID, let selection else { return false }
        let clipped = CGPoint(
            x: min(max(point.x, selection.minX), selection.maxX),
            y: min(max(point.y, selection.minY), selection.maxY)
        )
        return annotationHistory.update(id: pendingCalloutID) { annotation in
            guard annotation.points.count >= 2 else { return }
            annotation.points[1] = clipped
        }
    }

    private func discardPendingCallout() {
        guard let pendingCalloutID else { return }
        annotationHistory.remove(id: pendingCalloutID)
        if selectedAnnotationID == pendingCalloutID { selectedAnnotationID = nil }
        self.pendingCalloutID = nil
    }

    private func updateActiveAnnotation(to point: CGPoint) -> Bool {
        guard let activeAnnotationID,
              let selection,
              annotationHistory.annotations.contains(where: { $0.id == activeAnnotationID }) else {
            return false
        }
        let clipped = CGPoint(
            x: min(max(point.x, selection.minX), selection.maxX),
            y: min(max(point.y, selection.minY), selection.maxY)
        )
        return annotationHistory.update(id: activeAnnotationID) { annotation in
            switch annotation.kind {
            case .freehand, .highlighter, .mosaic:
                if let last = annotation.points.last,
                   hypot(last.x - clipped.x, last.y - clipped.y) >= 0.75 {
                    annotation.points.append(clipped)
                }
            default:
                if annotation.points.count == 1 {
                    annotation.points.append(clipped)
                } else {
                    annotation.points[annotation.points.count - 1] = clipped
                }
            }
        }
    }

    private func finishActiveAnnotation() -> Bool {
        guard let activeAnnotationID,
              let annotation = annotationHistory.annotations.first(where: { $0.id == activeAnnotationID }) else {
            return false
        }
        let isVisible: Bool
        if let first = annotation.points.first, let last = annotation.points.last {
            isVisible = annotation.points.count >= 2 && hypot(first.x - last.x, first.y - last.y) >= 1
        } else {
            isVisible = false
        }
        if !isVisible {
            annotationHistory.remove(id: activeAnnotationID)
            selectedAnnotationID = nil
        } else {
            selectedAnnotationID = activeAnnotationID
        }
        self.activeAnnotationID = nil
        isSelectionCommitted = true
        toolbarStatus = isVisible ? "已添加“\(selectedToolbarItem?.title ?? "标注")”" : "未创建标注"
        return true
    }

    private func undoAnnotation() {
        guard activeAnnotationID == nil, annotationHistory.undo() != nil else { return }
        toolbarStatus = "已撤销标注"
        updateViews()
    }

    private func redoAnnotation() {
        guard activeAnnotationID == nil, annotationHistory.redo() != nil else { return }
        toolbarStatus = "已重做标注"
        updateViews()
    }

    private func toolbarItem(for event: NSEvent) -> SelectionToolbarItem? {
        guard isSelectionCommitted,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        return switch key {
        case "r": .rectangle
        case "o": .ellipse
        case "l": .line
        case "t": .text
        case "1": .numberedMarker
        case "c": .callout
        case "n": .note
        case "p": .pin
        default: nil
        }
    }
}

final class SelectionOverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// 只采样冻结原图，避免选区遮罩、标注和工具栏污染颜色。坐标为虚拟桌面左上原点。
enum FrozenScreenshotPixelSampler {
    static func color(image: CGImage, display: ScreenshotDisplayDescriptor, point: CGPoint) -> ScreenshotColor? {
        let x = Int(floor((point.x - display.frame.x) * Double(image.width) / display.frame.width))
        let y = Int(floor((point.y - display.frame.y) * Double(image.height) / display.frame.height))
        guard x >= 0, y >= 0, x < image.width, y < image.height,
              let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var bytes = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return nil }
        context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let alpha = Double(bytes[3]) / 255
        guard alpha > 0 else { return .init(red: 0, green: 0, blue: 0, alpha: 0) }
        return .init(red: UInt8(min(255, (Double(bytes[0]) / alpha).rounded())),
            green: UInt8(min(255, (Double(bytes[1]) / alpha).rounded())),
            blue: UInt8(min(255, (Double(bytes[2]) / alpha).rounded())), alpha: bytes[3])
    }
}

/// 原帧磁盘读取及完整解码只在后台执行；不缩放、不重新编码。
enum FrozenSelectionImageLoader {
    nonisolated static func load(_ content: ScreenshotSelectionContent) throws -> [UInt32: CGImage] {
        guard !content.frozenArtifacts.isEmpty else { return [:] }
        let paths = try ScreenshotFeaturePaths.applicationSupport()
        var images: [UInt32: CGImage] = [:]
        for artifact in content.frozenArtifacts {
            try Task.checkCancellation()
            guard let id = artifact.displays.first?.id,
                  let url = try? paths.resolve(relativePath: artifact.relativePath),
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
                throw ScreenshotFeatureError.storageFailed(message: "冻结画面无法读取，请重新截图")
            }
            images[id] = image
        }
        try Task.checkCancellation()
        return images
    }
}
