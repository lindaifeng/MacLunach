import CoreGraphics
import ScreenshotFeature
import XCTest
@testable import 触达

final class WindowSnapResolverTests: XCTestCase {
    func testPointerSnapsToFrontmostVisibleEligibleWindow() {
        let windows = [
            window(id: 1, bundleID: "com.example.front", frame: CGRect(x: 20, y: 20, width: 80, height: 60)),
            window(id: 2, bundleID: "com.example.back", frame: CGRect(x: 0, y: 0, width: 200, height: 160)),
            window(id: 3, bundleID: "com.example.hidden", frame: CGRect(x: 20, y: 20, width: 80, height: 60), isOnScreen: false)
        ]
        let resolver = WindowSnapResolver(windows: windows)

        let match = resolver.candidate(at: CGPoint(x: 40, y: 40))

        XCTAssertEqual(match?.windowID, 1)
        XCTAssertEqual(match?.frame, CGRect(x: 20, y: 20, width: 80, height: 60))
    }

    func testPointerUsesWindowLayerRatherThanArrayOrder() {
        let resolver = WindowSnapResolver(windows: [
            window(id: 1, bundleID: "com.example.back", frame: CGRect(x: 0, y: 0, width: 200, height: 160), layer: 0),
            window(id: 2, bundleID: "com.example.front", frame: CGRect(x: 20, y: 20, width: 80, height: 60), layer: 20),
            window(id: 3, bundleID: "com.example.another", frame: CGRect(x: 160, y: 20, width: 80, height: 60), layer: 10)
        ])

        XCTAssertEqual(resolver.candidate(at: CGPoint(x: 40, y: 40))?.windowID, 2)
        XCTAssertEqual(resolver.candidate(at: CGPoint(x: 180, y: 40))?.windowID, 3)
    }

    func testTouchWindowsAndZeroSizedWindowsAreNeverSnapped() {
        let resolver = WindowSnapResolver(
            windows: [
                window(id: 1, bundleID: "me.touch.launcher", frame: CGRect(x: 0, y: 0, width: 100, height: 100)),
                window(id: 2, bundleID: "me.touch.launcher.ScreenshotService", frame: CGRect(x: 0, y: 0, width: 100, height: 100)),
                window(id: 3, bundleID: "com.example.empty", frame: .zero)
            ]
        )

        XCTAssertNil(resolver.candidate(at: CGPoint(x: 20, y: 20)))
    }

    func testStackedCandidatesAreOrderedFrontToBackForTabCycling() {
        // 堆叠窗口按前后顺序返回（最上层在前），供 Tab 循环切换使用。
        let resolver = WindowSnapResolver(windows: [
            window(id: 1, bundleID: "com.example.same-layer-early", frame: CGRect(x: 0, y: 0, width: 200, height: 160), layer: 0),
            window(id: 2, bundleID: "com.example.top", frame: CGRect(x: 20, y: 20, width: 80, height: 60), layer: 20),
            window(id: 3, bundleID: "com.example.same-layer-late", frame: CGRect(x: 0, y: 0, width: 200, height: 160), layer: 0),
            window(id: 4, bundleID: "com.example.hidden", frame: CGRect(x: 0, y: 0, width: 200, height: 160), isOnScreen: false, layer: 30)
        ])

        let matches = resolver.candidates(at: CGPoint(x: 40, y: 40))

        // 层级最高者在前；同层按 ScreenCaptureKit 数组顺序（靠前在前）；不在屏幕上的窗口排除。
        XCTAssertEqual(matches.map(\.windowID), [2, 1, 3])
        // 最上层与 candidate(at:) 一致。
        XCTAssertEqual(matches.first?.windowID, resolver.candidate(at: CGPoint(x: 40, y: 40))?.windowID)
        // 不在任何窗口上的位置返回空列表。
        XCTAssertTrue(resolver.candidates(at: CGPoint(x: 300, y: 300)).isEmpty)
    }

    func testDraggingPastThresholdReleasesWindowSnap() {
        let resolver = WindowSnapResolver(windows: [], releaseThreshold: 8)

        XCTAssertFalse(resolver.shouldReleaseSnap(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 56, y: 55)))
        XCTAssertTrue(resolver.shouldReleaseSnap(from: CGPoint(x: 50, y: 50), to: CGPoint(x: 59, y: 50)))
    }

    private func window(
        id: UInt32,
        bundleID: String,
        frame: CGRect,
        isOnScreen: Bool = true,
        layer: Int = 0
    ) -> ScreenshotWindowDescriptor {
        .init(
            id: id,
            ownerBundleIdentifier: bundleID,
            title: "窗口 \(id)",
            frame: .init(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
            isOnScreen: isOnScreen,
            windowLayer: layer
        )
    }
}
