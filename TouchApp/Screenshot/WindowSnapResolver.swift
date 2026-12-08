import CoreGraphics
import ScreenshotFeature

struct WindowSnapMatch: Equatable, Sendable {
    let windowID: UInt32
    let frame: CGRect
    let title: String?
}

struct WindowSnapResolver: Sendable {
    private let windows: [ScreenshotWindowDescriptor]
    private let excludedBundleIdentifiers: Set<String>
    let releaseThreshold: CGFloat

    init(
        windows: [ScreenshotWindowDescriptor],
        excludedBundleIdentifiers: Set<String> = [
            "me.touch.launcher",
            "me.touch.launcher.ScreenshotService"
        ],
        releaseThreshold: CGFloat = 8
    ) {
        self.windows = windows
        self.excludedBundleIdentifiers = excludedBundleIdentifiers
        self.releaseThreshold = max(0, releaseThreshold)
    }

    /// 指针处按前后顺序返回全部窗口（最上层在前），供 Tab 循环切换堆叠窗口使用。
    func candidates(at point: CGPoint) -> [WindowSnapMatch] {
        windows.enumerated().compactMap { order, window -> (layer: Int, order: Int, match: WindowSnapMatch)? in
            guard window.isOnScreen,
                  !(window.ownerBundleIdentifier.map(excludedBundleIdentifiers.contains) ?? false) else {
                return nil
            }
            let frame = CGRect(
                x: window.frame.x,
                y: window.frame.y,
                width: window.frame.width,
                height: window.frame.height
            )
            guard frame.width >= 24, frame.height >= 18, frame.contains(point) else { return nil }
            let match = WindowSnapMatch(windowID: window.id, frame: frame, title: window.title)
            return (window.windowLayer, order, match)
        }
        .sorted { lhs, rhs in
            // windowLayer 优先；同层时 ScreenCaptureKit 数组靠前的窗口在前。
            if lhs.layer != rhs.layer { return lhs.layer > rhs.layer }
            return lhs.order < rhs.order
        }
        .map(\.match)
    }

    /// 指针处最上层的窗口。悬停默认吸附到它，堆叠切换由 candidates 提供。
    func candidate(at point: CGPoint) -> WindowSnapMatch? {
        candidates(at: point).first
    }

    func shouldReleaseSnap(from origin: CGPoint, to current: CGPoint) -> Bool {
        hypot(current.x - origin.x, current.y - origin.y) > releaseThreshold
    }
}
