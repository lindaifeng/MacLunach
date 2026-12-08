import CoreGraphics
import Foundation

public enum ScreenshotCaptureMode: String, Codable, CaseIterable, Hashable, Sendable {
    case region
    case window
    case fullScreen
    case allDisplays
    case ocrRegion
    case colorPicker
}

public enum ScreenshotCaptureDelay: Int, Codable, CaseIterable, Hashable, Sendable {
    case none = 0
    case threeSeconds = 3
    case fiveSeconds = 5
    case tenSeconds = 10
}

public enum ScreenshotWindowShadow: String, Codable, CaseIterable, Sendable {
    case included
    case excluded
}

public enum ScreenshotImageFormat: String, Codable, CaseIterable, Sendable {
    case png
    case jpeg
    case heif
}

public struct ScreenshotOutputOptions: Codable, Equatable, Sendable {
    public var format: ScreenshotImageFormat
    public var quality: Double

    public init(format: ScreenshotImageFormat = .png, quality: Double = 0.92) {
        self.format = format
        self.quality = quality
    }
}

public struct ScreenshotSize: Codable, Equatable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }
}

public struct ScreenshotRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct ScreenshotDisplayDescriptor: Codable, Equatable, Sendable, Identifiable {
    public var id: UInt32
    public var frame: ScreenshotRect
    public var pixelSize: ScreenshotSize
    public var scaleFactor: Double

    public init(id: UInt32, frame: ScreenshotRect, pixelSize: ScreenshotSize, scaleFactor: Double) {
        self.id = id
        self.frame = frame
        self.pixelSize = pixelSize
        self.scaleFactor = scaleFactor
    }
}

public struct ScreenshotWindowDescriptor: Codable, Equatable, Sendable, Identifiable {
    public var id: UInt32
    public var ownerBundleIdentifier: String?
    public var title: String?
    public var frame: ScreenshotRect
    public var isOnScreen: Bool
    /// ScreenCaptureKit 返回的窗口数组从前到后排列；数值越大越靠前。
    /// 不能依赖数组下标判断遮挡关系，列表可能被调用方裁剪或重排。
    public var windowLayer: Int

    public init(
        id: UInt32,
        ownerBundleIdentifier: String?,
        title: String?,
        frame: ScreenshotRect,
        isOnScreen: Bool,
        windowLayer: Int = 0
    ) {
        self.id = id
        self.ownerBundleIdentifier = ownerBundleIdentifier
        self.title = title
        self.frame = frame
        self.isOnScreen = isOnScreen
        self.windowLayer = windowLayer
    }

    private enum CodingKeys: String, CodingKey {
        case id, ownerBundleIdentifier, title, frame, isOnScreen, windowLayer
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UInt32.self, forKey: .id)
        ownerBundleIdentifier = try container.decodeIfPresent(String.self, forKey: .ownerBundleIdentifier)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        frame = try container.decode(ScreenshotRect.self, forKey: .frame)
        isOnScreen = try container.decode(Bool.self, forKey: .isOnScreen)
        windowLayer = try container.decodeIfPresent(Int.self, forKey: .windowLayer) ?? 0
    }
}

public struct ScreenshotSelectionContent: Codable, Equatable, Sendable {
    /// 准备提示不参与冻结原帧，也不能成为窗口吸附候选。
    public static let preparationWindowTitle = "screenshot.capture.preparing"

    public var displays: [ScreenshotDisplayDescriptor]
    public var windows: [ScreenshotWindowDescriptor]
    public var frozenArtifacts: [ScreenshotArtifact]

    public init(
        displays: [ScreenshotDisplayDescriptor],
        windows: [ScreenshotWindowDescriptor],
        frozenArtifacts: [ScreenshotArtifact] = []
    ) {
        self.displays = displays
        self.windows = windows
        self.frozenArtifacts = frozenArtifacts
    }

    /// 冻结窗口选区保留屏幕上可见的阴影边缘；预览、裁剪和钉图共用这个矩形。
    public func windowSelectionRect(id: UInt32, shadow: ScreenshotWindowShadow) -> ScreenshotRect? {
        guard let window = windows.first(where: { $0.id == id && $0.isOnScreen }) else { return nil }
        let padding: Double = !frozenArtifacts.isEmpty && shadow == .included ? 20 : 0
        return .init(x: window.frame.x - padding, y: window.frame.y - padding,
            width: window.frame.width + padding * 2, height: window.frame.height + padding * 2)
    }

    private enum CodingKeys: String, CodingKey { case displays, windows, frozenArtifacts }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        displays = try c.decode([ScreenshotDisplayDescriptor].self, forKey: .displays)
        windows = try c.decode([ScreenshotWindowDescriptor].self, forKey: .windows)
        frozenArtifacts = try c.decodeIfPresent([ScreenshotArtifact].self, forKey: .frozenArtifacts) ?? []
    }
}

public enum ScreenshotCaptureTarget: Codable, Equatable, Sendable {
    case interactive
    case region(displayID: UInt32, rect: ScreenshotRect)
    case window(windowID: UInt32)
    case display(displayID: UInt32)
    case allDisplays(displayIDs: [UInt32])
}

public struct ScreenshotCaptureRequest: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var mode: ScreenshotCaptureMode
    public var delay: ScreenshotCaptureDelay
    public var target: ScreenshotCaptureTarget
    public var windowShadow: ScreenshotWindowShadow
    public var output: ScreenshotOutputOptions
    public var annotations: [ScreenshotAnnotation]
    public var history: ScreenshotHistoryConfiguration
    public var frozenContent: ScreenshotSelectionContent?

    public init(
        id: UUID = UUID(),
        mode: ScreenshotCaptureMode,
        delay: ScreenshotCaptureDelay = .none,
        target: ScreenshotCaptureTarget,
        windowShadow: ScreenshotWindowShadow = .included,
        output: ScreenshotOutputOptions = .init(),
        annotations: [ScreenshotAnnotation] = [],
        history: ScreenshotHistoryConfiguration = .init(),
        frozenContent: ScreenshotSelectionContent? = nil
    ) {
        self.id = id
        self.mode = mode
        self.delay = delay
        self.target = target
        self.windowShadow = windowShadow
        self.output = output
        self.annotations = annotations
        self.history = history
        self.frozenContent = frozenContent
    }

    private enum CodingKeys: String, CodingKey {
        case id, mode, delay, target, windowShadow, output, annotations, history, frozenContent
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        frozenContent = try container.decodeIfPresent(ScreenshotSelectionContent.self, forKey: .frozenContent)
        id = try container.decode(UUID.self, forKey: .id)
        mode = try container.decode(ScreenshotCaptureMode.self, forKey: .mode)
        delay = try container.decodeIfPresent(ScreenshotCaptureDelay.self, forKey: .delay) ?? .none
        target = try container.decode(ScreenshotCaptureTarget.self, forKey: .target)
        windowShadow = try container.decodeIfPresent(
            ScreenshotWindowShadow.self,
            forKey: .windowShadow
        ) ?? .included
        output = try container.decodeIfPresent(
            ScreenshotOutputOptions.self,
            forKey: .output
        ) ?? .init()
        annotations = try container.decodeIfPresent(
            [ScreenshotAnnotation].self,
            forKey: .annotations
        ) ?? []
        history = try container.decodeIfPresent(
            ScreenshotHistoryConfiguration.self,
            forKey: .history
        ) ?? .init()
    }
}

public struct ScreenshotArtifact: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var createdAt: Date
    public var captureMode: ScreenshotCaptureMode
    public var relativePath: String
    public var thumbnailRelativePath: String?
    public var pointSize: ScreenshotSize
    public var pixelSize: ScreenshotSize
    public var uniformTypeIdentifier: String
    public var sha256: String
    public var displays: [ScreenshotDisplayDescriptor]

    public init(
        id: UUID,
        createdAt: Date,
        captureMode: ScreenshotCaptureMode,
        relativePath: String,
        thumbnailRelativePath: String?,
        pointSize: ScreenshotSize,
        pixelSize: ScreenshotSize,
        uniformTypeIdentifier: String,
        sha256: String,
        displays: [ScreenshotDisplayDescriptor]
    ) {
        self.id = id
        self.createdAt = createdAt
        self.captureMode = captureMode
        self.relativePath = relativePath
        self.thumbnailRelativePath = thumbnailRelativePath
        self.pointSize = pointSize
        self.pixelSize = pixelSize
        self.uniformTypeIdentifier = uniformTypeIdentifier
        self.sha256 = sha256
        self.displays = displays
    }
}

/// 主进程完成滚动拼接后，将已经写入插件目录的产物交给截图服务登记到历史。
public struct ScreenshotArtifactRegistrationRequest: Codable, Equatable, Sendable {
    public var artifact: ScreenshotArtifact
    public var history: ScreenshotHistoryConfiguration

    public init(
        artifact: ScreenshotArtifact,
        history: ScreenshotHistoryConfiguration = .init()
    ) {
        self.artifact = artifact
        self.history = history
    }
}

public enum ScreenshotPermissionState: String, Codable, Equatable, Sendable {
    case notRequested
    case authorized
    case denied
    case restricted
}

public enum ScreenshotFeatureError: Error, Codable, Equatable, Sendable {
    case permissionDenied
    case cancelled
    case noDisplayAvailable
    case targetUnavailable
    case serviceTimedOut
    case serviceInterrupted
    case encodingFailed
    case recognitionFailed(message: String)
    case storageFailed(message: String)
    case migrationFailed(message: String)
    case incompatibleProtocol(expected: Int, received: Int)
    case responseMismatch(expected: UUID, received: UUID)
    case unsupportedAction(action: String)
    case serviceFailed(message: String)
    case serviceIsolated
}

public struct ScreenshotContinuousCaptureRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let target: ScreenshotCaptureTarget
    public let windowShadow: ScreenshotWindowShadow
    public let maximumPixelDimension: Int?
    public init(id: UUID = UUID(), target: ScreenshotCaptureTarget, windowShadow: ScreenshotWindowShadow = .excluded, maximumPixelDimension: Int? = nil) {
        self.id = id; self.target = target; self.windowShadow = windowShadow; self.maximumPixelDimension = maximumPixelDimension
    }
}

public struct ScreenshotContinuousSessionDescriptor: Codable, Equatable, Sendable {
    public let id: UUID
    public let pointFrame: ScreenshotRect
    public let pixelScale: Double
    public let displays: [ScreenshotDisplayDescriptor]
    public init(id: UUID, pointFrame: ScreenshotRect, pixelScale: Double, displays: [ScreenshotDisplayDescriptor]) {
        self.id = id; self.pointFrame = pointFrame; self.pixelScale = pixelScale; self.displays = displays
    }
}

public enum ScreenshotCapturePixelGeometry {
    public static func alignedLocalRect(
        _ requestedRect: CGRect,
        displayPointSize: CGSize,
        displayPixelSize: CGSize,
        scaleFactor: CGFloat
    ) -> CGRect? {
        guard requestedRect.width > 0,
              requestedRect.height > 0,
              displayPointSize.width > 0,
              displayPointSize.height > 0,
              displayPixelSize.width > 0,
              displayPixelSize.height > 0,
              scaleFactor > 0 else { return nil }

        let clipped = requestedRect.standardized.intersection(
            CGRect(origin: .zero, size: displayPointSize)
        )
        guard clipped.width > 0, clipped.height > 0 else { return nil }

        let pixelMinX = max(0, floor(clipped.minX * scaleFactor))
        let pixelMinY = max(0, floor(clipped.minY * scaleFactor))
        let pixelMaxX = min(displayPixelSize.width, ceil(clipped.maxX * scaleFactor))
        let pixelMaxY = min(displayPixelSize.height, ceil(clipped.maxY * scaleFactor))
        guard pixelMaxX > pixelMinX, pixelMaxY > pixelMinY else { return nil }

        return CGRect(
            x: pixelMinX / scaleFactor,
            y: pixelMinY / scaleFactor,
            width: (pixelMaxX - pixelMinX) / scaleFactor,
            height: (pixelMaxY - pixelMinY) / scaleFactor
        )
    }
}
