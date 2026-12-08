import CoreGraphics
import Foundation
import ScreenshotFeature
@preconcurrency import ScreenCaptureKit

public struct ScreenCaptureContentSnapshot: Equatable, Sendable {
    public let displays: [ScreenshotDisplayDescriptor]
    public let windows: [ScreenshotWindowDescriptor]

    public init(
        displays: [ScreenshotDisplayDescriptor],
        windows: [ScreenshotWindowDescriptor]
    ) {
        self.displays = displays
        self.windows = windows
    }
}

public enum ScreenCaptureFilterPlan: Equatable, Sendable {
    case display(displayID: UInt32)
    case desktopIndependentWindow(windowID: UInt32)
}

public struct ScreenCapturePlan: Equatable, Sendable {
    public let filter: ScreenCaptureFilterPlan
    public let sourceRect: ScreenshotRect?
    public let pixelSize: ScreenshotSize
    public let excludedApplicationBundleIdentifiers: [String]
    public let excludedWindowIDs: [UInt32]
    public let exceptedWindowIDs: [UInt32]
    public let exceptedWindowTitles: [String]
    public let ignoresWindowShadow: Bool

    public init(
        filter: ScreenCaptureFilterPlan,
        sourceRect: ScreenshotRect?,
        pixelSize: ScreenshotSize,
        excludedApplicationBundleIdentifiers: [String],
        excludedWindowIDs: [UInt32],
        ignoresWindowShadow: Bool,
        exceptedWindowIDs: [UInt32] = [],
        exceptedWindowTitles: [String] = []
    ) {
        self.filter = filter
        self.sourceRect = sourceRect
        self.pixelSize = pixelSize
        self.excludedApplicationBundleIdentifiers = excludedApplicationBundleIdentifiers
        self.excludedWindowIDs = excludedWindowIDs
        self.exceptedWindowIDs = exceptedWindowIDs
        self.exceptedWindowTitles = exceptedWindowTitles
        self.ignoresWindowShadow = ignoresWindowShadow
    }
}

public struct CapturedScreenImage: @unchecked Sendable {
    public let image: CGImage

    public init(image: CGImage) {
        self.image = image
    }
}

public protocol ScreenCaptureBackend: Sendable {
    func availableContent() async throws -> ScreenCaptureContentSnapshot
    func capture(_ plan: ScreenCapturePlan) async throws -> CapturedScreenImage
    func freezeDisplays(exclusions: ScreenshotCaptureExclusions) async throws -> (
        content: ScreenCaptureContentSnapshot, images: [UInt32: CapturedScreenImage]
    )
}

extension ScreenCaptureBackend {
    public func freezeDisplays(exclusions: ScreenshotCaptureExclusions) async throws -> (
        content: ScreenCaptureContentSnapshot, images: [UInt32: CapturedScreenImage]
    ) {
        let content = try await availableContent()
        let images = try await withThrowingTaskGroup(of: (UInt32, CapturedScreenImage).self) { group in
            for display in content.displays {
                group.addTask {
                    try Task.checkCancellation()
                    return (display.id, try await self.capture(frozenDisplayPlan(display, exclusions: exclusions)))
                }
            }
            var images: [UInt32: CapturedScreenImage] = [:]
            for try await (id, image) in group { images[id] = image }
            return images
        }
        return (content, images)
    }
}

private func frozenDisplayPlan(
    _ display: ScreenshotDisplayDescriptor, exclusions: ScreenshotCaptureExclusions
) -> ScreenCapturePlan {
    .init(filter: .display(displayID: display.id),
          sourceRect: .init(x: 0, y: 0, width: display.frame.width, height: display.frame.height),
          pixelSize: display.pixelSize, excludedApplicationBundleIdentifiers: exclusions.allBundleIdentifiers,
          excludedWindowIDs: exclusions.allWindowIDs, ignoresWindowShadow: true,
          exceptedWindowIDs: exclusions.allExceptedWindowIDs, exceptedWindowTitles: exclusions.allExceptedWindowTitles)
}

public struct ScreenshotCaptureExclusions: Equatable, Sendable {
    public var applicationBundleIdentifiers: Set<String>
    public var serviceBundleIdentifiers: Set<String>
    public var thumbnailWindowIDs: Set<UInt32>
    public var editorWindowIDs: Set<UInt32>
    public var pinnedWindowIDs: Set<UInt32>
    public var pinnedWindowTitles: Set<String>

    public init(
        applicationBundleIdentifiers: Set<String> = [],
        serviceBundleIdentifiers: Set<String> = [],
        thumbnailWindowIDs: Set<UInt32> = [],
        editorWindowIDs: Set<UInt32> = [],
        pinnedWindowIDs: Set<UInt32> = [],
        pinnedWindowTitles: Set<String> = []
    ) {
        self.applicationBundleIdentifiers = applicationBundleIdentifiers
        self.serviceBundleIdentifiers = serviceBundleIdentifiers
        self.thumbnailWindowIDs = thumbnailWindowIDs
        self.editorWindowIDs = editorWindowIDs
        self.pinnedWindowIDs = pinnedWindowIDs
        self.pinnedWindowTitles = pinnedWindowTitles
    }

    public static let touchDefaults = ScreenshotCaptureExclusions(
        applicationBundleIdentifiers: [],
        serviceBundleIdentifiers: ["me.touch.launcher.ScreenshotService"],
        pinnedWindowTitles: ["钉图"]
    )

    public var allBundleIdentifiers: [String] {
        applicationBundleIdentifiers.union(serviceBundleIdentifiers).sorted()
    }

    public var allWindowIDs: [UInt32] {
        thumbnailWindowIDs.union(editorWindowIDs).sorted()
    }

    public var allExceptedWindowIDs: [UInt32] {
        pinnedWindowIDs.sorted()
    }

    public var allExceptedWindowTitles: [String] {
        pinnedWindowTitles.sorted()
    }
}

public protocol ScreenshotArtifactRecording: Sendable {
    func record(_ artifact: ScreenshotArtifact) async throws
}

public struct NullScreenshotArtifactRecorder: ScreenshotArtifactRecording {
    public init() {}
    public func record(_ artifact: ScreenshotArtifact) async throws {}
}

public actor ScreenCaptureEngine {
    private struct CaptureOutput {
        let image: CGImage
        let pointSize: ScreenshotSize
        let displays: [ScreenshotDisplayDescriptor]
        let annotationOffset: ScreenshotAnnotationPoint
        init(image: CGImage, pointSize: ScreenshotSize, displays: [ScreenshotDisplayDescriptor],
             annotationOffset: ScreenshotAnnotationPoint = .init(x: 0, y: 0)) {
            self.image = image; self.pointSize = pointSize; self.displays = displays
            self.annotationOffset = annotationOffset
        }
    }

    private let backend: any ScreenCaptureBackend
    private let fileStore: ScreenshotFileStore
    private let exclusions: ScreenshotCaptureExclusions
    private let artifactRecorder: any ScreenshotArtifactRecording
    private let annotationRenderer: AnnotationRenderer

    public init(
        backend: any ScreenCaptureBackend = LiveScreenCaptureBackend(),
        fileStore: ScreenshotFileStore,
        exclusions: ScreenshotCaptureExclusions = .touchDefaults,
        artifactRecorder: any ScreenshotArtifactRecording = NullScreenshotArtifactRecorder(),
        annotationRenderer: AnnotationRenderer = AnnotationRenderer()
    ) {
        self.backend = backend
        self.fileStore = fileStore
        self.exclusions = exclusions
        self.artifactRecorder = artifactRecorder
        self.annotationRenderer = annotationRenderer
    }

    public func capture(_ request: ScreenshotCaptureRequest) async throws -> ScreenshotArtifact {
        if request.delay.rawValue > 0 {
            try await Task.sleep(for: .seconds(request.delay.rawValue))
        }
        try Task.checkCancellation()

        let output: CaptureOutput
        if let frozen = request.frozenContent {
            output = try await captureFrozen(request, content: frozen)
        } else {
            let content = try await backend.availableContent()
            switch request.target {
            case .interactive:
                throw ScreenshotFeatureError.targetUnavailable
            case let .region(displayID, rect):
                output = try await captureRegion(rect, displayID: displayID, content: content)
            case let .window(windowID):
                output = try await captureWindow(
                    windowID,
                    shadow: request.windowShadow,
                    content: content
                )
            case let .display(displayID):
                output = try await captureDisplay(displayID, content: content)
            case let .allDisplays(displayIDs):
                output = try await captureAllDisplays(displayIDs, content: content)
            }

        }
        try Task.checkCancellation()
        let annotations = request.annotations.map { annotation in
            var shifted = annotation
            shifted.points = annotation.points.map { .init(x: $0.x + output.annotationOffset.x, y: $0.y + output.annotationOffset.y) }
            return shifted
        }
        let renderedImage = try annotationRenderer.render(
            image: output.image,
            pointSize: output.pointSize,
            annotations: annotations
        )
        let artifact = try await fileStore.store(
            image: renderedImage,
            request: request,
            pointSize: annotationRenderer.outputPointSize(
                source: output.pointSize,
                annotations: request.annotations
            ),
            displays: output.displays
        )
        try Task.checkCancellation()
        try await artifactRecorder.record(artifact)
        return artifact
    }

    public func freezeSelectionContent() async throws -> ScreenshotSelectionContent {
        let frozen = try await backend.freezeDisplays(exclusions: exclusions)
        let snapshot = frozen.content
        guard !snapshot.displays.isEmpty else { throw ScreenshotFeatureError.noDisplayAvailable }
        var artifacts: [ScreenshotArtifact] = []
        do {
            for display in snapshot.displays {
                try Task.checkCancellation()
                guard let frame = frozen.images[display.id] else { throw ScreenshotFeatureError.targetUnavailable }
                artifacts.append(try await fileStore.storeFrozenImage(image: frame.image, display: display))
            }
            try Task.checkCancellation()
            return .init(displays: snapshot.displays, windows: snapshot.windows, frozenArtifacts: artifacts)
        } catch {
            do { try await fileStore.discardFrozenImages(artifacts) }
            catch { NSLog("清理冻结帧失败：%@", String(describing: error)) }
            throw error
        }
    }

    private func captureFrozen(_ request: ScreenshotCaptureRequest, content: ScreenshotSelectionContent) async throws -> CaptureOutput {
        let selectedDisplays: [ScreenshotDisplayDescriptor]
        var crop: ScreenshotRect?
        switch request.target {
        case .interactive: throw ScreenshotFeatureError.targetUnavailable
        case let .region(id, rect):
            selectedDisplays = content.displays.filter { $0.id == id }
            crop = rect
        case let .display(id): selectedDisplays = content.displays.filter { $0.id == id }
        case let .allDisplays(ids): selectedDisplays = content.displays.filter { ids.isEmpty || ids.contains($0.id) }
        case let .window(id):
            guard let windowRect = content.windowSelectionRect(id: id, shadow: request.windowShadow) else {
                throw ScreenshotFeatureError.targetUnavailable
            }
            crop = windowRect
            selectedDisplays = content.displays.filter { intersects($0.frame, windowRect) }
        }
        guard !selectedDisplays.isEmpty else { throw ScreenshotFeatureError.targetUnavailable }
        let selectedIDs = Set(selectedDisplays.map(\.id))
        var images: [UInt32: CGImage] = [:]
        for artifact in content.frozenArtifacts {
            guard let display = artifact.displays.first, selectedIDs.contains(display.id) else { continue }
            guard content.displays.contains(display) else {
                throw ScreenshotFeatureError.targetUnavailable
            }
            images[display.id] = try await fileStore.loadFrozenImage(artifact).image
        }
        let layout = try DisplayGeometry.compositeLayout(for: selectedDisplays)
        let composite: CGImage
        if selectedDisplays.count == 1, let image = images[selectedDisplays[0].id] { composite = image }
        else { composite = try compose(images: images, layout: layout) }
        if let crop {
            let virtualDisplay = ScreenshotDisplayDescriptor(id: 0, frame: layout.pointBounds,
                pixelSize: layout.pixelSize, scaleFactor: layout.scaleFactor)
            let geometry = try DisplayGeometry.captureGeometry(for: crop, on: virtualDisplay)
            let r = geometry.sourceRect
            guard let image = composite.cropping(to: CGRect(x: r.x * layout.scaleFactor, y: r.y * layout.scaleFactor,
                width: geometry.pixelSize.width, height: geometry.pixelSize.height)) else { throw ScreenshotFeatureError.encodingFailed }
            return .init(image: image, pointSize: .init(width: geometry.globalRect.width, height: geometry.globalRect.height),
                displays: selectedDisplays, annotationOffset: .init(x: crop.x - geometry.globalRect.x, y: crop.y - geometry.globalRect.y))
        }
        return .init(image: composite, pointSize: .init(width: layout.pointBounds.width, height: layout.pointBounds.height), displays: selectedDisplays)
    }

    public func availableSelectionContent() async throws -> ScreenshotSelectionContent {
        let content = try await backend.availableContent()
        return ScreenshotSelectionContent(
            displays: content.displays,
            windows: content.windows
        )
    }

    /// 通过 ScreenCaptureKit 后端采集鼠标附近的小块物理像素，并统一转换为标准 sRGB RGBA8。
    /// 该路径只返回内存数据，不会创建截图文件或历史记录。
    public func sampleColor(
        _ request: ScreenshotColorSampleRequest
    ) async throws -> ScreenshotColorSample {
        try Task.checkCancellation()
        let content = try await backend.availableContent()
        let display = try requireDisplay(request.displayID, in: content)
        let geometry = try colorSampleGeometry(for: request, on: display)
        let captured = try await backend.capture(displayPlan(
            for: display,
            sourceRect: geometry.sourceRect,
            pixelSize: geometry.pixelSize
        ))
        try Task.checkCancellation()

        let width = Int(geometry.pixelSize.width)
        let height = Int(geometry.pixelSize.height)
        let rgba = try standardSRGBBytes(from: captured.image, width: width, height: height)
        let centerX = Int(geometry.centerPixel.x)
        let centerY = Int(geometry.centerPixel.y)
        let offset = ((centerY * width) + centerX) * 4
        guard offset >= 0, offset + 3 < rgba.count else {
            throw ScreenshotFeatureError.encodingFailed
        }

        return ScreenshotColorSample(
            color: .init(
                red: rgba[offset],
                green: rgba[offset + 1],
                blue: rgba[offset + 2],
                alpha: rgba[offset + 3]
            ),
            loupeRGBA: Data(rgba),
            loupePixelSize: geometry.pixelSize,
            centerPixel: geometry.centerPixel
        )
    }

    private func captureRegion(
        _ rect: ScreenshotRect,
        displayID: UInt32,
        content: ScreenCaptureContentSnapshot
    ) async throws -> CaptureOutput {
        let display = try requireDisplay(displayID, in: content)
        let geometry = try DisplayGeometry.captureGeometry(for: rect, on: display)
        let plan = displayPlan(
            for: display,
            sourceRect: geometry.sourceRect,
            pixelSize: geometry.pixelSize
        )
        let captured = try await backend.capture(plan)
        return CaptureOutput(
            image: captured.image,
            pointSize: .init(width: geometry.globalRect.width, height: geometry.globalRect.height),
            displays: [display]
        )
    }

    private func captureWindow(
        _ windowID: UInt32,
        shadow: ScreenshotWindowShadow,
        content: ScreenCaptureContentSnapshot
    ) async throws -> CaptureOutput {
        guard !exclusions.allWindowIDs.contains(windowID),
              let window = content.windows.first(where: { $0.id == windowID && $0.isOnScreen }),
              !(window.ownerBundleIdentifier.map(exclusions.allBundleIdentifiers.contains) ?? false) else {
            throw ScreenshotFeatureError.targetUnavailable
        }
        let scale = content.displays
            .filter { intersects($0.frame, window.frame) }
            .map(\.scaleFactor)
            .max() ?? 1
        let plan = ScreenCapturePlan(
            filter: .desktopIndependentWindow(windowID: windowID),
            sourceRect: nil,
            pixelSize: .init(
                width: ceil(window.frame.width * scale),
                height: ceil(window.frame.height * scale)
            ),
            excludedApplicationBundleIdentifiers: exclusions.allBundleIdentifiers,
            excludedWindowIDs: exclusions.allWindowIDs,
            ignoresWindowShadow: shadow == .excluded,
            exceptedWindowIDs: exclusions.allExceptedWindowIDs,
            exceptedWindowTitles: exclusions.allExceptedWindowTitles
        )
        let captured = try await backend.capture(plan)
        return CaptureOutput(
            image: captured.image,
            pointSize: .init(width: window.frame.width, height: window.frame.height),
            displays: content.displays.filter { intersects($0.frame, window.frame) }
        )
    }

    private func captureDisplay(
        _ displayID: UInt32,
        content: ScreenCaptureContentSnapshot
    ) async throws -> CaptureOutput {
        let display = try requireDisplay(displayID, in: content)
        let plan = displayPlan(
            for: display,
            sourceRect: .init(x: 0, y: 0, width: display.frame.width, height: display.frame.height),
            pixelSize: display.pixelSize
        )
        let captured = try await backend.capture(plan)
        return CaptureOutput(
            image: captured.image,
            pointSize: .init(width: display.frame.width, height: display.frame.height),
            displays: [display]
        )
    }

    private func captureAllDisplays(
        _ requestedIDs: [UInt32],
        content: ScreenCaptureContentSnapshot
    ) async throws -> CaptureOutput {
        let ids = requestedIDs.isEmpty ? content.displays.map(\.id) : requestedIDs
        guard !ids.isEmpty else { throw ScreenshotFeatureError.noDisplayAvailable }
        let uniqueIDs = ids.reduce(into: [UInt32]()) { result, id in
            if !result.contains(id) { result.append(id) }
        }
        let displays = try uniqueIDs.map { try requireDisplay($0, in: content) }
        let layout = try DisplayGeometry.compositeLayout(for: displays)
        var images: [UInt32: CGImage] = [:]
        for display in displays {
            try Task.checkCancellation()
            let captured = try await backend.capture(displayPlan(
                for: display,
                sourceRect: .init(x: 0, y: 0, width: display.frame.width, height: display.frame.height),
                pixelSize: display.pixelSize
            ))
            images[display.id] = captured.image
        }
        let composite = try compose(images: images, layout: layout)
        return CaptureOutput(
            image: composite,
            pointSize: .init(width: layout.pointBounds.width, height: layout.pointBounds.height),
            displays: displays
        )
    }

    private func requireDisplay(
        _ displayID: UInt32,
        in content: ScreenCaptureContentSnapshot
    ) throws -> ScreenshotDisplayDescriptor {
        guard let display = content.displays.first(where: { $0.id == displayID }) else {
            throw ScreenshotFeatureError.targetUnavailable
        }
        return display
    }

    private struct ColorSampleGeometry {
        let sourceRect: ScreenshotRect
        let pixelSize: ScreenshotSize
        let centerPixel: ScreenshotPoint
    }

    private func colorSampleGeometry(
        for request: ScreenshotColorSampleRequest,
        on display: ScreenshotDisplayDescriptor
    ) throws -> ColorSampleGeometry {
        let scale = display.scaleFactor
        let displayPixelWidth = Int(display.pixelSize.width.rounded(.down))
        let displayPixelHeight = Int(display.pixelSize.height.rounded(.down))
        let localX = request.desktopPoint.x - display.frame.x
        let localY = request.desktopPoint.y - display.frame.y
        guard scale > 0,
              displayPixelWidth > 0,
              displayPixelHeight > 0,
              localX >= 0,
              localY >= 0,
              localX < display.frame.width,
              localY < display.frame.height else {
            throw ScreenshotFeatureError.targetUnavailable
        }

        var diameter = min(31, max(1, request.loupePixelDiameter))
        if diameter.isMultiple(of: 2) {
            diameter = min(31, diameter + 1)
        }
        let width = min(diameter, displayPixelWidth)
        let height = min(diameter, displayPixelHeight)
        let targetX = min(displayPixelWidth - 1, max(0, Int(floor(localX * scale))))
        let targetY = min(displayPixelHeight - 1, max(0, Int(floor(localY * scale))))
        let originX = min(max(0, targetX - width / 2), displayPixelWidth - width)
        let originY = min(max(0, targetY - height / 2), displayPixelHeight - height)

        return ColorSampleGeometry(
            sourceRect: .init(
                x: Double(originX) / scale,
                y: Double(originY) / scale,
                width: Double(width) / scale,
                height: Double(height) / scale
            ),
            pixelSize: .init(width: Double(width), height: Double(height)),
            centerPixel: .init(
                x: Double(targetX - originX),
                y: Double(targetY - originY)
            )
        )
    }

    private func standardSRGBBytes(
        from image: CGImage,
        width: Int,
        height: Int
    ) throws -> [UInt8] {
        guard width > 0,
              height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else {
            throw ScreenshotFeatureError.encodingFailed
        }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            throw ScreenshotFeatureError.encodingFailed
        }

        // 将返回数据定义为左上原点，便于主应用按行绘制像素放大镜。
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    private func displayPlan(
        for display: ScreenshotDisplayDescriptor,
        sourceRect: ScreenshotRect,
        pixelSize: ScreenshotSize
    ) -> ScreenCapturePlan {
        ScreenCapturePlan(
            filter: .display(displayID: display.id),
            sourceRect: sourceRect,
            pixelSize: pixelSize,
            excludedApplicationBundleIdentifiers: exclusions.allBundleIdentifiers,
            excludedWindowIDs: exclusions.allWindowIDs,
            ignoresWindowShadow: true,
            exceptedWindowIDs: exclusions.allExceptedWindowIDs,
            exceptedWindowTitles: exclusions.allExceptedWindowTitles
        )
    }

    private func compose(
        images: [UInt32: CGImage],
        layout: CompositeDisplayLayout
    ) throws -> CGImage {
        let width = Int(layout.pixelSize.width)
        let height = Int(layout.pixelSize.height)
        guard width > 0,
              height > 0,
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw ScreenshotFeatureError.encodingFailed
        }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        for placement in layout.placements {
            guard let image = images[placement.display.id] else {
                throw ScreenshotFeatureError.targetUnavailable
            }
            let rect = placement.destinationRect
            context.draw(
                image,
                in: CGRect(
                    x: rect.x,
                    y: CGFloat(height) - rect.y - rect.height,
                    width: rect.width,
                    height: rect.height
                )
            )
        }
        guard let result = context.makeImage() else {
            throw ScreenshotFeatureError.encodingFailed
        }
        return result
    }

    private func intersects(_ lhs: ScreenshotRect, _ rhs: ScreenshotRect) -> Bool {
        max(lhs.x, rhs.x) < min(lhs.x + lhs.width, rhs.x + rhs.width)
            && max(lhs.y, rhs.y) < min(lhs.y + lhs.height, rhs.y + rhs.height)
    }
}

public actor LiveScreenCaptureBackend: ScreenCaptureBackend {
    public init() {}

    public func availableContent() async throws -> ScreenCaptureContentSnapshot {
        let content = try await shareableContent()
        return snapshot(from: content)
    }

    public func freezeDisplays(exclusions: ScreenshotCaptureExclusions) async throws -> (
        content: ScreenCaptureContentSnapshot, images: [UInt32: CapturedScreenImage]
    ) {
        // 一次请求共用同一份系统窗口/显示器快照，避免每个屏幕再次慢速枚举。
        let shareable = try await shareableContent()
        let content = snapshot(from: shareable)
        let images = try await withThrowingTaskGroup(of: (UInt32, CapturedScreenImage).self) { group in
            for display in content.displays {
                group.addTask {
                    try Task.checkCancellation()
                    return (display.id, try await self.capture(frozenDisplayPlan(display, exclusions: exclusions), content: shareable))
                }
            }
            var images: [UInt32: CapturedScreenImage] = [:]
            for try await (id, image) in group { images[id] = image }
            return images
        }
        return (content, images)
    }

    public func capture(_ plan: ScreenCapturePlan) async throws -> CapturedScreenImage {
        try await capture(plan, content: shareableContent())
    }

    private func capture(_ plan: ScreenCapturePlan, content: SCShareableContent) async throws -> CapturedScreenImage {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenshotFeatureError.permissionDenied
        }
        let filter: SCContentFilter
        let configuration = SCStreamConfiguration()
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.width = max(1, Int(plan.pixelSize.width.rounded(.up)))
        configuration.height = max(1, Int(plan.pixelSize.height.rounded(.up)))

        switch plan.filter {
        case let .display(displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw ScreenshotFeatureError.targetUnavailable
            }
            let excludedIDs = Set(plan.excludedWindowIDs)
            let exceptedIDs = Set(plan.exceptedWindowIDs)
            let exceptedTitles = Set(plan.exceptedWindowTitles)
            var excludedBundleIDs = Set(plan.excludedApplicationBundleIdentifiers)
            for window in content.windows where excludedIDs.contains(window.windowID) {
                if let bundleIdentifier = window.owningApplication?.bundleIdentifier {
                    excludedBundleIDs.insert(bundleIdentifier)
                }
            }
            let exceptedWindows = content.windows.filter { window in
                guard let bundleIdentifier = window.owningApplication?.bundleIdentifier,
                      excludedBundleIDs.contains(bundleIdentifier) else {
                    return false
                }
                return exceptedIDs.contains(window.windowID)
                    || (window.title.map(exceptedTitles.contains) ?? false)
            }
            let applications = content.applications.filter {
                excludedBundleIDs.contains($0.bundleIdentifier)
            }
            if content.windows.contains(where: { $0.title == ScreenshotSelectionContent.preparationWindowTitle }) {
                let retainedIDs = Set(exceptedWindows.map(\.windowID))
                let windows = content.windows.filter { window in
                    Self.excludesPreparationWindow(title: window.title)
                        || (window.owningApplication.map { excludedBundleIDs.contains($0.bundleIdentifier) } == true
                            && !retainedIDs.contains(window.windowID))
                }
                filter = SCContentFilter(display: display, excludingWindows: windows)
            } else {
                filter = SCContentFilter(
                    display: display,
                    excludingApplications: applications,
                    exceptingWindows: exceptedWindows
                )
            }
            if let source = plan.sourceRect {
                configuration.sourceRect = CGRect(
                    x: source.x,
                    y: source.y,
                    width: source.width,
                    height: source.height
                )
            }
            configuration.ignoreShadowsDisplay = true
        case let .desktopIndependentWindow(windowID):
            guard let window = content.windows.first(where: { $0.windowID == windowID && $0.isOnScreen }) else {
                throw ScreenshotFeatureError.targetUnavailable
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            configuration.ignoreShadowsSingleWindow = plan.ignoresWindowShadow
            configuration.width = max(1, Int(ceil(filter.contentRect.width * CGFloat(filter.pointPixelScale))))
            configuration.height = max(1, Int(ceil(filter.contentRect.height * CGFloat(filter.pointPixelScale))))
        }

        do {
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
            try Task.checkCancellation()
            return CapturedScreenImage(image: image)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if try await targetStillExists(for: plan) == false {
                throw ScreenshotFeatureError.targetUnavailable
            }
            throw ScreenshotFeatureError.serviceFailed(message: String(describing: error))
        }
    }

    private func shareableContent() async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: false
            )
        } catch {
            if !CGPreflightScreenCaptureAccess() {
                throw ScreenshotFeatureError.permissionDenied
            }
            throw ScreenshotFeatureError.serviceFailed(message: String(describing: error))
        }
    }

    private func targetStillExists(for plan: ScreenCapturePlan) async throws -> Bool {
        let content = try await shareableContent()
        switch plan.filter {
        case let .display(displayID):
            return content.displays.contains { $0.displayID == displayID }
        case let .desktopIndependentWindow(windowID):
            return content.windows.contains { $0.windowID == windowID && $0.isOnScreen }
        }
    }

    public nonisolated static func excludesPreparationWindow(title: String?) -> Bool {
        title == ScreenshotSelectionContent.preparationWindowTitle
    }

    private func snapshot(from content: SCShareableContent) -> ScreenCaptureContentSnapshot {
        let frames = content.displays.map(\.frame)
        let virtualMinX = frames.map(\.minX).min() ?? 0
        let virtualMinY = frames.map(\.minY).min() ?? 0
        let displays = content.displays.map { display in
            // CGDisplayPixelsWide 在 HiDPI 模式下可能返回逻辑尺寸，不能据此推断捕获倍率。
            // 使用 ScreenCaptureKit 自身的 pointPixelScale，保留 Retina 原帧像素。
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let scale = Double(filter.pointPixelScale)
            return ScreenshotDisplayDescriptor(
                id: display.displayID,
                frame: .init(
                    x: display.frame.minX - virtualMinX,
                    y: display.frame.minY - virtualMinY,
                    width: display.frame.width,
                    height: display.frame.height
                ),
                pixelSize: .init(
                    width: ceil(display.frame.width * scale),
                    height: ceil(display.frame.height * scale)
                ),
                scaleFactor: scale
            )
        }
        let windows = content.windows.filter { !Self.excludesPreparationWindow(title: $0.title) }.map { window in
            ScreenshotWindowDescriptor(
                id: window.windowID,
                ownerBundleIdentifier: window.owningApplication?.bundleIdentifier,
                title: window.title,
                frame: .init(
                    x: window.frame.minX - virtualMinX,
                    y: window.frame.minY - virtualMinY,
                    width: window.frame.width,
                    height: window.frame.height
                ),
                isOnScreen: window.isOnScreen,
                windowLayer: window.windowLayer
            )
        }
        return ScreenCaptureContentSnapshot(displays: displays, windows: windows)
    }
}

public protocol ContinuousScreenshotFrameSource: Sendable {
    var pointFrame: CGRect { get }
    var pixelScale: CGFloat { get }
    var displays: [ScreenshotDisplayDescriptor] { get }
    func capture() async throws -> CapturedScreenImage
}

public final class LiveContinuousFrameSource: ContinuousScreenshotFrameSource, @unchecked Sendable {
    public let pointFrame: CGRect
    public let pixelScale: CGFloat
    public let displays: [ScreenshotDisplayDescriptor]
    private let filter: SCContentFilter
    private let configuration: SCStreamConfiguration

    private init(
        pointFrame: CGRect,
        pixelScale: CGFloat,
        displays: [ScreenshotDisplayDescriptor],
        filter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) {
        self.pointFrame = pointFrame
        self.pixelScale = pixelScale
        self.displays = displays
        self.filter = filter
        self.configuration = configuration
    }

    public static func make(
        target: ScreenshotCaptureTarget,
        windowShadow: ScreenshotWindowShadow,
        maximumPixelDimension: Int? = nil
    ) async throws -> LiveContinuousFrameSource {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenshotFeatureError.permissionDenied
        }
        let content = try await SCShareableContent.excludingDesktopWindows(
            false,
            onScreenWindowsOnly: true
        )
        let displayFrames = content.displays.map(\.frame)
        let virtualMinX = displayFrames.map(\.minX).min() ?? 0
        let virtualMinY = displayFrames.map(\.minY).min() ?? 0
        let ownApplications = content.applications.filter {
            ScreenshotCaptureExclusions.touchDefaults.allBundleIdentifiers.contains($0.bundleIdentifier)
        }
        let configuration = SCStreamConfiguration()
        configuration.showsCursor = false
        configuration.capturesAudio = false

        func boundedDimensions(width: Int, height: Int, scale: CGFloat) throws -> (width: Int, height: Int, scale: CGFloat) {
            guard let maxDim = maximumPixelDimension,
                  maxDim > 0,
                  max(width, height) > maxDim else {
                guard width > 0, height > 0, Double(width) * Double(height) <= 32_000_000 else {
                    throw ScreenshotFeatureError.serviceFailed(message: "连续截图选区过大，请缩小选区")
                }
                return (width, height, scale)
            }
            let factor = CGFloat(maxDim) / CGFloat(max(width, height))
            return (
                max(1, Int((CGFloat(width) * factor).rounded())),
                max(1, Int((CGFloat(height) * factor).rounded())),
                scale * factor
            )
        }

        switch target {
        case let .region(displayID, rect):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw ScreenshotFeatureError.targetUnavailable
            }
            let normalizedDisplay = normalizedFrame(
                display.frame,
                virtualMinX: virtualMinX,
                virtualMinY: virtualMinY
            )
            let requestedLocal = CGRect(
                x: rect.x - normalizedDisplay.minX,
                y: rect.y - normalizedDisplay.minY,
                width: rect.width,
                height: rect.height
            )
            let filter = SCContentFilter(
                display: display,
                excludingApplications: ownApplications,
                exceptingWindows: []
            )
            let nativeScale = max(1, CGFloat(filter.pointPixelScale))
            guard let local = ScreenshotCapturePixelGeometry.alignedLocalRect(
                requestedLocal,
                displayPointSize: display.frame.size,
                displayPixelSize: CGSize(
                    width: ceil(display.frame.width * nativeScale),
                    height: ceil(display.frame.height * nativeScale)
                ),
                scaleFactor: nativeScale
            ), local.width >= 2, local.height >= 2 else {
                throw ScreenshotFeatureError.targetUnavailable
            }
            let rawWidth = max(1, Int((local.width * nativeScale).rounded()))
            let rawHeight = max(1, Int((local.height * nativeScale).rounded()))
            let sized = try boundedDimensions(width: rawWidth, height: rawHeight, scale: nativeScale)
            configuration.sourceRect = local
            configuration.width = sized.width
            configuration.height = sized.height
            configuration.ignoreShadowsDisplay = true
            return .init(
                pointFrame: appKitFrame(local: local, displayID: displayID),
                pixelScale: sized.scale,
                displays: [displayDescriptor(
                    display,
                    virtualMinX: virtualMinX,
                    virtualMinY: virtualMinY,
                    scale: nativeScale
                )],
                filter: filter,
                configuration: configuration
            )

        case let .display(displayID):
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw ScreenshotFeatureError.targetUnavailable
            }
            let filter = SCContentFilter(
                display: display,
                excludingApplications: ownApplications,
                exceptingWindows: []
            )
            let nativeScale = max(1, CGFloat(filter.pointPixelScale))
            let rawWidth = max(1, Int(ceil(display.frame.width * nativeScale)))
            let rawHeight = max(1, Int(ceil(display.frame.height * nativeScale)))
            let sized = try boundedDimensions(width: rawWidth, height: rawHeight, scale: nativeScale)
            configuration.sourceRect = CGRect(origin: .zero, size: display.frame.size)
            configuration.width = sized.width
            configuration.height = sized.height
            configuration.ignoreShadowsDisplay = true
            return .init(
                pointFrame: appKitFrame(
                    local: CGRect(origin: .zero, size: display.frame.size),
                    displayID: displayID
                ),
                pixelScale: sized.scale,
                displays: [displayDescriptor(
                    display,
                    virtualMinX: virtualMinX,
                    virtualMinY: virtualMinY,
                    scale: nativeScale
                )],
                filter: filter,
                configuration: configuration
            )

        case let .window(windowID):
            guard let window = content.windows.first(where: { $0.windowID == windowID && $0.isOnScreen }) else {
                throw ScreenshotFeatureError.targetUnavailable
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let nativeScale = max(1, CGFloat(filter.pointPixelScale))
            let rawWidth = max(1, Int(ceil(filter.contentRect.width * nativeScale)))
            let rawHeight = max(1, Int(ceil(filter.contentRect.height * nativeScale)))
            let sized = try boundedDimensions(width: rawWidth, height: rawHeight, scale: nativeScale)
            configuration.ignoreShadowsSingleWindow = windowShadow == .excluded
            configuration.width = sized.width
            configuration.height = sized.height
            let normalizedWindow = normalizedFrame(
                window.frame,
                virtualMinX: virtualMinX,
                virtualMinY: virtualMinY
            )
            let display = content.displays.first { $0.frame.intersects(window.frame) }
            let pointFrame: CGRect
            if let display {
                let normalizedDisplay = normalizedFrame(
                    display.frame,
                    virtualMinX: virtualMinX,
                    virtualMinY: virtualMinY
                )
                let local = CGRect(
                    x: normalizedWindow.minX - normalizedDisplay.minX,
                    y: normalizedWindow.minY - normalizedDisplay.minY,
                    width: normalizedWindow.width,
                    height: normalizedWindow.height
                )
                pointFrame = appKitFrame(local: local, displayID: display.displayID)
            } else {
                throw ScreenshotFeatureError.targetUnavailable
            }
            let displays: [ScreenshotDisplayDescriptor] = display.map { matchedDisplay in
                let displayScale = max(1, CGFloat(SCContentFilter(display: matchedDisplay, excludingWindows: []).pointPixelScale))
                return [displayDescriptor(
                    matchedDisplay,
                    virtualMinX: virtualMinX,
                    virtualMinY: virtualMinY,
                    scale: displayScale
                )]
            } ?? []
            return .init(
                pointFrame: pointFrame,
                pixelScale: sized.scale,
                displays: displays,
                filter: filter,
                configuration: configuration
            )

        case .interactive, .allDisplays:
            throw ScreenshotFeatureError.targetUnavailable
        }
    }

    public func capture() async throws -> CapturedScreenImage {
        try Task.checkCancellation()
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: configuration
        )
        try Task.checkCancellation()
        return CapturedScreenImage(image: image)
    }

    private static func normalizedFrame(
        _ frame: CGRect,
        virtualMinX: CGFloat,
        virtualMinY: CGFloat
    ) -> CGRect {
        CGRect(
            x: frame.minX - virtualMinX,
            y: frame.minY - virtualMinY,
            width: frame.width,
            height: frame.height
        )
    }

    private static func appKitFrame(local: CGRect, displayID: CGDirectDisplayID) -> CGRect {
        let frame = CGDisplayBounds(displayID)
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(x: frame.minX + local.minX, y: mainHeight - frame.minY - local.maxY, width: local.width, height: local.height)
    }

    private static func displayDescriptor(
        _ display: SCDisplay,
        virtualMinX: CGFloat,
        virtualMinY: CGFloat,
        scale: CGFloat
    ) -> ScreenshotDisplayDescriptor {
        ScreenshotDisplayDescriptor(
            id: display.displayID,
            frame: .init(
                x: display.frame.minX - virtualMinX,
                y: display.frame.minY - virtualMinY,
                width: display.frame.width,
                height: display.frame.height
            ),
            pixelSize: .init(
                width: Double(display.frame.width * scale),
                height: Double(display.frame.height * scale)
            ),
            scaleFactor: Double(scale)
        )
    }
}

/// 一个服务进程仅允许一个连续会话/在途采样，临时文件最多保留最新一帧。
public actor ContinuousCaptureSessions {
    public typealias Factory = @Sendable (ScreenshotContinuousCaptureRequest) async throws -> any ContinuousScreenshotFrameSource
    private let fileStore: ScreenshotFileStore
    private let factory: Factory
    private var startingID: UUID?
    private var activeID: UUID?
    private var source: (any ContinuousScreenshotFrameSource)?
    private var latestFrame: ScreenshotArtifact?
    private var sampling = false

    public init(fileStore: ScreenshotFileStore, factory: @escaping Factory = { request in
        try await LiveContinuousFrameSource.make(target: request.target, windowShadow: request.windowShadow, maximumPixelDimension: request.maximumPixelDimension)
    }) { self.fileStore = fileStore; self.factory = factory }

    public func begin(_ request: ScreenshotContinuousCaptureRequest) async throws -> ScreenshotContinuousSessionDescriptor {
        guard activeID == nil, startingID == nil, !sampling else {
            throw ScreenshotFeatureError.serviceFailed(message: "连续截图尚未结束，请稍后重试")
        }
        startingID = request.id
        defer { if startingID == request.id { startingID = nil } }
        let candidate = try await factory(request)
        try Task.checkCancellation()
        guard startingID == request.id else { throw ScreenshotFeatureError.cancelled }
        source = candidate; activeID = request.id
        let frame = candidate.pointFrame
        return .init(id: request.id, pointFrame: .init(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height),
                     pixelScale: Double(candidate.pixelScale), displays: candidate.displays)
    }

    public func next(id: UUID) async throws -> ScreenshotArtifact {
        guard activeID == id, let source, !sampling else { throw ScreenshotFeatureError.cancelled }
        sampling = true
        defer { sampling = false }
        if let latestFrame {
            self.latestFrame = nil
            try await fileStore.discardFrozenImages([latestFrame])
        }
        let frame = try await source.capture()
        try Task.checkCancellation()
        guard activeID == id, let display = source.displays.first else { throw ScreenshotFeatureError.cancelled }
        let artifact = try await fileStore.storeFrozenImage(image: frame.image, display: display)
        if Task.isCancelled || activeID != id {
            try? await fileStore.discardFrozenImages([artifact])
            throw ScreenshotFeatureError.cancelled
        }
        latestFrame = artifact
        return artifact
    }

    public func end(id: UUID) async {
        if startingID == id { startingID = nil }
        guard activeID == id else { return }
        activeID = nil; source = nil
        let frame = latestFrame; latestFrame = nil
        if let frame { try? await fileStore.discardFrozenImages([frame]) }
    }
}
