import AppKit

final class LauncherPanel: NSPanel {
    var searchKeyHandler: ((NSEvent) -> Bool)?
    var outsideSearchClickHandler: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// `orderOut` 会异步提交到 WindowServer。应用紧接着从后台激活时，
    /// 系统可能在提交完成前恢复旧窗口表面，造成启动器闪现一帧。
    /// 先把窗口变为完全透明，再移出屏幕可切断这段竞态。
    func concealImmediately() {
        alphaValue = 0
        orderOut(nil)
    }

    func restorePresentationOpacity() {
        alphaValue = 1
    }

    override func sendEvent(_ event: NSEvent) {
        if shouldRouteToSearchKeyHandler(event), searchKeyHandler?(event) == true {
            return
        }
        let clickedOutsideSearch = event.type == .leftMouseDown && !clickIsInsideSearchField(event)
        super.sendEvent(event)
        if clickedOutsideSearch {
            outsideSearchClickHandler?()
        }
    }

    func clickIsInsideSearchField(_ event: NSEvent) -> Bool {
        guard let contentView else { return false }
        guard let hitView = contentView.hitTest(event.locationInWindow) else { return false }
        var current: NSView? = hitView
        while let view = current {
            if view is SearchTextView { return true }
            current = view.superview
        }
        // SwiftUI 装饰层可能覆盖输入框并成为 hitView，仍需按输入框的真实范围判断。
        return containsSearchField(at: event.locationInWindow, in: contentView)
    }

    private func containsSearchField(at point: NSPoint, in view: NSView) -> Bool {
        guard !view.isHidden, view.alphaValue > 0 else { return false }
        if view is SearchTextView {
            return view.bounds.contains(view.convert(point, from: nil))
        }
        return view.subviews.contains { containsSearchField(at: point, in: $0) }
    }

    func shouldRouteToSearchKeyHandler(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        if event.keyCode == 48, event.modifierFlags.contains(.command) {
            return false
        }
        if let inputClient = firstResponder as? any NSTextInputClient,
           inputClient.hasMarkedText() {
            return false
        }
        if firstResponder is any NSTextInputClient {
            guard firstResponder is SearchTextView else { return false }
            if Self.isLauncherControlKey(event) { return true }
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if modifiers == .option { return true }
            return false
        }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == 53 || modifiers == .option { return true }
        if [48, 36, 49, 76, 123, 124, 125, 126, 115, 116, 119, 121].contains(event.keyCode) { return false }
        return modifiers.isEmpty || modifiers == .shift
    }

    private static func isLauncherControlKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 36, 49, 48, 53, 76, 125, 126:
            return true
        default:
            return false
        }
    }

}
