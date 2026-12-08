import CoreGraphics
import AppKit
import Foundation
import ImageIO
import ScreenshotFeature
import ScreenshotServiceCore
@preconcurrency import ScreenCaptureKit
import Testing

@Suite("ScreenCaptureEngine")
struct ScreenCaptureEngineTests {
    @Test("准备提示窗口被精确排除，不排除普通窗口和钉图")
    func preparationWindowIsExcludedByExactTitle() {
        #expect(LiveScreenCaptureBackend.excludesPreparationWindow(title: ScreenshotSelectionContent.preparationWindowTitle))
        #expect(!LiveScreenCaptureBackend.excludesPreparationWindow(title: "钉图"))
        #expect(!LiveScreenCaptureBackend.excludesPreparationWindow(title: "其他窗口"))
        #expect(!LiveScreenCaptureBackend.excludesPreparationWindow(title: nil))
    }

    @Test("真实冻结排除准备浮层并保留其下方画面",
          .enabled(if: CGPreflightScreenCaptureAccess(), "需要屏幕录制权限"))
    @MainActor
    func liveFreezeExcludesPreparationSurfaceWithoutRemovingOtherWindows() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main)
        let rect = NSRect(x: screen.visibleFrame.midX - 64, y: screen.visibleFrame.midY - 64, width: 128, height: 128)
        func surface(title: String, color: NSColor) -> NSPanel {
            let panel = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = title
            panel.level = .screenSaver
            panel.hidesOnDeactivate = false
            panel.isOpaque = true
            panel.backgroundColor = color
            panel.hasShadow = false
            panel.orderFrontRegardless()
            panel.displayIfNeeded()
            return panel
        }
        let control = surface(title: "screenshot.audit.control", color: .black)
        let preparation = surface(title: ScreenshotSelectionContent.preparationWindowTitle, color: .red)
        defer { preparation.orderOut(nil); control.orderOut(nil) }
        let backend = LiveScreenCaptureBackend()
        let frozen = try await backend.freezeDisplays(exclusions: .touchDefaults)
        #expect(!frozen.content.windows.contains { $0.title == ScreenshotSelectionContent.preparationWindowTitle })
        let window = try #require(frozen.content.windows.first { $0.id == UInt32(control.windowNumber) })
        let center = CGPoint(x: window.frame.x + window.frame.width / 2, y: window.frame.y + window.frame.height / 2)
        let display = try #require(frozen.content.displays.first {
            CGRect(x: $0.frame.x, y: $0.frame.y, width: $0.frame.width, height: $0.frame.height).contains(center)
        })
        let frame = try #require(frozen.images[display.id]?.image)
        let point = CGRect(x: (center.x - display.frame.x) * display.scaleFactor,
                           y: (center.y - display.frame.y) * display.scaleFactor, width: 1, height: 1)
        let pixel = try #require(frame.cropping(to: point))
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { buffer in
            let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        // 红色准备层被排除，底层黑色控制窗口仍被捕获；不能排除整个宿主应用。
        #expect(bytes[0] < 8 && bytes[1] < 8 && bytes[2] < 8)
    }

    @Test("真实冻结原帧和裁剪保留 Retina 分辨率",
          .enabled(if: CGPreflightScreenCaptureAccess(), "需要屏幕录制权限"))
    func liveFrozenCapturePreservesRetinaResolution() async throws {
        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let fixture = try makeEngineFixture(backend: LiveScreenCaptureBackend())
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let started = ContinuousClock.now
        let frozen = try await fixture.engine.freezeSelectionContent()
        print("冻结全部屏幕耗时：\(started.duration(to: .now))")
        for display in shareable.displays {
            let scale = Double(SCContentFilter(display: display, excludingWindows: []).pointPixelScale)
            let descriptor = try #require(frozen.displays.first { $0.id == display.displayID })
            let frame = try #require(frozen.frozenArtifacts.first { $0.displays.first?.id == display.displayID })
            #expect(frame.pixelSize == .init(width: ceil(display.frame.width * scale), height: ceil(display.frame.height * scale)))
            let artifact = try await fixture.engine.capture(.init(mode: .region,
                target: .region(displayID: display.displayID,
                    rect: .init(x: descriptor.frame.x, y: descriptor.frame.y, width: 583, height: 130)),
                frozenContent: frozen))
            let source = try #require(CGImageSourceCreateWithURL(fixture.root.appendingPathComponent(artifact.relativePath) as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            #expect(image.width == Int(ceil(583 * scale)))
            #expect(image.height == Int(ceil(130 * scale)))
            let frozenSource = try #require(CGImageSourceCreateWithURL(fixture.root.appendingPathComponent(frame.relativePath) as CFURL, nil))
            let frozenImage = try #require(CGImageSourceCreateImageAtIndex(frozenSource, 0, nil))
            let originalCrop = try #require(frozenImage.cropping(to: CGRect(x: 0, y: 0,
                width: ceil(583 * scale), height: ceil(130 * scale))))
            #expect(try nativePixelBytes(image) == nativePixelBytes(originalCrop))
            print("真实冻结截图 display=\(display.displayID) scale=\(scale) crop=\(image.width)×\(image.height)")
        }
    }

    @Test("真实显示器元数据保留 ScreenCaptureKit 的像素倍率",
          .enabled(if: CGPreflightScreenCaptureAccess(), "需要屏幕录制权限"))
    func liveDisplayMetadataPreservesCapturePixelScale() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let snapshot = try await LiveScreenCaptureBackend().availableContent()
        for display in content.displays {
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let scale = Double(filter.pointPixelScale)
            let descriptor = try #require(snapshot.displays.first { $0.id == display.displayID })
            #expect(descriptor.scaleFactor == scale)
            #expect(descriptor.pixelSize == .init(width: ceil(display.frame.width * scale),
                                                 height: ceil(display.frame.height * scale)))
            let crop = try DisplayGeometry.captureGeometry(
                for: .init(x: descriptor.frame.x, y: descriptor.frame.y, width: 583, height: 130),
                on: descriptor)
            #expect(crop.pixelSize == .init(width: ceil(583 * scale), height: ceil(130 * scale)))
        }
    }

    @Test("多屏冻结同时发起捕获")
    func frozenDisplaysCaptureConcurrently() async throws {
        let backend = OverlappingDisplayBackend()
        let fixture = try makeEngineFixture(backend: backend)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let content = try await fixture.engine.freezeSelectionContent()
        #expect(content.frozenArtifacts.count == 2)
        #expect(await backend.maximumConcurrentCaptures == 2)
    }

    @Test("冻结全部屏幕使用单次后端快照")
    func frozenCaptureUsesSingleBackendSnapshot() async throws {
        let backend = RecordingCaptureBackend(snapshot: .init(displays: [
            descriptor(id: 7, frame: .init(x: 0, y: 0, width: 10, height: 8))], windows: []),
            images: [7: solidImage(width: 10, height: 8, red: 1, green: 2, blue: 3)])
        let fixture = try makeEngineFixture(backend: backend)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let content = try await fixture.engine.freezeSelectionContent()
        #expect(await backend.frozenSnapshotRequests == 1)
        #expect(content.frozenArtifacts.count == 1)
    }

    @Test("冻结临时帧不压缩并保留原生像素")
    func frozenFrameUsesUncompressedLosslessStorage() async throws {
        let display = descriptor(id: 7, frame: .init(x: 0, y: 0, width: 10, height: 8), scale: 2)
        let image = verticalBandsImage(width: 20, height: 16, top: (255, 0, 0), bottom: (0, 0, 255))
        let fixture = try makeEngineFixture(backend: RecordingCaptureBackend(
            snapshot: .init(displays: [display], windows: []), images: [7: image]))
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let content = try await fixture.engine.freezeSelectionContent()
        let artifact = try #require(content.frozenArtifacts.first)
        let source = try #require(CGImageSourceCreateWithURL(fixture.root.appendingPathComponent(artifact.relativePath) as CFURL, nil))
        #expect(artifact.uniformTypeIdentifier == "public.tiff")
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        #expect((tiff?[kCGImagePropertyTIFFCompression as String] as? NSNumber)?.intValue == 1)
        #expect((properties[kCGImagePropertyDPIWidth as String] as? NSNumber)?.doubleValue == 144)
        let storedImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(try nativePixelBytes(storedImage) == nativePixelBytes(image))
    }

    @Test("冻结后裁剪不再次访问动态屏幕")
    func frozenCaptureDoesNotRecapture() async throws {
        let display = descriptor(id: 7, frame: .init(x: -10, y: -8, width: 10, height: 8), scale: 2)
        let backend = RecordingCaptureBackend(snapshot: .init(displays: [display], windows: []),
            images: [7: verticalBandsImage(width: 20, height: 16, top: (255, 0, 0), bottom: (0, 0, 255))])
        let fixture = try makeEngineFixture(backend: backend)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let content = try await fixture.engine.freezeSelectionContent()
        let artifact = try await fixture.engine.capture(.init(mode: .region,
            target: .region(displayID: 7, rect: .init(x: -9, y: -7, width: 3, height: 2)),
            frozenContent: content))
        #expect(await backend.recordedPlans.count == 1)
        #expect(artifact.pixelSize == .init(width: 6, height: 4))
        let image = try #require(CGImageSourceCreateWithURL(fixture.root.appendingPathComponent(artifact.relativePath) as CFURL, nil))
        let pixel = rgba(atX: 0, y: 0, in: try #require(CGImageSourceCreateImageAtIndex(image, 0, nil)))
        #expect(pixel.red == 255 && pixel.blue == 0)
    }

    @Test("外接屏选区不读取无关屏原帧且保留像素倍率")
    func externalDisplayCropIgnoresUnselectedFrozenFrame() async throws {
        let internalDisplay = descriptor(id: 1, frame: .init(x: 0, y: 0, width: 10, height: 8), scale: 2)
        let externalDisplay = descriptor(id: 22, frame: .init(x: -10, y: -8, width: 10, height: 8), scale: 2)
        let backend = RecordingCaptureBackend(snapshot: .init(displays: [internalDisplay, externalDisplay], windows: []),
            images: [1: solidImage(width: 20, height: 16, red: 1, green: 2, blue: 3),
                     22: solidImage(width: 20, height: 16, red: 21, green: 50, blue: 93)])
        let fixture = try makeEngineFixture(backend: backend)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let content = try await fixture.engine.freezeSelectionContent()
        let unrelated = try #require(content.frozenArtifacts.first { $0.displays.first?.id == 1 })
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent(unrelated.relativePath))
        let artifact = try await fixture.engine.capture(.init(mode: .region,
            target: .region(displayID: 22, rect: .init(x: -9, y: -7, width: 3, height: 2)), frozenContent: content))
        #expect(artifact.displays.map(\.id) == [22])
        #expect(artifact.pixelSize == .init(width: 6, height: 4))
        let source = try #require(CGImageSourceCreateWithURL(fixture.root.appendingPathComponent(artifact.relativePath) as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(rgba(atX: 0, y: 0, in: image).blue == 93)
    }

    @Test("冻结中途失败清理已写入的原帧")
    func failedFreezeCleansPreviousDisplays() async throws {
        let backend = RecordingCaptureBackend(snapshot: .init(displays: [
            descriptor(id: 1, frame: .init(x: 0, y: 0, width: 10, height: 8)),
            descriptor(id: 2, frame: .init(x: 10, y: 0, width: 10, height: 8))], windows: []),
            images: [1: solidImage(width: 10, height: 8, red: 1, green: 2, blue: 3)])
        let fixture = try makeEngineFixture(backend: backend)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        await #expect(throws: ScreenshotFeatureError.targetUnavailable) { try await fixture.engine.freezeSelectionContent() }
        #expect(recursiveFiles(at: fixture.root).isEmpty)
    }

    @Test("跨屏窗口冻结裁剪复用负坐标和不同缩放的原图")
    func frozenWindowAcrossDisplaysUsesOriginalFrames() async throws {
        let backend = RecordingCaptureBackend(snapshot: .init(displays: [
            descriptor(id: 1, frame: .init(x: -10, y: 0, width: 10, height: 10), scale: 2),
            descriptor(id: 2, frame: .init(x: 0, y: 0, width: 10, height: 10), scale: 1)],
            windows: [.init(id: 55, ownerBundleIdentifier: "example", title: "跨屏", frame: .init(x: -5, y: 0, width: 10, height: 10), isOnScreen: true)]),
            images: [1: solidImage(width: 20, height: 20, red: 255, green: 0, blue: 0),
                2: solidImage(width: 10, height: 10, red: 0, green: 0, blue: 255)])
        let fixture = try makeEngineFixture(backend: backend)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let content = try await fixture.engine.freezeSelectionContent()
        let artifact = try await fixture.engine.capture(.init(mode: .window, target: .window(windowID: 55), windowShadow: .excluded, frozenContent: content))
        #expect(await backend.recordedPlans.count == 2)
        #expect(artifact.pointSize == .init(width: 10, height: 10))
        #expect(artifact.pixelSize == .init(width: 20, height: 20))
        let source = try #require(CGImageSourceCreateWithURL(fixture.root.appendingPathComponent(artifact.relativePath) as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(rgba(atX: 2, y: 2, in: image).red == 255)
        #expect(rgba(atX: 17, y: 2, in: image).blue == 255)
    }

    @Test("冻结清理拒绝通过符号链接删除正式截图")
    func frozenCleanupRejectsSymlinkIntoCaptures() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let captures = root.appendingPathComponent("Captures")
        try FileManager.default.createDirectory(at: captures, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Frozen"), withDestinationURL: captures)
        let id = UUID()
        let original = captures.appendingPathComponent("\(id.uuidString.lowercased()).png")
        try Data("必须保留".utf8).write(to: original)
        let artifact = ScreenshotArtifact(id: id, createdAt: .now, captureMode: .fullScreen,
            relativePath: "Frozen/\(id.uuidString.lowercased()).png", thumbnailRelativePath: nil,
            pointSize: .init(width: 1, height: 1), pixelSize: .init(width: 1, height: 1),
            uniformTypeIdentifier: "public.png", sha256: "fixture", displays: [])
        let store = ScreenshotFileStore(rootURL: root)
        await #expect(throws: ScreenshotFeatureError.targetUnavailable) { try await store.discardFrozenImages([artifact]) }
        #expect(try Data(contentsOf: original) == Data("必须保留".utf8))
    }

    @Test("多屏 fixture 覆盖负坐标与不同缩放布局")
    func mixedScaleFixtureProducesStableLayout() throws {
        struct Fixture: Decodable { let displays: [ScreenshotDisplayDescriptor] }
        let url = try #require(Bundle.module.url(
            forResource: "mixed-scale-displays",
            withExtension: "json",
            subdirectory: "Fixtures"
        ))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))

        let layout = try DisplayGeometry.compositeLayout(for: fixture.displays)

        #expect(layout.pointBounds == .init(x: -1280, y: -200, width: 2792, height: 1224))
        #expect(layout.scaleFactor == 2)
        #expect(layout.pixelSize == .init(width: 5584, height: 2448))
    }

    @Test("区域坐标在负坐标与 Retina 显示器上按像素边界裁剪")
    func regionGeometryClipsAndScales() throws {
        let display = descriptor(
            id: 2,
            frame: .init(x: -100, y: -50, width: 200, height: 100),
            pixels: .init(width: 400, height: 200),
            scale: 2
        )

        let geometry = try DisplayGeometry.captureGeometry(
            for: .init(x: -110.25, y: -40.25, width: 30.5, height: 20.5),
            on: display
        )

        #expect(geometry.globalRect == .init(x: -100, y: -40.5, width: 20.5, height: 21))
        #expect(geometry.sourceRect == .init(x: 0, y: 9.5, width: 20.5, height: 21))
        #expect(geometry.pixelSize == .init(width: 41, height: 42))
    }

    @Test("区域完全位于显示器外时目标不可用")
    func regionOutsideDisplayIsUnavailable() {
        let display = descriptor(id: 1, frame: .init(x: 0, y: 0, width: 100, height: 100))

        #expect(throws: ScreenshotFeatureError.targetUnavailable) {
            try DisplayGeometry.captureGeometry(
                for: .init(x: 120, y: 10, width: 5, height: 5),
                on: display
            )
        }
    }

    @Test("Retina 取色按物理像素对齐并返回中心像素")
    func colorSampleUsesRetinaPixelGeometry() async throws {
        let display = descriptor(
            id: 7,
            frame: .init(x: 100, y: 50, width: 10, height: 8),
            pixels: .init(width: 20, height: 16),
            scale: 2
        )
        let backend = RecordingCaptureBackend(
            snapshot: .init(displays: [display], windows: []),
            images: [7: solidImage(width: 5, height: 5, red: 12, green: 34, blue: 56)]
        )
        let fixture = try makeEngineFixture(backend: backend)

        let sample = try await fixture.engine.sampleColor(.init(
            displayID: 7,
            desktopPoint: .init(x: 102.25, y: 51.75),
            loupePixelDiameter: 5
        ))

        let plan = try #require(await backend.recordedPlans.first)
        #expect(plan.sourceRect == .init(x: 1, y: 0.5, width: 2.5, height: 2.5))
        #expect(plan.pixelSize == .init(width: 5, height: 5))
        #expect(sample.centerPixel == .init(x: 2, y: 2))
        #expect(sample.color == .init(red: 12, green: 34, blue: 56))
        #expect(sample.loupeRGBA.count == 5 * 5 * 4)
    }

    @Test("屏幕边缘取色平移采样框且中心索引保持目标像素")
    func colorSampleClampsAtDisplayEdge() async throws {
        let display = descriptor(
            id: 8,
            frame: .init(x: -10, y: -8, width: 10, height: 8),
            pixels: .init(width: 20, height: 16),
            scale: 2
        )
        let backend = RecordingCaptureBackend(
            snapshot: .init(displays: [display], windows: []),
            images: [8: solidImage(width: 5, height: 5, red: 200, green: 100, blue: 50)]
        )
        let fixture = try makeEngineFixture(backend: backend)

        let sample = try await fixture.engine.sampleColor(.init(
            displayID: 8,
            desktopPoint: .init(x: -0.01, y: -0.01),
            loupePixelDiameter: 5
        ))

        let plan = try #require(await backend.recordedPlans.first)
        #expect(plan.sourceRect == .init(x: 7.5, y: 5.5, width: 2.5, height: 2.5))
        #expect(sample.centerPixel == .init(x: 4, y: 4))
        #expect(sample.color == .init(red: 200, green: 100, blue: 50))
    }

    @Test("Display P3 采样统一转换为标准 sRGB")
    func colorSampleConvertsDisplayP3ToSRGB() async throws {
        let display = descriptor(id: 9, frame: .init(x: 0, y: 0, width: 1, height: 1))
        let components: [CGFloat] = [0.8, 0.4, 0.2, 1]
        let backend = RecordingCaptureBackend(
            snapshot: .init(displays: [display], windows: []),
            images: [9: try p3SolidImage(components: components)]
        )
        let fixture = try makeEngineFixture(backend: backend)
        let sample = try await fixture.engine.sampleColor(.init(
            displayID: 9,
            desktopPoint: .init(x: 0.5, y: 0.5),
            loupePixelDiameter: 1
        ))
        let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let source = try #require(CGColor(colorSpace: p3, components: components))
        let converted = try #require(source.converted(
            to: sRGB,
            intent: .relativeColorimetric,
            options: nil
        )?.components)

        #expect(abs(Int(sample.color.red) - Int((converted[0] * 255).rounded())) <= 1)
        #expect(abs(Int(sample.color.green) - Int((converted[1] * 255).rounded())) <= 1)
        #expect(abs(Int(sample.color.blue) - Int((converted[2] * 255).rounded())) <= 1)
    }

    @Test("窗口捕获使用独立窗口 filter 并控制阴影")
    func windowCaptureUsesDesktopIndependentFilterAndShadowPolicy() async throws {
        let window = ScreenshotWindowDescriptor(
            id: 55,
            ownerBundleIdentifier: "com.example.notes",
            title: "Notes",
            frame: .init(x: 10, y: 10, width: 80, height: 60),
            isOnScreen: true
        )
        let backend = RecordingCaptureBackend(
            snapshot: .init(
                displays: [descriptor(id: 1, frame: .init(x: 0, y: 0, width: 100, height: 100))],
                windows: [window]
            ),
            images: [55: solidImage(width: 80, height: 60, red: 255, green: 0, blue: 0)]
        )
        let fixture = try makeEngineFixture(backend: backend)
        let request = ScreenshotCaptureRequest(
            mode: .window,
            target: .window(windowID: 55),
            windowShadow: .excluded
        )

        _ = try await fixture.engine.capture(request)

        let plans = await backend.recordedPlans
        #expect(plans.count == 1)
        #expect(plans[0].filter == .desktopIndependentWindow(windowID: 55))
        #expect(plans[0].ignoresWindowShadow)
    }

    @Test("全屏只捕获指定 display，不回退主屏")
    func fullScreenUsesExactDisplay() async throws {
        let backend = RecordingCaptureBackend(
            snapshot: .init(
                displays: [
                    descriptor(id: 1, frame: .init(x: 0, y: 0, width: 100, height: 100)),
                    descriptor(id: 2, frame: .init(x: 100, y: 0, width: 100, height: 100))
                ],
                windows: []
            ),
            images: [2: solidImage(width: 100, height: 100, red: 0, green: 255, blue: 0)]
        )
        let fixture = try makeEngineFixture(backend: backend)

        _ = try await fixture.engine.capture(.init(mode: .fullScreen, target: .display(displayID: 2)))

        let plans = await backend.recordedPlans
        #expect(plans.map(\.filter) == [.display(displayID: 2)])
    }

    @Test("指定 display 消失时返回 targetUnavailable")
    func missingDisplayDoesNotFallback() async throws {
        let backend = RecordingCaptureBackend(
            snapshot: .init(
                displays: [descriptor(id: 1, frame: .init(x: 0, y: 0, width: 100, height: 100))],
                windows: []
            ),
            images: [:]
        )
        let fixture = try makeEngineFixture(backend: backend)

        await #expect(throws: ScreenshotFeatureError.targetUnavailable) {
            try await fixture.engine.capture(.init(mode: .fullScreen, target: .display(displayID: 2)))
        }
        #expect(await backend.recordedPlans.isEmpty)
    }

    @Test("多屏合成保留布局、透明空洞和每屏元数据")
    func allDisplaysCompositeHasTransparentHoles() async throws {
        let first = descriptor(id: 1, frame: .init(x: 0, y: 0, width: 100, height: 100))
        let second = descriptor(
            id: 2,
            frame: .init(x: 200, y: 50, width: 100, height: 100),
            pixels: .init(width: 200, height: 200),
            scale: 2
        )
        let backend = RecordingCaptureBackend(
            snapshot: .init(displays: [first, second], windows: []),
            images: [
                1: solidImage(width: 100, height: 100, red: 255, green: 0, blue: 0),
                2: solidImage(width: 200, height: 200, red: 0, green: 0, blue: 255)
            ]
        )
        let fixture = try makeEngineFixture(backend: backend)

        let artifact = try await fixture.engine.capture(.init(
            mode: .allDisplays,
            target: .allDisplays(displayIDs: [1, 2])
        ))
        let imageURL = fixture.root.appendingPathComponent(artifact.relativePath)
        let image = try #require(CGImageSourceCreateWithURL(imageURL as CFURL, nil).flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, nil)
        })

        #expect(artifact.pointSize == .init(width: 300, height: 150))
        #expect(artifact.pixelSize == .init(width: 600, height: 300))
        #expect(artifact.displays == [first, second])
        #expect(alpha(atX: 300, y: 50, in: image) == 0)
        #expect(alpha(atX: 100, y: 100, in: image) == 255)
        #expect(alpha(atX: 500, y: 200, in: image) == 255)
    }

    @Test("所有显示器合成保持每屏图像的上下方向")
    func allDisplaysCompositePreservesVerticalOrientation() async throws {
        let display = descriptor(id: 1, frame: .init(x: 0, y: 0, width: 2, height: 2))
        let source = verticalBandsImage(
            width: 2,
            height: 2,
            top: (red: 255, green: 0, blue: 0),
            bottom: (red: 0, green: 0, blue: 255)
        )
        let backend = RecordingCaptureBackend(
            snapshot: .init(displays: [display], windows: []),
            images: [1: source]
        )
        let fixture = try makeEngineFixture(backend: backend)

        let artifact = try await fixture.engine.capture(.init(
            mode: .allDisplays,
            target: .allDisplays(displayIDs: [1])
        ))
        let imageURL = fixture.root.appendingPathComponent(artifact.relativePath)
        let composite = try #require(CGImageSourceCreateWithURL(imageURL as CFURL, nil).flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, nil)
        })

        #expect(rgba(atX: 0, y: 0, in: composite) == rgba(atX: 0, y: 0, in: source))
        #expect(rgba(atX: 0, y: 1, in: composite) == rgba(atX: 0, y: 1, in: source))
        #expect(rgba(atX: 0, y: 0, in: composite) != rgba(atX: 0, y: 1, in: composite))
    }

    @Test("主程序与截图工具窗口排除，但钉图作为应用窗口例外保留")
    func touchWindowsAreExcludedWhilePinnedWindowsAreExcepted() async throws {
        let backend = RecordingCaptureBackend(
            snapshot: .init(
                displays: [descriptor(id: 1, frame: .init(x: 0, y: 0, width: 10, height: 10))],
                windows: []
            ),
            images: [1: solidImage(width: 10, height: 10, red: 0, green: 0, blue: 0)]
        )
        let fixture = try makeEngineFixture(
            backend: backend,
            exclusions: .init(
                applicationBundleIdentifiers: ["me.touch.launcher"],
                serviceBundleIdentifiers: ["me.touch.launcher.ScreenshotService"],
                thumbnailWindowIDs: [101],
                editorWindowIDs: [102],
                pinnedWindowIDs: [103, 104],
                pinnedWindowTitles: ["钉图"]
            )
        )

        _ = try await fixture.engine.capture(.init(mode: .fullScreen, target: .display(displayID: 1)))

        let plan = try #require(await backend.recordedPlans.first)
        #expect(Set(plan.excludedApplicationBundleIdentifiers) == [
            "me.touch.launcher", "me.touch.launcher.ScreenshotService"
        ])
        #expect(Set(plan.excludedWindowIDs) == [101, 102])
        #expect(Set(plan.exceptedWindowIDs) == [103, 104])
        #expect(Set(plan.exceptedWindowTitles) == ["钉图"])
    }

    @Test("标注通过捕获引擎写入最终截图产物")
    func annotationsAreRenderedIntoStoredArtifact() async throws {
        let display = descriptor(id: 1, frame: .init(x: 0, y: 0, width: 20, height: 20))
        let backend = RecordingCaptureBackend(
            snapshot: .init(displays: [display], windows: []),
            images: [1: solidImage(width: 20, height: 20, red: 255, green: 255, blue: 255)]
        )
        let fixture = try makeEngineFixture(backend: backend)
        let annotation = ScreenshotAnnotation(
            kind: .line,
            points: [.init(x: 2, y: 2), .init(x: 18, y: 2)],
            style: .init(color: .red, lineWidth: 3)
        )

        let artifact = try await fixture.engine.capture(.init(
            mode: .fullScreen,
            target: .display(displayID: 1),
            annotations: [annotation]
        ))

        let artifactURL = fixture.root.appendingPathComponent(artifact.relativePath)
        let source = try #require(CGImageSourceCreateWithURL(artifactURL as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let markedPixel = rgba(atX: 10, y: 2, in: image)
        #expect(markedPixel.red > 200)
        #expect(markedPixel.green < 100)
        #expect(markedPixel.blue < 100)
    }

    @Test("美化后的产物同时记录扩展后的 point 与 pixel 尺寸")
    func beautifyUpdatesStoredArtifactDimensions() async throws {
        let display = descriptor(
            id: 1,
            frame: .init(x: 0, y: 0, width: 40, height: 20),
            pixels: .init(width: 80, height: 40),
            scale: 2
        )
        let backend = RecordingCaptureBackend(
            snapshot: .init(displays: [display], windows: []),
            images: [1: solidImage(width: 80, height: 40, red: 255, green: 255, blue: 255)]
        )
        let fixture = try makeEngineFixture(backend: backend)
        let beautify = ScreenshotAnnotation(
            kind: .beautify,
            points: [.init(x: 0, y: 0), .init(x: 40, y: 20)],
            style: .init(color: .red, lineWidth: 1),
            beautify: .init(
                cornerRadius: 6,
                shadowRadius: 4,
                shadowOpacity: 0.2,
                shadowOffsetX: 0,
                shadowOffsetY: 2,
                insets: .init(top: 5, right: 10, bottom: 15, left: 20),
                backgroundGradient: .init(
                    colors: [
                        .init(red: 0.2, green: 0.3, blue: 0.8),
                        .init(red: 0.2, green: 0.8, blue: 0.7)
                    ],
                    angleDegrees: 0
                )
            )
        )

        let artifact = try await fixture.engine.capture(.init(
            mode: .fullScreen,
            target: .display(displayID: 1),
            annotations: [beautify]
        ))

        #expect(artifact.pointSize == .init(width: 70, height: 40))
        #expect(artifact.pixelSize == .init(width: 140, height: 80))
    }

    @Test("裁剪后的产物同时记录裁剪后的 point 与 Retina pixel 尺寸")
    func cropUpdatesStoredArtifactDimensions() async throws {
        let display = descriptor(
            id: 1,
            frame: .init(x: 0, y: 0, width: 100, height: 80),
            pixels: .init(width: 200, height: 160),
            scale: 2
        )
        let backend = RecordingCaptureBackend(
            snapshot: .init(displays: [display], windows: []),
            images: [1: solidImage(width: 200, height: 160, red: 255, green: 255, blue: 255)]
        )
        let fixture = try makeEngineFixture(backend: backend)
        let crop = ScreenshotAnnotation(
            kind: .crop,
            points: [.init(x: 20, y: 10), .init(x: 80, y: 60)],
            style: .init(color: .red, lineWidth: 1)
        )

        let artifact = try await fixture.engine.capture(.init(
            mode: .fullScreen,
            target: .display(displayID: 1),
            annotations: [crop]
        ))

        #expect(artifact.pointSize == .init(width: 60, height: 50))
        #expect(artifact.pixelSize == .init(width: 120, height: 100))

        let artifactURL = fixture.root.appendingPathComponent(artifact.relativePath)
        let source = try #require(CGImageSourceCreateWithURL(artifactURL as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 120)
        #expect(image.height == 100)
    }

    @Test("取消会停止捕获且不会写文件或记录历史")
    func cancellationDoesNotCreateArtifactOrHistory() async throws {
        let display = descriptor(id: 1, frame: .init(x: 0, y: 0, width: 10, height: 10))
        let backend = SuspendedCaptureBackend(snapshot: .init(displays: [display], windows: []))
        let recorder = ArtifactRecorder()
        let fixture = try makeEngineFixture(backend: backend, recorder: recorder)
        let task = Task {
            try await fixture.engine.capture(.init(mode: .fullScreen, target: .display(displayID: 1)))
        }
        await backend.waitUntilCaptureStarted()

        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        #expect(await recorder.artifacts.isEmpty)
        let captures = fixture.root.appendingPathComponent("Captures", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: captures.path)) ?? []
        #expect(files.isEmpty)
    }

    @Test("原子写入完成时收到取消会回滚文件且不记录历史")
    func cancellationAfterAtomicWriteRollsBackArtifactAndHistory() async throws {
        let display = descriptor(id: 1, frame: .init(x: 0, y: 0, width: 10, height: 10))
        let backend = RecordingCaptureBackend(
            snapshot: .init(displays: [display], windows: []),
            images: [1: solidImage(width: 10, height: 10, red: 255, green: 0, blue: 0)]
        )
        let recorder = ArtifactRecorder()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TouchEngineTests-\(UUID().uuidString)", isDirectory: true)
        let store = ScreenshotFileStore(rootURL: root, writer: CancellingAtomicWriter())
        let engine = ScreenCaptureEngine(
            backend: backend,
            fileStore: store,
            artifactRecorder: recorder
        )
        let task = Task {
            try await engine.capture(.init(mode: .fullScreen, target: .display(displayID: 1)))
        }

        await #expect(throws: CancellationError.self) { try await task.value }

        #expect(await recorder.artifacts.isEmpty)
        #expect(recursiveFiles(at: root).isEmpty)
    }
}

private struct EngineFixture {
    let root: URL
    let engine: ScreenCaptureEngine
}

private func makeEngineFixture(
    backend: any ScreenCaptureBackend,
    exclusions: ScreenshotCaptureExclusions = .touchDefaults,
    recorder: any ScreenshotArtifactRecording = NullScreenshotArtifactRecorder()
) throws -> EngineFixture {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("TouchEngineTests-\(UUID().uuidString)", isDirectory: true)
    let store = ScreenshotFileStore(rootURL: root)
    return EngineFixture(
        root: root,
        engine: ScreenCaptureEngine(
            backend: backend,
            fileStore: store,
            exclusions: exclusions,
            artifactRecorder: recorder
        )
    )
}

private actor RecordingCaptureBackend: ScreenCaptureBackend {
    let snapshot: ScreenCaptureContentSnapshot
    let images: [UInt32: CGImage]
    private(set) var recordedPlans: [ScreenCapturePlan] = []
    private(set) var frozenSnapshotRequests = 0

    init(snapshot: ScreenCaptureContentSnapshot, images: [UInt32: CGImage]) {
        self.snapshot = snapshot
        self.images = images
    }

    func availableContent() async throws -> ScreenCaptureContentSnapshot { snapshot }

    func freezeDisplays(exclusions: ScreenshotCaptureExclusions) async throws -> (
        content: ScreenCaptureContentSnapshot, images: [UInt32: CapturedScreenImage]
    ) {
        frozenSnapshotRequests += 1
        var frames: [UInt32: CapturedScreenImage] = [:]
        for display in snapshot.displays {
            frames[display.id] = try await capture(.init(filter: .display(displayID: display.id),
                sourceRect: .init(x: 0, y: 0, width: display.frame.width, height: display.frame.height),
                pixelSize: display.pixelSize, excludedApplicationBundleIdentifiers: exclusions.allBundleIdentifiers,
                excludedWindowIDs: exclusions.allWindowIDs, ignoresWindowShadow: true,
                exceptedWindowIDs: exclusions.allExceptedWindowIDs, exceptedWindowTitles: exclusions.allExceptedWindowTitles))
        }
        return (snapshot, frames)
    }

    func capture(_ plan: ScreenCapturePlan) async throws -> CapturedScreenImage {
        recordedPlans.append(plan)
        let id: UInt32
        switch plan.filter {
        case let .display(displayID): id = displayID
        case let .desktopIndependentWindow(windowID): id = windowID
        }
        guard let image = images[id] else { throw ScreenshotFeatureError.targetUnavailable }
        return CapturedScreenImage(image: image)
    }
}

private actor OverlappingDisplayBackend: ScreenCaptureBackend {
    private var activeCaptures = 0
    private(set) var maximumConcurrentCaptures = 0

    func availableContent() async throws -> ScreenCaptureContentSnapshot {
        .init(displays: [descriptor(id: 1, frame: .init(x: 0, y: 0, width: 10, height: 8)),
                         descriptor(id: 2, frame: .init(x: 10, y: 0, width: 10, height: 8))], windows: [])
    }

    func capture(_ plan: ScreenCapturePlan) async throws -> CapturedScreenImage {
        activeCaptures += 1
        maximumConcurrentCaptures = max(maximumConcurrentCaptures, activeCaptures)
        defer { activeCaptures -= 1 }
        try await Task.sleep(for: .milliseconds(100))
        return .init(image: solidImage(width: 10, height: 8, red: 1, green: 2, blue: 3))
    }
}

private actor SuspendedCaptureBackend: ScreenCaptureBackend {
    let snapshot: ScreenCaptureContentSnapshot
    private var started = false

    init(snapshot: ScreenCaptureContentSnapshot) { self.snapshot = snapshot }

    func availableContent() async throws -> ScreenCaptureContentSnapshot { snapshot }

    func capture(_ plan: ScreenCapturePlan) async throws -> CapturedScreenImage {
        started = true
        try await Task.sleep(for: .seconds(60))
        throw CancellationError()
    }

    func waitUntilCaptureStarted() async {
        while !started { await Task.yield() }
    }
}

private actor ArtifactRecorder: ScreenshotArtifactRecording {
    private(set) var artifacts: [ScreenshotArtifact] = []
    func record(_ artifact: ScreenshotArtifact) async throws { artifacts.append(artifact) }
}

private struct CancellingAtomicWriter: ScreenshotAtomicWriting {
    func write(
        _ data: Data,
        to destinationURL: URL,
        replacingExisting: Bool
    ) throws {
        try data.write(to: destinationURL, options: .atomic)
        withUnsafeCurrentTask { task in
            task?.cancel()
        }
    }
}

private func recursiveFiles(at root: URL) -> [URL] {
    guard let enumerator = FileManager.default.enumerator(
        at: root,
        includingPropertiesForKeys: nil
    ) else { return [] }
    return enumerator.compactMap { $0 as? URL }.filter { url in
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
    }
}

private func descriptor(
    id: UInt32,
    frame: ScreenshotRect,
    pixels: ScreenshotSize? = nil,
    scale: Double = 1
) -> ScreenshotDisplayDescriptor {
    .init(
        id: id,
        frame: frame,
        pixelSize: pixels ?? .init(width: frame.width * scale, height: frame.height * scale),
        scaleFactor: scale
    )
}

private func solidImage(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(red: CGFloat(red) / 255, green: CGFloat(green) / 255, blue: CGFloat(blue) / 255, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

private func p3SolidImage(components: [CGFloat]) throws -> CGImage {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let context = try #require(CGContext(
        data: nil,
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(try #require(CGColor(colorSpace: colorSpace, components: components)))
    context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
    return try #require(context.makeImage())
}

/// 将两张图片转换至相同的 sRGB RGBA 表示，逐像素检查裁剪、渲染和 PNG 存储没有改变内容。
private func nativePixelBytes(_ image: CGImage) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    try bytes.withUnsafeMutableBytes { buffer in
        let context = try #require(CGContext(data: buffer.baseAddress, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }
    return bytes
}

private func verticalBandsImage(
    width: Int,
    height: Int,
    top: (red: UInt8, green: UInt8, blue: UInt8),
    bottom: (red: UInt8, green: UInt8, blue: UInt8)
) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(
        red: CGFloat(bottom.red) / 255,
        green: CGFloat(bottom.green) / 255,
        blue: CGFloat(bottom.blue) / 255,
        alpha: 1
    )
    context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
    context.setFillColor(
        red: CGFloat(top.red) / 255,
        green: CGFloat(top.green) / 255,
        blue: CGFloat(top.blue) / 255,
        alpha: 1
    )
    context.fill(CGRect(x: 0, y: height / 2, width: width, height: height - height / 2))
    return context.makeImage()!
}

private func alpha(atX x: Int, y: Int, in image: CGImage) -> UInt8 {
    rgba(atX: x, y: y, in: image).alpha
}

private func rgba(atX x: Int, y: Int, in image: CGImage) -> (
    red: UInt8,
    green: UInt8,
    blue: UInt8,
    alpha: UInt8
) {
    var pixel = [UInt8](repeating: 0, count: 4)
    let context = CGContext(
        data: &pixel,
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.draw(image, in: CGRect(x: -x, y: -(image.height - y - 1), width: image.width, height: image.height))
    return (red: pixel[0], green: pixel[1], blue: pixel[2], alpha: pixel[3])
}
