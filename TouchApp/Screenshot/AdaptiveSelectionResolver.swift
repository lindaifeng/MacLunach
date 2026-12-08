import CoreGraphics
import ScreenshotFeature

struct AdaptiveSelectionResult: Equatable, Sendable {
    let frame: CGRect
    let windowID: UInt32?
}

/// 吸附候选的层级：窗口 > 卡片 > 整屏，固定且不可被颜色识别结果颠倒。
enum AdaptiveSelectionLevel: Int, Equatable, Sendable {
    case card = 0
    case window = 1
    case fullScreen = 2
}

/// 一次悬停吸附的最终决策结果。
struct AdaptiveHoverDecision: Equatable, Sendable {
    let frame: CGRect
    let windowID: UInt32?
    let level: AdaptiveSelectionLevel
}

/// 吸附候选的稳定器：只做「空间迟滞」，不做任何时间等待。
///
/// 上一版用 25ms 时间迟滞，实测会在鼠标停下时把选框卡在旧卡片上
/// （卡片→窗口只有在后续事件里才会被提交），并且可能返回不含指针的选框，
/// 这正是用户反馈的「不丝滑」与「识别错误」。现在改成纯空间规则：
/// - 指针仍在上一选框内 → 保持不变（避免在同一区域内来回跳）；
/// - 指针一旦离开上一选框 → 立即采用新候选（零延迟、必定跟随指针）；
/// - 任何返回结果都必须包含指针，绝不返回「跑到别处」的选框。
struct AdaptiveSelectionStabilizer: @unchecked Sendable {
    private(set) var lastFrame: CGRect?
    private(set) var lastLevel: AdaptiveSelectionLevel?
    private(set) var lastWindowID: UInt32?

    mutating func reset() {
        lastFrame = nil
        lastLevel = nil
        lastWindowID = nil
    }

    mutating func decide(
        candidate: AdaptiveHoverDecision,
        pointer: CGPoint,
        prefersCandidate: Bool = false
    ) -> AdaptiveHoverDecision {
        // 收紧（新候选更小）永远立即跟随；只有「变松」才需要看指针是否还在原选框里，
        // 这样卡片↔窗口来回横跳会被按住，而指针一动选框就跟着贴过去，没有任何等待时间。
        if !prefersCandidate,
           lastWindowID == candidate.windowID,
           let lastFrame, let lastLevel,
           lastFrame != candidate.frame,
           lastFrame.contains(pointer),
           candidate.frame.contains(lastFrame),
           candidate.frame.width * candidate.frame.height > lastFrame.width * lastFrame.height {
            return AdaptiveHoverDecision(frame: lastFrame, windowID: candidate.windowID, level: lastLevel)
        }

        commit(candidate)
        return candidate
    }

    private mutating func commit(_ decision: AdaptiveHoverDecision) {
        lastFrame = decision.frame
        lastLevel = decision.level
        lastWindowID = decision.windowID
    }
}

enum AdaptiveSelectionResolver {
    /// 悬停时是否可以继续更新自动选区。
    /// 自动吸附只服务于屏幕框选阶段：一旦选区被确认（进入在框选图上做标记的标注/编辑
    /// 阶段），鼠标移动不得再改变选区；此外拖拽期间与已存在手动选区时同样不吸附。
    /// 悬停桌面给出的整屏候选属于自动吸附的一种，同样允许随鼠标移动更新。
    static func allowsHoverSelection(
        isSelectionCommitted: Bool,
        isDragging: Bool,
        hasSnappedWindow: Bool,
        selectionExists: Bool,
        isFullScreenHover: Bool = false
    ) -> Bool {
        guard !isSelectionCommitted, !isDragging else { return false }
        return !selectionExists || hasSnappedWindow || isFullScreenHover
    }

    /// 区域识别只负责收窄窗口本体；阴影、桌面和邻接应用均不能混入自动选区。
    ///
    /// 卡片收紧只在“明显命中”时生效：候选必须满足卡片粒度下限（64×64pt）、
    /// 严格小于窗口本体，并且覆盖指针；命中不清时保持整窗。
    static func selection(
        at point: CGPoint,
        window: ScreenshotWindowDescriptor,
        presentedWindowFrame: CGRect,
        interfaceRegion: CGRect?
    ) -> AdaptiveSelectionResult {
        let windowFrame = CGRect(
            x: window.frame.x,
            y: window.frame.y,
            width: window.frame.width,
            height: window.frame.height
        )
        guard windowFrame.contains(point),
              let interfaceRegion,
              interfaceRegion.contains(point) else {
            return .init(frame: presentedWindowFrame, windowID: window.id)
        }
        let clipped = interfaceRegion.intersection(windowFrame)
        // 卡片粒度下限与识别器一致（64×64pt）；同时不允许卡片覆盖窗口本体
        // 的绝大部分，否则收紧没有信息增量，不如直接给整窗。
        guard clipped.width >= 64, clipped.height >= 64 else {
            return .init(frame: presentedWindowFrame, windowID: window.id)
        }
        let coversWindow = clipped.width >= windowFrame.width - 4
            && clipped.height >= windowFrame.height - 4
        guard !coversWindow else {
            return .init(frame: presentedWindowFrame, windowID: window.id)
        }
        return .init(frame: clipped, windowID: window.id)
    }

    /// 内部区域使用冻结帧裁切；整窗保留原来的 ScreenCaptureKit 窗口捕获。
    static func captureTarget(
        selection: CGRect,
        displayID: UInt32,
        displayBounds: CGRect,
        window: WindowSnapMatch?
    ) -> ScreenshotCaptureTarget? {
        guard displayBounds.intersects(selection), selection.width > 0, selection.height > 0 else {
            return nil
        }
        if let window, SelectionGeometry.covers(selection, window.frame) {
            return .window(windowID: window.windowID)
        }
        if SelectionGeometry.covers(selection, displayBounds) {
            return .display(displayID: displayID)
        }
        return .region(
            displayID: displayID,
            rect: .init(x: selection.minX, y: selection.minY, width: selection.width, height: selection.height)
        )
    }
}
