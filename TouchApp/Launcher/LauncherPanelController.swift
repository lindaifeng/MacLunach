import AppKit
import SwiftUI

@MainActor
final class LauncherPanelController: NSObject {
    /// 以 macOS Retina 2x 坐标呈现 2160 × 1120 px 的设计画布。
    static let contentSize = NSSize(width: 1_080, height: 560)

    private let panel: LauncherPanel
    private let themeStore: ThemeStore
    private let searchCoordinator: SearchCoordinator
    private let searchEnvironment: SearchEnvironment
    private let featureStore: FeatureAreaStore

    init(
        searchEnvironment: SearchEnvironment,
        featureStore: FeatureAreaStore,
        screenshotEnvironment: ScreenshotEnvironment,
        themeStore: ThemeStore
    ) {
        self.themeStore = themeStore
        self.searchEnvironment = searchEnvironment
        self.featureStore = featureStore
        searchCoordinator = SearchCoordinator(
            environment: searchEnvironment,
            actionSearch: { [weak featureStore] query in
                featureStore?.searchLauncherActions(query: query) ?? []
            },
            actionActivation: { [weak featureStore] result in
                featureStore?.performLauncherSearchResult(result)
            }
        )
        panel = LauncherPanel(
            contentRect: NSRect(origin: .zero, size: Self.contentSize),
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.isFloatingPanel = false
        // 启动器与普通功能区保持同一层级，由当前点击/Key Window 决定谁显示在最前。
        panel.level = .normal
        // UI 测试宿主会在启动后短暂取得焦点；此时不应让待测面板立即消失。
        panel.hidesOnDeactivate = !Self.isRunningUITests
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = false
        panel.isRestorable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.searchKeyHandler = { [weak self] event in
            self?.handleSearchKey(event) ?? false
        }
        panel.outsideSearchClickHandler = { [weak self] in
            self?.searchCoordinator.exitActionSearch()
        }
        panel.contentView = NSHostingView(
            rootView: LauncherView(searchCoordinator: searchCoordinator)
                .environmentObject(themeStore)
                .environmentObject(featureStore)
                .environmentObject(screenshotEnvironment)
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(dismissLauncher),
            name: .dismissTouchLauncher,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func dismissLauncher() {
        hide()
    }

    var isVisible: Bool { panel.isVisible }

    func show() {
        LaunchPerformanceRecorder.shared.begin()
        present()
    }

    private func present() {
        searchCoordinator.prepareForPresentation()
        centerPanelOnActiveScreen()
        panel.restorePresentationOpacity()
        NSApp.activate()
        NotificationCenter.default.post(name: .touchLauncherWillDisplay, object: nil)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        focusSearchField(in: panel.contentView)
    }

    private func focusSearchField(in view: NSView?) {
        guard let view else { return }
        if let field = view as? SearchTextView {
            panel.makeFirstResponder(field)
            return
        }
        for child in view.subviews { focusSearchField(in: child) }
    }

    private func centerPanelOnActiveScreen() {
        if let screen = TouchScreenPlacement.mouseScreen ?? panel.screen {
            panel.setContentSize(TouchScreenPlacement.fittingSize(Self.contentSize, in: screen.visibleFrame))
            TouchScreenPlacement.center(panel, on: screen)
        }
    }

    static func centeredOrigin(panelSize: NSSize, in screenFrame: NSRect) -> NSPoint {
        TouchScreenPlacement.fittingFrame(size: panelSize, in: screenFrame).origin
    }

    func hide() {
        panel.concealImmediately()
        searchEnvironment.shrinkMemory()
    }

    func toggle() {
        panel.isVisible ? hide() : show()
    }


    private func handleSearchKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 48:
            searchCoordinator.advanceMode()
            return true
        case 53:
            if searchCoordinator.clearOrDismiss() == .dismiss { hide() }
            return true
        case 125:
            searchCoordinator.moveSelection(by: 1)
            return true
        case 126:
            searchCoordinator.moveSelection(by: -1)
            return true
        case 36, 76:
            searchCoordinator.activateSelected(commandModifier: event.modifierFlags.contains(.command))
            return true
        case 49 where searchCoordinator.canPreviewSelectedResult:
            searchCoordinator.previewSelected()
            return true
        default:
            return performFeatureIfMapped(event)
        }
    }

    private func performFeatureIfMapped(_ event: NSEvent) -> Bool {
        guard searchCoordinator.mode == .actions,
              searchCoordinator.query.isEmpty,
              !event.isARepeat,
              let characters = event.charactersIgnoringModifiers,
              let character = characters.first,
              !character.isWhitespace else { return false }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isOptionCombo = modifiers == .option
        let isSingleKey = modifiers.isEmpty

        // 当输入框为第一响应者时，单键打字用于搜索，不触发功能；但显式的 Option+键位是明确的快捷键意图，应予以触发
        if panel.firstResponder is any NSTextInputClient, !isOptionCombo {
            return false
        }

        guard isSingleKey || isOptionCombo else { return false }

        let key = String(character).lowercased()
        guard featureStore.hasLauncherAssignment(for: key) else { return false }

        hide()
        Task { await featureStore.performLauncherKey(key) }
        return true
    }

    private static var isRunningUITests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func runPerformanceMeasurement(samples: Int, outputURL: URL) async {
        var durations: [Double] = []
        durations.reserveCapacity(samples)

        for _ in 0..<samples {
            hide()
            await Task.yield()
            let duration = await withCheckedContinuation { continuation in
                LaunchPerformanceRecorder.shared.begin { milliseconds in
                    continuation.resume(returning: milliseconds)
                }
                present()
            }
            durations.append(duration)
        }

        let output = durations.map { String(format: "%.3f", $0) }.joined(separator: "\n") + "\n"
        try? output.write(to: outputURL, atomically: true, encoding: .utf8)
        hide()
        NSApp.terminate(nil)
    }
}

extension LauncherPanelController: ScreenshotLauncherPresenting {
    var isLauncherVisible: Bool {
        isVisible
    }

    func hideLauncher() {
        hide()
    }

    func showLauncher() {
        show()
    }
}
