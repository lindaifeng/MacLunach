import CoreGraphics
import ScreenshotFeature
import XCTest
@testable import 触达

final class InterfaceRegionResolverTests: XCTestCase {
    private let display = ScreenshotDisplayDescriptor(
        id: 1,
        frame: .init(x: 0, y: 0, width: 400, height: 300),
        pixelSize: .init(width: 800, height: 600),
        scaleFactor: 2
    )

    func testVisionUsesDegreesAndIncludesCardSizedRectangles() {
        let request = InterfaceRegionResolver.rectangleRequest(displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        XCTAssertEqual(request.quadratureTolerance, 10)
        XCTAssertEqual(request.minimumSize, 64.0 / 900, accuracy: 0.00001)
    }

    func testPointerSwitchesBetweenWindowInternalRegions() throws {
        let image = try makePanelsImage()
        let resolver = try XCTUnwrap(InterfaceRegionResolver(image: image, display: display))

        XCTAssertEqual(
            resolver.region(at: CGPoint(x: 60, y: 150)),
            CGRect(x: 20, y: 30, width: 150, height: 240)
        )
        XCTAssertEqual(
            resolver.region(at: CGPoint(x: 270, y: 150)),
            CGRect(x: 210, y: 70, width: 140, height: 160)
        )
    }

    func testTinyTextAndThinDividersDoNotBecomeSelection() throws {
        let resolver = try XCTUnwrap(InterfaceRegionResolver(image: try makePanelsImage(), display: display))

        XCTAssertEqual(
            resolver.region(at: CGPoint(x: 60, y: 50)),
            CGRect(x: 20, y: 30, width: 150, height: 240)
        )
        XCTAssertNil(resolver.region(at: CGPoint(x: 185, y: 150)))
        XCTAssertNil(resolver.region(at: CGPoint(x: 5, y: 5)))
    }

    func testCoordinatesRespectVirtualDisplayOriginAndScale() throws {
        let display = ScreenshotDisplayDescriptor(
            id: 2,
            frame: .init(x: -400, y: -300, width: 400, height: 300),
            pixelSize: .init(width: 800, height: 600),
            scaleFactor: 2
        )
        let resolver = try XCTUnwrap(InterfaceRegionResolver(image: try makePanelsImage(), display: display))

        XCTAssertEqual(
            resolver.region(at: CGPoint(x: -340, y: -150)),
            CGRect(x: -380, y: -270, width: 150, height: 240)
        )
        XCTAssertNil(resolver.region(at: CGPoint(x: 60, y: 150)))
    }

    func testGradientPanelSnapsToWholePanelBlock() throws {
        // 渐变背景在像素层曾按“与种子色比较”被切成碎片；
        // 局部比较允许渐变逐像素传递，应把整块渐变面板聚成一个可选区域。
        let image = try makeImage { x, y in
            if (60..<740).contains(x), (40..<280).contains(y) {
                let value = 90.0 + Double(x - 60) * 165.0 / 679.0
                let channel = UInt8(min(255, max(0, value.rounded())))
                return (channel, channel, UInt8(min(255, Int(channel) + 10)))
            }
            return (20, 20, 20)
        }
        let resolver = try XCTUnwrap(InterfaceRegionResolver(image: image, display: display))

        assertApproximatelyEqual(
            resolver.region(at: CGPoint(x: 200, y: 80)),
            CGRect(x: 30, y: 20, width: 340, height: 120),
            tolerance: 8
        )
    }

    func testDenseCheckerboardContentSnapsToContentBlock() throws {
        // 文字密集区（此处用棋盘格模拟）在像素层全是小于可选尺寸的碎片；
        // 分块均值层应把整块内容聚成一个可选区域。
        let image = try makeImage { x, y in
            if (100..<700).contains(x), (100..<500).contains(y) {
                return ((x / 5 + y / 5) % 2 == 0) ? (40, 40, 40) : (200, 200, 200)
            }
            return (20, 20, 20)
        }
        let resolver = try XCTUnwrap(InterfaceRegionResolver(image: image, display: display))

        assertApproximatelyEqual(
            resolver.region(at: CGPoint(x: 200, y: 150)),
            CGRect(x: 50, y: 50, width: 300, height: 200),
            tolerance: 7
        )
    }

    func testSubCardHeightStripsAreNotSelectable() throws {
        // 吸附粒度只到“卡片/面板”级（≥64×64 pt）：28 pt 高的扁长条（工具栏、
        // 行条、分割带）不再进入自动吸附候选，悬停时回退整窗，由手动拖拽精确截取。
        let wideDisplay = ScreenshotDisplayDescriptor(
            id: 3,
            frame: .init(x: 0, y: 0, width: 800, height: 600),
            pixelSize: .init(width: 1600, height: 1200),
            scaleFactor: 2
        )
        let image = try makeImage(width: 1600, height: 1200) { x, y in
            if (40..<1440).contains(x), (80..<136).contains(y) {
                return (180, 180, 190)
            }
            return (20, 20, 20)
        }
        let resolver = try XCTUnwrap(InterfaceRegionResolver(image: image, display: wideDisplay))

        XCTAssertNil(resolver.region(at: CGPoint(x: 370, y: 54)))
    }

    func testAdjacentSameColorWindowsDoNotMergeIntoOneRegion() throws {
        // 相邻窗口与桌面背景只差 2~3 个灰阶：没有窗口几何约束时，
        // 颜色连通域会把它们并成一个跨窗口的巨大区域（吸附结果就与指针无关）。
        // 窗口边界必须把区域约束在各自窗口内。
        let wideDisplay = ScreenshotDisplayDescriptor(
            id: 3,
            frame: .init(x: 0, y: 0, width: 800, height: 600),
            pixelSize: .init(width: 1600, height: 1200),
            scaleFactor: 2
        )
        let leftWindow = CGRect(x: 40, y: 60, width: 340, height: 440)
        let rightWindow = CGRect(x: 420, y: 60, width: 340, height: 440)
        let image = try makeImage(width: 1600, height: 1200) { x, y in
            let point = CGPoint(x: Double(x) / 2, y: Double(y) / 2)
            if leftWindow.contains(point) { return (253, 253, 253) }
            if rightWindow.contains(point) { return (250, 250, 250) }
            return (251, 251, 251)
        }
        let resolver = try XCTUnwrap(InterfaceRegionResolver(
            image: image,
            display: wideDisplay,
            windowFrames: [leftWindow, rightWindow]
        ))

        let left = try XCTUnwrap(resolver.region(at: CGPoint(x: 210, y: 280)))
        XCTAssertLessThanOrEqual(left.maxX, leftWindow.maxX + 6)
        XCTAssertLessThanOrEqual(left.width, leftWindow.width + 6)

        let right = try XCTUnwrap(resolver.region(at: CGPoint(x: 590, y: 280)))
        XCTAssertGreaterThanOrEqual(right.minX, rightWindow.minX - 6)
        XCTAssertLessThanOrEqual(right.width, rightWindow.width + 6)

        // 桌面（窗口之外的区域）不作为吸附目标。
        XCTAssertNil(resolver.region(at: CGPoint(x: 15, y: 15)))
    }

    func testRoundedCornerFileFrameSnapsToFrame() throws {
        // 模拟访达式窗口：桌面 → 窗口玻璃底 → 带圆角边框的文件框（边框台阶约 20/255）。
        // 旧算法把圆角边框并入整个窗口，导致文件框无法被单独吸附；
        // 局部比较应在边框台阶处停下，让整个文件框成为可选区域。
        let frame = CGRect(x: 100, y: 100, width: 600, height: 400)
        let icons = [
            CGRect(x: 150, y: 150, width: 40, height: 40),
            CGRect(x: 300, y: 220, width: 40, height: 40),
            CGRect(x: 500, y: 150, width: 40, height: 40),
            CGRect(x: 200, y: 400, width: 40, height: 40)
        ]
        let image = try makeImage { x, y in
            let point = CGPoint(x: CGFloat(x), y: CGFloat(y))
            if !CGRect(x: 60, y: 60, width: 680, height: 480).contains(point) {
                return (30, 30, 34)          // 桌面
            }
            if !containsRounded(point, in: frame, radius: 30) {
                return (230, 230, 234)       // 窗口玻璃底
            }
            if icons.contains(where: { $0.contains(point) }) {
                return (120, 120, 128)       // 文件图标：背景连通域的空洞
            }
            return (250, 250, 250)           // 文件框背景
        }
        let resolver = try XCTUnwrap(InterfaceRegionResolver(image: image, display: display))

        // 悬停在文件框内部：吸附到整个文件框，而不是整个窗口。
        assertApproximatelyEqual(
            resolver.region(at: CGPoint(x: 200, y: 150)),
            CGRect(x: 50, y: 50, width: 300, height: 200),
            tolerance: 8
        )
        // 悬停在文件框的圆角附近：仍归属文件框。
        assertApproximatelyEqual(
            resolver.region(at: CGPoint(x: 70, y: 70)),
            CGRect(x: 50, y: 50, width: 300, height: 200),
            tolerance: 8
        )
        // 悬停在文件图标上（自身小于最小可选尺寸）：承载区域是文件框。
        assertApproximatelyEqual(
            resolver.region(at: CGPoint(x: 85, y: 85)),
            CGRect(x: 50, y: 50, width: 300, height: 200),
            tolerance: 8
        )
        // 悬停在玻璃底区域：吸附到整个窗口。
        assertApproximatelyEqual(
            resolver.region(at: CGPoint(x: 35, y: 265)),
            CGRect(x: 30, y: 30, width: 340, height: 240),
            tolerance: 8
        )
    }

    func testTwoCardsInsideWindowSnapIndividually() throws {
        // 窗口内并排放两张卡片：指针落在哪张就收紧到哪张，而不是整窗或串成一块。
        let window = CGRect(x: 20, y: 20, width: 360, height: 260)
        let leftCard = CGRect(x: 40, y: 60, width: 150, height: 160)
        let rightCard = CGRect(x: 210, y: 60, width: 150, height: 160)
        let image = try makeImage { x, y in
            let point = CGPoint(x: Double(x) / 2, y: Double(y) / 2)
            if !window.contains(point) { return (20, 20, 20) }
            if leftCard.contains(point) { return (250, 250, 250) }
            if rightCard.contains(point) { return (240, 245, 250) }
            return (180, 180, 180)      // 窗口底色与两张卡片都有明显台阶
        }
        let resolver = try XCTUnwrap(InterfaceRegionResolver(
            image: image,
            display: display,
            windowFrames: [window]
        ))

        assertApproximatelyEqual(resolver.region(at: CGPoint(x: 100, y: 120)), leftCard, tolerance: 6)
        assertApproximatelyEqual(resolver.region(at: CGPoint(x: 280, y: 120)), rightCard, tolerance: 6)
    }

    // MARK: - 辅助

    private func containsRounded(_ point: CGPoint, in rect: CGRect, radius: CGFloat) -> Bool {
        guard rect.contains(point) else { return false }
        let inset = rect.insetBy(dx: radius, dy: radius)
        if inset.contains(point) { return true }
        let cornerCenters = [
            CGPoint(x: inset.minX, y: inset.minY),
            CGPoint(x: inset.maxX, y: inset.minY),
            CGPoint(x: inset.minX, y: inset.maxY),
            CGPoint(x: inset.maxX, y: inset.maxY)
        ]
        return cornerCenters.contains { center in
            hypot(center.x - point.x, center.y - point.y) <= radius
        }
    }

    private func assertApproximatelyEqual(
        _ actual: CGRect?,
        _ expected: CGRect,
        tolerance: CGFloat,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let actual else {
            XCTFail("期望返回区域 \(expected)，实际为 nil", file: file, line: line)
            return
        }
        XCTAssertLessThanOrEqual(
            abs(actual.minX - expected.minX),
            tolerance,
            "minX 偏差超限：\(actual) vs \(expected)",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            abs(actual.minY - expected.minY),
            tolerance,
            "minY 偏差超限：\(actual) vs \(expected)",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            abs(actual.width - expected.width),
            tolerance,
            "width 偏差超限：\(actual) vs \(expected)",
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            abs(actual.height - expected.height),
            tolerance,
            "height 偏差超限：\(actual) vs \(expected)",
            file: file,
            line: line
        )
    }

    private func makePanelsImage() throws -> CGImage {
        try makeImage { x, y in
            let color: (UInt8, UInt8, UInt8)
            if (40..<340).contains(x), (60..<540).contains(y) {
                color = (220, 220, 220)
            } else if (420..<700).contains(x), (140..<460).contains(y) {
                color = (100, 130, 170)
            } else {
                color = (20, 20, 20)
            }
            // 模拟窗口文字：区域内部的小色块不能变成独立框选区域。
            let isText = (100..<140).contains(x) && (100..<120).contains(y)
            return isText ? (0, 0, 0) : color
        }
    }

    private func makeImage(
        width: Int = 800,
        height: Int = 600,
        paint: (Int, Int) -> (UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let color = paint(x, y)
                let offset = (y * width + x) * 4
                bytes[offset] = color.0
                bytes[offset + 1] = color.1
                bytes[offset + 2] = color.2
                bytes[offset + 3] = 255
            }
        }
        return try bytes.withUnsafeBytes { buffer in
            let data = try XCTUnwrap(CFDataCreate(nil, buffer.baseAddress, buffer.count))
            let provider = try XCTUnwrap(CGDataProvider(data: data))
            return try XCTUnwrap(CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            ))
        }
    }
}
