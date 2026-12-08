import AppKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit
import ScreenshotFeature
import XCTest
@testable import 触达

final class SelectionToolbarTests: XCTestCase {
    @MainActor
    func testNativePinPreservesSinglePixelDetailsInRealWindowCapture() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw XCTSkip("需要屏幕录制权限验证真实钉图像素") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("touch-native-pin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 400,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let pixels = try XCTUnwrap(bitmap.bitmapData)
        for y in 0..<400 {
            for x in 0..<800 {
                let offset = y * bitmap.bytesPerRow + x * 4
                let value: UInt8 = x.isMultiple(of: 2) ? 0 : 255
                pixels[offset] = value; pixels[offset + 1] = value; pixels[offset + 2] = value; pixels[offset + 3] = 255
            }
        }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("native.png"))
        let screen = try XCTUnwrap(NSScreen.main)
        let scale = screen.backingScaleFactor
        let id = UUID()
        let manager = ScreenshotPinWindowManager(pathsProvider: { ScreenshotFeaturePaths(rootURL: root) })
        try manager.pin(.init(id: id, createdAt: .now, captureMode: .region, relativePath: "native.png",
            thumbnailRelativePath: nil, pointSize: .init(width: 800 / scale, height: 400 / scale),
            pixelSize: .init(width: 800, height: 400), uniformTypeIdentifier: "public.png", sha256: "fixture", displays: []),
            preferredFrame: CGRect(x: screen.frame.minX + 40, y: screen.frame.minY + 40, width: 800 / scale, height: 400 / scale))
        let panel = try XCTUnwrap(NSApp.windows.first { $0.identifier?.rawValue == "screenshot.pin.\(id.uuidString)" })
        defer { panel.close() }
        try await Task.sleep(for: .milliseconds(300))
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let window = try XCTUnwrap(content.windows.first { $0.windowID == CGWindowID(panel.windowNumber) })
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let configuration = SCStreamConfiguration()
        configuration.width = 800; configuration.height = 400
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let rendered = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        XCTAssertEqual(rendered.width, 800)
        XCTAssertEqual(rendered.height, 400)
        var bytes = [UInt8](repeating: 0, count: 800 * 400 * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 800, height: 400,
                bitsPerComponent: 8, bytesPerRow: 800 * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .none
            context.draw(rendered, in: CGRect(x: 0, y: 0, width: 800, height: 400))
        }
        // 避开底部透明度控件；一像素黑白线一旦被缩放或模糊，便会出现中间灰色。
        var changedChannels = 0
        for y in 150..<250 {
            for x in 24..<280 {
                let expected: UInt8 = x.isMultiple(of: 2) ? 0 : 255
                let offset = (y * 800 + x) * 4
                for channel in 0..<3 where bytes[offset + channel] != expected { changedChannels += 1 }
            }
        }
        XCTAssertEqual(changedChannels, 0, "默认原比例钉图必须完整保留一像素线条，不能产生灰色插值")
    }

    @MainActor
    func testPinnedImageUsesOriginalPixelsAndOnlyOverlaysOpacitySlider() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "touch-pin-test-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let captureDirectory = root.appendingPathComponent("Captures", isDirectory: true)
        try FileManager.default.createDirectory(
            at: captureDirectory,
            withIntermediateDirectories: true
        )
        let imageURL = captureDirectory.appendingPathComponent("pin.png")
        let representation = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 800,
            pixelsHigh: 400,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: representation)
        NSColor.systemRed.setFill()
        NSBezierPath(rect: CGRect(x: 0, y: 0, width: 800, height: 400)).fill()
        NSGraphicsContext.restoreGraphicsState()
        try XCTUnwrap(representation.representation(using: .png, properties: [:])).write(to: imageURL)

        let id = UUID()
        let targetScreen = try XCTUnwrap(NSScreen.main)
        let backingScale = targetScreen.backingScaleFactor
        let nativeSize = CGSize(width: 800 / backingScale, height: 400 / backingScale)
        let preferredFrame = CGRect(
            x: targetScreen.frame.minX + 40,
            y: targetScreen.frame.minY + 40,
            width: nativeSize.width,
            height: nativeSize.height
        )
        let artifact = ScreenshotArtifact(
            id: id,
            createdAt: Date(),
            captureMode: .region,
            relativePath: "Captures/pin.png",
            thumbnailRelativePath: nil,
            pointSize: .init(width: nativeSize.width, height: nativeSize.height),
            pixelSize: .init(width: 800, height: 400),
            uniformTypeIdentifier: "public.png",
            sha256: "test",
            displays: []
        )
        let manager = ScreenshotPinWindowManager(pathsProvider: {
            ScreenshotFeaturePaths(rootURL: root)
        }, configurationProvider: {
            ScreenshotPinConfiguration(
                appearsAcrossSpaces: true,
                defaultOpacity: 0.42
            )
        })
        try manager.pin(
            artifact,
            preferredFrame: preferredFrame
        )
        let panel = try XCTUnwrap(NSApp.windows.first {
            $0.identifier?.rawValue == "screenshot.pin.\(id.uuidString)"
        })
        defer { panel.close() }
        let identifiers = Set(descendants(of: try XCTUnwrap(panel.contentView)).compactMap {
            $0.identifier?.rawValue
        })
        let sourceImageView = try XCTUnwrap(descendants(of: try XCTUnwrap(panel.contentView)).first {
            $0.identifier?.rawValue == "screenshot.pin.image"
        })
        XCTAssertTrue(identifiers.contains("screenshot.pin.opacity"))
        XCTAssertTrue(identifiers.contains("screenshot.pin.image"))
        XCTAssertFalse(identifiers.contains("screenshot.pin.scale"))
        XCTAssertEqual(sourceImageView.accessibilityHelp(), "原始分辨率 800 × 400 像素")
        XCTAssertEqual(sourceImageView.layer?.contentsScale, backingScale)
        let layerContents = try XCTUnwrap(sourceImageView.layer?.contents)
        XCTAssertEqual(CFGetTypeID(layerContents as CFTypeRef), CGImage.typeID)
        let layerImage = layerContents as! CGImage
        XCTAssertEqual(layerImage.width, 800)
        XCTAssertEqual(layerImage.height, 400)
        XCTAssertEqual(sourceImageView.layer?.minificationFilter, .nearest)
        XCTAssertEqual(sourceImageView.layer?.magnificationFilter, .nearest)
        XCTAssertEqual(sourceImageView.alphaValue, 0.42, accuracy: 0.001)
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertEqual(panel.frame.width, nativeSize.width, accuracy: 0.5)
        XCTAssertEqual(
            panel.frame.height,
            nativeSize.height + ScreenshotPinLayout.controlBarHeight,
            accuracy: 0.5
        )
        XCTAssertEqual(panel.frame.minX, preferredFrame.minX, accuracy: 0.5)
        XCTAssertEqual(panel.frame.maxY, preferredFrame.maxY, accuracy: 0.5)
        XCTAssertLessThanOrEqual(ScreenshotPinLayout.controlBarHeight, 40)

        let initialWidth = panel.frame.width
        let cgEvent = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: 8,
            wheel2: 0,
            wheel3: 0
        ))
        let scrollEvent = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        try XCTUnwrap(panel.contentView).scrollWheel(with: scrollEvent)
        XCTAssertGreaterThan(panel.frame.width, initialWidth)
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .init(x: 20, y: 20),
            modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        try XCTUnwrap(panel.contentView).rightMouseDown(with: rightClick)
        let menu = try XCTUnwrap(NSApp.windows.first { $0.accessibilityIdentifier() == "screenshot.pin.menu" })
        let nativeAction = try XCTUnwrap(menu.contentView?.accessibilityCustomActions()?.first { $0.name == "原始比例 100%" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(nativeAction.selector), to: nativeAction.target, from: nil))
        let currentNativeSize = ScreenshotPinImageMetrics.nativePointSize(pixelSize: .init(width: 800, height: 400), backingScale: panel.backingScaleFactor)
        XCTAssertEqual(panel.frame.width, currentNativeSize.width, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, currentNativeSize.height, accuracy: 0.5)

        // 选区是钉图初始几何的真值；即使原图像素与选区不匹配，初始大小也必须严格相同。
        let selectedSizeID = UUID()
        let selectedSizeArtifact = ScreenshotArtifact(
            id: selectedSizeID,
            createdAt: Date(),
            captureMode: .region,
            relativePath: "Captures/pin.png",
            thumbnailRelativePath: nil,
            pointSize: .init(width: nativeSize.width, height: nativeSize.height),
            pixelSize: .init(width: 800, height: 400),
            uniformTypeIdentifier: "public.png",
            sha256: "test-selected-size",
            displays: []
        )
        let selectedSizePreferredFrame = CGRect(
            x: targetScreen.frame.minX + 460,
            y: targetScreen.frame.minY + 180,
            width: 96,
            height: 48
        )
        try manager.pin(selectedSizeArtifact, preferredFrame: selectedSizePreferredFrame)
        let selectedSizePanel = try XCTUnwrap(NSApp.windows.first {
            $0.identifier?.rawValue == "screenshot.pin.\(selectedSizeID.uuidString)"
        })
        defer { selectedSizePanel.close() }

        XCTAssertEqual(selectedSizePanel.frame.width, selectedSizePreferredFrame.width, accuracy: 0.5)
        XCTAssertEqual(selectedSizePanel.frame.height, selectedSizePreferredFrame.height, accuracy: 0.5)
        XCTAssertEqual(selectedSizePanel.frame.minX, selectedSizePreferredFrame.minX, accuracy: 0.5)
        XCTAssertEqual(selectedSizePanel.frame.maxY, selectedSizePreferredFrame.maxY, accuracy: 0.5)
    }

    func testPinLayoutKeepsImageAspectRatioWithoutExternalControlBar() {
        let layout = ScreenshotPinLayout(baseImageSize: CGSize(width: 600, height: 300))

        XCTAssertEqual(ScreenshotPinLayout.controlBarHeight, 0)

        XCTAssertEqual(layout.imageSize(scale: 0.5), CGSize(width: 300, height: 150))
        XCTAssertEqual(
            layout.contentSize(scale: 0.5),
            CGSize(width: 300, height: 150 + ScreenshotPinLayout.controlBarHeight)
        )
        XCTAssertEqual(
            layout.contentSize(forRequestedWidth: 900),
            CGSize(width: 900, height: 450 + ScreenshotPinLayout.controlBarHeight)
        )
    }

    @MainActor
    func testSelectionOverlayPrefersMouseDisplayInsteadOfMainDisplay() {
        let content = ScreenshotSelectionContent(
            displays: [
                .init(
                    id: 101,
                    frame: .init(x: 0, y: 0, width: 1_440, height: 900),
                    pixelSize: .init(width: 2_880, height: 1_800),
                    scaleFactor: 2
                ),
                .init(
                    id: 202,
                    frame: .init(x: 1_440, y: 0, width: 2_560, height: 1_440),
                    pixelSize: .init(width: 2_560, height: 1_440),
                    scaleFactor: 1
                )
            ],
            windows: []
        )

        XCTAssertEqual(
            SelectionOverlayController.preferredDisplayID(
                in: content,
                mouseDisplayID: 202
            ),
            202
        )
        XCTAssertNil(SelectionOverlayController.preferredDisplayID(
            in: content,
            mouseDisplayID: 303
        ))
    }

    func testPinWheelScaleTracksDeltasInRealTimeAndClampsRange() {
        let enlarged = ScreenshotPinLayout.scale(current: 1, wheelDelta: 12, precise: true)
        let reduced = ScreenshotPinLayout.scale(current: 1, wheelDelta: -12, precise: true)

        XCTAssertGreaterThan(enlarged, 1)
        XCTAssertLessThan(reduced, 1)
        XCTAssertEqual(
            ScreenshotPinLayout.scale(current: 8, wheelDelta: 10_000, precise: false),
            8
        )
        XCTAssertEqual(
            ScreenshotPinLayout.scale(current: 0.25, wheelDelta: -10_000, precise: false),
            0.25
        )
    }

    func testPinTrackpadMagnificationScalesInBothDirectionsAndClampsRange() {
        let enlarged = ScreenshotPinLayout.scale(current: 1, magnification: 0.24)
        let reduced = ScreenshotPinLayout.scale(current: 1, magnification: -0.24)

        XCTAssertGreaterThan(enlarged, 1)
        XCTAssertLessThan(reduced, 1)
        XCTAssertEqual(
            ScreenshotPinLayout.scale(current: 8, magnification: 100),
            8
        )
        XCTAssertEqual(
            ScreenshotPinLayout.scale(current: 0.25, magnification: -100),
            0.25
        )
    }

    func testPinKeepsPreferredFrameSizeWhenCaptureMetadataDoesNotMatch() {
        let source = CGSize(width: 1_600, height: 800)

        let matching = ScreenshotPinImageMetrics.initialImageSize(
            sourcePixelSize: source,
            backingScale: 1,
            preferredFrame: CGRect(x: 0, y: 0, width: 1_600, height: 800)
        )
        let mismatched = ScreenshotPinImageMetrics.initialImageSize(
            sourcePixelSize: source,
            backingScale: 1,
            preferredFrame: CGRect(x: 0, y: 0, width: 400, height: 200)
        )

        XCTAssertEqual(matching, CGSize(width: 1_600, height: 800))
        XCTAssertEqual(mismatched, CGSize(width: 400, height: 200))
        XCTAssertEqual(
            ScreenshotPinImageMetrics.samplingMode(
                sourcePixelSize: source,
                renderedPointSize: matching,
                backingScale: 1
            ),
            .nativePixels
        )
        XCTAssertEqual(
            ScreenshotPinImageMetrics.samplingMode(
                sourcePixelSize: source,
                renderedPointSize: CGSize(width: 800, height: 400),
                backingScale: 1
            ),
            .scaled
        )
        XCTAssertEqual(
            ScreenshotPinImageMetrics.samplingMode(
                sourcePixelSize: source,
                renderedPointSize: CGSize(width: 799.5, height: 400),
                backingScale: 2
            ),
            .scaled,
            "相差一个物理像素时不能误用 1:1 的无插值绘制"
        )
    }

    func testScreenshotPixelGeometryAlignsFractionalSelectionToWholePixels() throws {
        let aligned = try XCTUnwrap(ScreenshotPixelGeometry.alignedLocalRect(
            CGRect(x: 100.25, y: 120.25, width: 300.25, height: 200.25),
            displayPointSize: CGSize(width: 1_440, height: 900),
            displayPixelSize: CGSize(width: 2_880, height: 1_800),
            scaleFactor: 2
        ))

        XCTAssertEqual(aligned.origin.x, 100, accuracy: 0.001)
        XCTAssertEqual(aligned.origin.y, 120, accuracy: 0.001)
        XCTAssertEqual(aligned.width, 300.5, accuracy: 0.001)
        XCTAssertEqual(aligned.height, 200.5, accuracy: 0.001)
        XCTAssertEqual(aligned.width * 2, 601, accuracy: 0.001)
        XCTAssertEqual(aligned.height * 2, 401, accuracy: 0.001)
    }

    @MainActor
    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants(of:))
    }

    @MainActor
    func testToolbarConfigurationKeepsCompletionActionsAndHidesDisabledTools() {
        var configuration = ScreenshotFeatureConfiguration()
        configuration.showsPinAction = false
        configuration.showsAnnotationToolbar = false
        let delegate = UXToolbarDelegate()
        let toolbar = SelectionToolbarView(delegate: delegate, configuration: configuration)
        let identifiers = Set(descendants(of: toolbar).compactMap { $0.identifier?.rawValue })
        XCTAssertFalse(identifiers.contains("screenshot.selection.toolbar.pin"))
        XCTAssertFalse(identifiers.contains("screenshot.selection.toolbar.rectangle"))
        XCTAssertTrue(identifiers.contains("screenshot.selection.toolbar.copy"))
        XCTAssertTrue(identifiers.contains("screenshot.selection.toolbar.save"))
    }

    func testFrozenColorSamplerUsesTopLeftRetinaPixelsAndRejectsOutsidePoints() throws {
        let bytes: [UInt8] = [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 12, 34, 56, 255]
        let data = Data(bytes)
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let image = try XCTUnwrap(CGImage(width: 2, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 8,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let display = ScreenshotDisplayDescriptor(id: 1, frame: .init(x: -10, y: -8, width: 1, height: 1),
            pixelSize: .init(width: 2, height: 2), scaleFactor: 2)
        XCTAssertEqual(FrozenScreenshotPixelSampler.color(image: image, display: display, point: .init(x: -9.75, y: -7.75)),
            ScreenshotColor(red: 255, green: 0, blue: 0))
        XCTAssertEqual(FrozenScreenshotPixelSampler.color(image: image, display: display, point: .init(x: -9.25, y: -7.25)),
            ScreenshotColor(red: 12, green: 34, blue: 56))
        XCTAssertNil(FrozenScreenshotPixelSampler.color(image: image, display: display, point: .init(x: -9, y: -8)))
        XCTAssertNil(FrozenScreenshotPixelSampler.color(image: image, display: display, point: .init(x: -10.1, y: -8)))
    }

    func testReferenceOrderMatchesQQVideo() {
        XCTAssertEqual(
            SelectionToolbarItem.referenceOrder,
            [
                .rectangle,
                .ellipse,
                .line,
                .arrow,
                .freehand,
                .highlighter,
                .text,
                .numberedMarker,
                .callout,
                .note,
                .sticker,
                .mosaic,
                .watermark,
                .beautify,
                .scrollingCapture,
                .gifRecording,
                .colorPicker,
                .recognizeText,
                .translate,
                .pin,
                .cancel,
                .save,
                .copy
            ]
        )
        XCTAssertEqual(SelectionToolbarItem.referenceOrder, SelectionToolbarItem.allCases)
    }

    func testTitlesAndObservedShortcutsMatchReferenceVideo() {
        let expected: [(SelectionToolbarItem, String, String?)] = [
            (.rectangle, "矩形", "R"),
            (.ellipse, "圆形", "O"),
            (.line, "直线", "L"),
            (.arrow, "箭头", nil),
            (.freehand, "绘画", nil),
            (.highlighter, "荧光笔", nil),
            (.text, "文本", "T"),
            (.numberedMarker, "数字点", "1"),
            (.callout, "批注", "C"),
            (.note, "备注", "N"),
            (.sticker, "贴纸", nil),
            (.mosaic, "马赛克", nil),
            (.watermark, "水印", nil),
            (.beautify, "美化", nil),
            (.scrollingCapture, "滚动截图", nil),
            (.gifRecording, "GIF 录制", nil),
            (.recognizeText, "文字识别", nil),
            (.translate, "翻译", nil),
            (.pin, "钉至桌面", "P"),
            (.cancel, "取消", "ESC"),
            (.save, "保存", nil),
            (.copy, "拷贝", nil)
        ]

        for (item, title, shortcut) in expected {
            XCTAssertEqual(item.title, title, "\(item) 标题错误")
            XCTAssertEqual(item.shortcut, shortcut, "\(item) 快捷键错误")
        }
    }

    func testQQPrimaryToolbarKeepsCoreActionsVisibleAndMovesExtensionsToOverflow() {
        XCTAssertEqual(
            SelectionToolbarItem.qqPrimaryOrder,
            [
                .rectangle,
                .ellipse,
                .arrow,
                .freehand,
                .text,
                .numberedMarker,
                .callout,
                .mosaic,
                .scrollingCapture,
                .recognizeText,
                .translate,
                .pin,
                .cancel,
                .save,
                .copy
            ]
        )
        XCTAssertEqual(
            Set(SelectionToolbarItem.qqPrimaryOrder + SelectionToolbarItem.qqOverflowOrder),
            Set(SelectionToolbarItem.allCases)
        )
        XCTAssertTrue(Set(SelectionToolbarItem.qqPrimaryOrder).isDisjoint(
            with: Set(SelectionToolbarItem.qqOverflowOrder)
        ))
    }

    func testQQOptionPanelUsesVerifiedWidthsAndCoversEditableCoreTools() {
        XCTAssertEqual(SelectionAnnotationOptions.lineWidths, [3, 6, 9])
        XCTAssertEqual(SelectionAnnotationOptions.fontSizes, [14, 18, 24])
        XCTAssertEqual(SelectionAnnotationOptions.lineWidthRange, 1...30)
        XCTAssertEqual(SelectionAnnotationOptions.fontSizeRange, 8...72)
        XCTAssertEqual(SelectionAnnotationOptions.colors.count, 8)

        let optionItems = SelectionToolbarItem.allCases.filter(\.supportsQQOptions)
        XCTAssertEqual(
            optionItems,
            [.rectangle, .ellipse, .line, .arrow, .freehand, .highlighter,
             .text, .numberedMarker, .callout, .note, .sticker, .mosaic]
        )
    }

    func testStickerCatalogProvidesDistinctRenderableChoices() {
        XCTAssertEqual(SelectionSticker.allCases.count, 6)
        XCTAssertEqual(Set(SelectionSticker.allCases.map(\.rawValue)).count, 6)
        XCTAssertTrue(SelectionSticker.allCases.allSatisfy { !$0.title.isEmpty })
    }

    func testWatermarkCatalogProvidesDistinctPresets() {
        XCTAssertEqual(SelectionWatermark.allCases.count, 4)
        XCTAssertEqual(Set(SelectionWatermark.allCases.map(\.rawValue)).count, 4)
        XCTAssertTrue(SelectionWatermark.allCases.allSatisfy { !$0.title.isEmpty })
    }

    func testBeautifyCatalogProvidesCompleteDistinctPresets() {
        XCTAssertEqual(SelectionBeautifyPreset.allCases.count, 4)
        XCTAssertEqual(Set(SelectionBeautifyPreset.allCases.map(\.rawValue)).count, 4)
        for preset in SelectionBeautifyPreset.allCases {
            XCTAssertFalse(preset.title.isEmpty)
            XCTAssertGreaterThan(preset.style.cornerRadius, 0)
            XCTAssertGreaterThan(preset.style.shadowRadius, 0)
            XCTAssertGreaterThan(preset.style.insets.top, 0)
            XCTAssertGreaterThanOrEqual(preset.style.backgroundGradient.colors.count, 2)
        }
    }

    func testItemsAreGroupedByTheirBehavior() {
        XCTAssertEqual(
            SelectionToolbarItem.referenceOrder.filter { $0.kind == .annotation },
            [.rectangle, .ellipse, .line, .arrow, .freehand, .highlighter,
             .text, .numberedMarker, .callout, .note, .sticker]
        )
        XCTAssertEqual(
            SelectionToolbarItem.referenceOrder.filter { $0.kind == .effect },
            [.mosaic, .watermark, .beautify]
        )
        XCTAssertEqual(
            SelectionToolbarItem.referenceOrder.filter { $0.kind == .captureExtension },
            [.scrollingCapture, .gifRecording]
        )
        XCTAssertEqual(
            SelectionToolbarItem.referenceOrder.filter { $0.kind == .recognition },
            [.colorPicker, .recognizeText, .translate]
        )
        XCTAssertEqual(
            SelectionToolbarItem.referenceOrder.filter { $0.kind == .completion },
            [.pin, .cancel, .save, .copy]
        )
    }

    func testCaptureExtensionItemsFinishSelectionThroughBusinessActions() {
        XCTAssertEqual(
            SelectionToolbarItem.scrollingCapture.selectionCompletionAction,
            .scrollingCapture
        )
        XCTAssertEqual(
            SelectionToolbarItem.gifRecording.selectionCompletionAction,
            .gifRecording
        )
        XCTAssertEqual(
            SelectionToolbarItem.recognizeText.selectionCompletionAction,
            .recognizeText
        )
        XCTAssertEqual(
            SelectionToolbarItem.translate.selectionCompletionAction,
            .translate
        )
    }

    func testToolbarPrefersBelowSelection() {
        let frame = SelectionToolbarLayout.frame(
            selection: CGRect(x: 300, y: 400, width: 500, height: 250),
            toolbarSize: CGSize(width: 420, height: 76),
            in: CGRect(x: 0, y: 0, width: 1200, height: 800)
        )

        XCTAssertEqual(frame.maxY, 392)
        XCTAssertEqual(frame.maxX, 800)
    }

    func testToolbarFallsBackAboveWhenBelowHasNoRoom() {
        let selection = CGRect(x: 100, y: 30, width: 360, height: 180)
        let frame = SelectionToolbarLayout.frame(
            selection: selection,
            toolbarSize: CGSize(width: 420, height: 76),
            in: CGRect(x: 0, y: 0, width: 900, height: 700)
        )

        XCTAssertEqual(frame.minY, selection.maxY + SelectionToolbarLayout.selectionSpacing)
    }

    func testToolbarStaysInsideAllAvailableEdges() {
        let bounds = CGRect(x: 50, y: 80, width: 700, height: 420)
        let size = CGSize(width: 500, height: 76)

        for selection in [
            CGRect(x: -500, y: -300, width: 30, height: 30),
            CGRect(x: 740, y: 490, width: 100, height: 100),
            CGRect(x: 55, y: 90, width: 20, height: 20)
        ] {
            let frame = SelectionToolbarLayout.frame(
                selection: selection,
                toolbarSize: size,
                in: bounds
            )
            XCTAssertGreaterThanOrEqual(frame.minX, bounds.minX + SelectionToolbarLayout.edgeInset)
            XCTAssertLessThanOrEqual(frame.maxX, bounds.maxX - SelectionToolbarLayout.edgeInset)
            XCTAssertGreaterThanOrEqual(frame.minY, bounds.minY + SelectionToolbarLayout.edgeInset)
            XCTAssertLessThanOrEqual(frame.maxY, bounds.maxY - SelectionToolbarLayout.edgeInset)
        }
    }

    func testVeryNarrowBoundsStillPlaceToolbarAtVisibleInset() {
        let bounds = CGRect(x: 20, y: 30, width: 180, height: 160)
        let frame = SelectionToolbarLayout.frame(
            selection: CGRect(x: 40, y: 70, width: 80, height: 30),
            toolbarSize: CGSize(width: 420, height: 76),
            in: bounds
        )

        XCTAssertEqual(frame.minX, bounds.minX + SelectionToolbarLayout.edgeInset)
        XCTAssertGreaterThan(frame.intersection(bounds).width, 0)
        XCTAssertGreaterThan(frame.intersection(bounds).height, 0)
    }
}

@MainActor
private final class UXToolbarDelegate: SelectionToolbarViewDelegate {
    func selectionToolbar(_ toolbar: SelectionToolbarView, didChoose item: SelectionToolbarItem) {}
    func selectionToolbar(_ toolbar: SelectionToolbarView, didChooseSticker value: String) {}
    func selectionToolbar(_ toolbar: SelectionToolbarView, didChooseWatermark value: String) {}
    func selectionToolbar(_ toolbar: SelectionToolbarView, didChooseBeautify preset: SelectionBeautifyPreset) {}
    func selectionToolbar(_ toolbar: SelectionToolbarView, setWindowShadowIncluded included: Bool) {}
    func selectionToolbar(_ toolbar: SelectionToolbarView, didChange options: SelectionAnnotationOptions) {}
}
