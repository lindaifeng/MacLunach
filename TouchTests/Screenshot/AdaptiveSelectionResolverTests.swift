import CoreGraphics
import ScreenshotFeature
import XCTest
@testable import 触达

final class AdaptiveSelectionResolverTests: XCTestCase {
    func testInternalRegionIsClippedToWindowBodyWithoutShadow() {
        let result = AdaptiveSelectionResolver.selection(
            at: CGPoint(x: 40, y: 40),
            window: makeWindow(frame: CGRect(x: 20, y: 20, width: 200, height: 150)),
            presentedWindowFrame: CGRect(x: 0, y: 0, width: 240, height: 190),
            interfaceRegion: CGRect(x: 10, y: 40, width: 120, height: 80)
        )

        XCTAssertEqual(result.frame, CGRect(x: 20, y: 40, width: 110, height: 80))
    }

    func testHoverSelectionOnlyAppliesBeforeSelectionIsCommitted() {
        // 框选阶段：尚无选区，允许按窗口吸附。
        XCTAssertTrue(AdaptiveSelectionResolver.allowsHoverSelection(
            isSelectionCommitted: false,
            isDragging: false,
            hasSnappedWindow: true,
            selectionExists: false
        ))
        // 框选阶段：悬停继续更新吸附选区。
        XCTAssertTrue(AdaptiveSelectionResolver.allowsHoverSelection(
            isSelectionCommitted: false,
            isDragging: false,
            hasSnappedWindow: true,
            selectionExists: true
        ))
        // 选区已确认（标注/编辑阶段）：不再吸附，哪怕当前选区来自吸附。
        XCTAssertFalse(AdaptiveSelectionResolver.allowsHoverSelection(
            isSelectionCommitted: true,
            isDragging: false,
            hasSnappedWindow: true,
            selectionExists: true
        ))
        // 拖拽中：不改变选区。
        XCTAssertFalse(AdaptiveSelectionResolver.allowsHoverSelection(
            isSelectionCommitted: false,
            isDragging: true,
            hasSnappedWindow: true,
            selectionExists: true
        ))
        // 已有手动选区：悬停不得覆盖手动拖拽结果。
        XCTAssertFalse(AdaptiveSelectionResolver.allowsHoverSelection(
            isSelectionCommitted: false,
            isDragging: false,
            hasSnappedWindow: false,
            selectionExists: true
        ))
        // 悬停桌面给出的整屏候选：允许随鼠标移动继续更新。
        XCTAssertTrue(AdaptiveSelectionResolver.allowsHoverSelection(
            isSelectionCommitted: false,
            isDragging: false,
            hasSnappedWindow: false,
            selectionExists: true,
            isFullScreenHover: true
        ))
        // 整屏候选被确认（标注阶段）后同样不再吸附。
        XCTAssertFalse(AdaptiveSelectionResolver.allowsHoverSelection(
            isSelectionCommitted: true,
            isDragging: false,
            hasSnappedWindow: false,
            selectionExists: true,
            isFullScreenHover: true
        ))
    }

    func testNoDetectedRegionFallsBackToWholeWindow() {
        let frame = CGRect(x: 0, y: 0, width: 240, height: 190)
        let result = AdaptiveSelectionResolver.selection(
            at: CGPoint(x: 40, y: 40),
            window: makeWindow(frame: CGRect(x: 20, y: 20, width: 200, height: 150)),
            presentedWindowFrame: frame,
            interfaceRegion: nil
        )

        XCTAssertEqual(result.frame, frame)
    }

    func testRegionOutsidePointerDoesNotClipShadowIntoDesktopSelection() {
        let frame = CGRect(x: 0, y: 0, width: 240, height: 190)
        let result = AdaptiveSelectionResolver.selection(
            at: CGPoint(x: 10, y: 10),
            window: makeWindow(frame: CGRect(x: 20, y: 20, width: 200, height: 150)),
            presentedWindowFrame: frame,
            interfaceRegion: CGRect(x: 0, y: 0, width: 100, height: 100)
        )

        XCTAssertEqual(result.frame, frame)
    }

    func testWholeWindowUsesWindowCapture() {
        let match = WindowSnapMatch(
            windowID: 8,
            frame: CGRect(x: 20, y: 20, width: 200, height: 150),
            title: nil
        )
        XCTAssertEqual(
            AdaptiveSelectionResolver.captureTarget(
                selection: match.frame,
                displayID: 1,
                displayBounds: CGRect(x: 0, y: 0, width: 400, height: 300),
                window: match
            ),
            .window(windowID: 8)
        )
    }

    func testInternalRegionUsesRegionCaptureAndManualDragHasNoWindowTarget() {
        let selection = CGRect(x: 30, y: 40, width: 80, height: 60)
        let window = WindowSnapMatch(
            windowID: 8,
            frame: CGRect(x: 20, y: 20, width: 200, height: 150),
            title: nil
        )
        let expected = ScreenshotCaptureTarget.region(
            displayID: 1,
            rect: .init(x: 30, y: 40, width: 80, height: 60)
        )
        XCTAssertEqual(
            AdaptiveSelectionResolver.captureTarget(
                selection: selection,
                displayID: 1,
                displayBounds: CGRect(x: 0, y: 0, width: 400, height: 300),
                window: window
            ),
            expected
        )
        XCTAssertEqual(
            AdaptiveSelectionResolver.captureTarget(
                selection: selection,
                displayID: 1,
                displayBounds: CGRect(x: 0, y: 0, width: 400, height: 300),
                window: nil
            ),
            expected
        )
    }

    /// 稳定器只做空间迟滞：指针离开上一选框的瞬间立即采用新候选，绝不等待时间；
    /// 同区域内保持不跳变；任何情况下返回的选框都必须包含指针。
    func testStabilizerFollowsPointerImmediatelyWithoutTimeDelay() {
        var stabilizer = AdaptiveSelectionStabilizer()
        let card = CGRect(x: 100, y: 100, width: 120, height: 90)
        let window = CGRect(x: 50, y: 30, width: 300, height: 240)

        let first = stabilizer.decide(
            candidate: .init(frame: card, windowID: 1, level: .card),
            pointer: CGPoint(x: 150, y: 120)
        )
        XCTAssertEqual(first.frame, card)

        // 收紧：指针落到卡片里就立即贴上卡片，不等待时间。
        let tightCard = CGRect(x: 200, y: 150, width: 120, height: 90)
        let tightened = stabilizer.decide(
            candidate: .init(frame: tightCard, windowID: 1, level: .card),
            pointer: CGPoint(x: 250, y: 190)
        )
        XCTAssertEqual(tightened.frame, tightCard)
        XCTAssertEqual(tightened.level, .card)

        // 防抖：指针仍在卡片内时，偶然出现的更松候选（整窗）被按住，不来回横跳。
        let held = stabilizer.decide(
            candidate: .init(frame: window, windowID: 1, level: .window),
            pointer: CGPoint(x: 250, y: 190)
        )
        XCTAssertEqual(held.frame, tightCard)

        // 放开：指针离开卡片后，整窗候选立即生效（没有任何时间等待）。
        let released = stabilizer.decide(
            candidate: .init(frame: window, windowID: 1, level: .window),
            pointer: CGPoint(x: 320, y: 250)
        )
        XCTAssertEqual(released.frame, window)
        XCTAssertEqual(released.level, .window)

        // 指针落到另一张卡片：立即跟随，且返回结果一定包含指针。
        let farCard = CGRect(x: 600, y: 400, width: 120, height: 90)
        let followed = stabilizer.decide(
            candidate: .init(frame: farCard, windowID: 2, level: .card),
            pointer: CGPoint(x: 640, y: 440)
        )
        XCTAssertEqual(followed.frame, farCard)
        XCTAssertTrue(followed.frame.contains(CGPoint(x: 640, y: 440)))
    }

    /// 每次重新进入截图时必须清空上一轮的稳定状态，避免残留上一张图的选框。
    func testStabilizerResetClearsPreviousSession() {
        var stabilizer = AdaptiveSelectionStabilizer()
        _ = stabilizer.decide(
            candidate: .init(frame: CGRect(x: 10, y: 10, width: 200, height: 120), windowID: 1, level: .card),
            pointer: CGPoint(x: 50, y: 50)
        )
        stabilizer.reset()

        let decision = stabilizer.decide(
            candidate: .init(frame: CGRect(x: 700, y: 500, width: 160, height: 100), windowID: 2, level: .card),
            pointer: CGPoint(x: 720, y: 520)
        )
        XCTAssertEqual(decision.frame, CGRect(x: 700, y: 500, width: 160, height: 100))
    }

    /// 不变式：无论怎样移动，稳定器返回的选框都必须覆盖指针。
    /// 旧实现（25ms 时间迟滞 + 面积门槛）会返回不含指针的旧卡片，
    /// 表现就是「选框吸到别处 / 不跟手」。这里用一段连续移动把它固定成回归测试。
    func testStabilizerNeverReturnsFrameWithoutPointer() {
        var stabilizer = AdaptiveSelectionStabilizer()
        let card = CGRect(x: 100, y: 100, width: 140, height: 100)
        let window = CGRect(x: 50, y: 40, width: 400, height: 300)
        let farCard = CGRect(x: 600, y: 400, width: 160, height: 120)

        let steps: [(candidate: CGRect, level: AdaptiveSelectionLevel, pointer: CGPoint)] = [
            (card, .card, CGPoint(x: 150, y: 140)),
            (card, .card, CGPoint(x: 200, y: 180)),
            (window, .window, CGPoint(x: 320, y: 200)),
            (farCard, .card, CGPoint(x: 660, y: 440)),
            (window, .window, CGPoint(x: 120, y: 90)),
            (card, .card, CGPoint(x: 160, y: 150))
        ]

        for (index, step) in steps.enumerated() {
            let decision = stabilizer.decide(
                candidate: .init(frame: step.candidate, windowID: 1, level: step.level),
                pointer: step.pointer
            )
            XCTAssertTrue(
                decision.frame.contains(step.pointer),
                "第 \(index) 步返回的选框 \(decision.frame) 不包含指针 \(step.pointer)"
            )
        }
    }

    func testExplicitWholeWindowOverridesSpatialHysteresis() {
        var stabilizer = AdaptiveSelectionStabilizer()
        let pointer = CGPoint(x: 150, y: 120)
        let card = CGRect(x: 100, y: 100, width: 120, height: 90)
        let window = CGRect(x: 50, y: 30, width: 500, height: 400)
        _ = stabilizer.decide(candidate: .init(frame: card, windowID: 1, level: .card), pointer: pointer)
        let result = stabilizer.decide(candidate: .init(frame: window, windowID: 1, level: .window), pointer: pointer, prefersCandidate: true)
        XCTAssertEqual(result.frame, window)
        XCTAssertEqual(result.level, .window)
    }

    func testDifferentWindowCannotInheritOldCard() {
        var stabilizer = AdaptiveSelectionStabilizer()
        let card = CGRect(x: 100, y: 100, width: 120, height: 90)
        let window = CGRect(x: 200, y: 50, width: 500, height: 400)
        _ = stabilizer.decide(candidate: .init(frame: card, windowID: 1, level: .card), pointer: CGPoint(x: 150, y: 120))
        let result = stabilizer.decide(candidate: .init(frame: window, windowID: 2, level: .window), pointer: CGPoint(x: 210, y: 120))
        XCTAssertEqual(result.frame, window)
        XCTAssertEqual(result.windowID, 2)
    }

    private func makeWindow(frame: CGRect) -> ScreenshotWindowDescriptor {
        .init(
            id: 8,
            ownerBundleIdentifier: "com.example.app",
            title: nil,
            frame: .init(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
            isOnScreen: true
        )
    }
}
