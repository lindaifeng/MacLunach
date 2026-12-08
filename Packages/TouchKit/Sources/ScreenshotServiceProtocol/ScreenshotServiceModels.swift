import Foundation

public enum ScreenshotServiceProtocolVersion {
    public static let current = 7
}

public struct ScreenshotServiceAction: Codable, Equatable, Sendable {
    public let name: String
    public let isIdempotent: Bool
    public let payload: Data?

    public init(name: String, isIdempotent: Bool, payload: Data? = nil) {
        self.name = name
        self.isIdempotent = isIdempotent
        self.payload = payload
    }

    public static let ping = ScreenshotServiceAction(name: "ping", isIdempotent: true)
    public static let health = ScreenshotServiceAction(name: "health", isIdempotent: true)
    public static let recentArtifacts = ScreenshotServiceAction(name: "recentArtifacts", isIdempotent: true)
    /// 冻结桌面仅向受控临时目录写入 UUID 命名的预览帧，不写历史与剪贴板；
    /// 标记为幂等以便后台闲置被系统回收的 XPC 服务在首次快捷键唤醒中断时自动重连重试。
    public static let freezeContent = ScreenshotServiceAction(name: "freezeContent", isIdempotent: true)
    public static let availableContent = ScreenshotServiceAction(
        name: "availableContent",
        isIdempotent: true
    )

    public static func beginContinuous(_ data: Data) -> Self { .init(name: "beginContinuous", isIdempotent: false, payload: data) }
    public static func nextContinuous(_ data: Data) -> Self { .init(name: "nextContinuous", isIdempotent: false, payload: data) }
    public static func endContinuous(_ data: Data) -> Self { .init(name: "endContinuous", isIdempotent: true, payload: data) }

    public static func custom(name: String, isIdempotent: Bool) -> Self {
        .init(name: name, isIdempotent: isIdempotent)
    }

    public static func capture(requestData: Data) -> Self {
        .init(name: "capture", isIdempotent: false, payload: requestData)
    }

    public static func sampleColor(requestData: Data) -> Self {
        .init(name: "sampleColor", isIdempotent: true, payload: requestData)
    }

    public static func recognize(requestData: Data) -> Self {
        .init(name: "recognize", isIdempotent: true, payload: requestData)
    }

    public static func exportArtifact(requestData: Data) -> Self {
        .init(name: "exportArtifact", isIdempotent: false, payload: requestData)
    }

    public static func deleteArtifact(requestData: Data) -> Self {
        .init(name: "deleteArtifact", isIdempotent: true, payload: requestData)
    }

    /// 为已经由主进程生成的截图补写历史记录。文件必须已经位于截图插件根目录内。
    public static func registerArtifact(requestData: Data) -> Self {
        .init(name: "registerArtifact", isIdempotent: true, payload: requestData)
    }

    public static func saveAnnotationProject(requestData: Data) -> Self {
        .init(name: "saveAnnotationProject", isIdempotent: false, payload: requestData)
    }

    public static func loadAnnotationProject(requestData: Data) -> Self {
        .init(name: "loadAnnotationProject", isIdempotent: true, payload: requestData)
    }

    public static func exportAnnotationDocument(requestData: Data) -> Self {
        .init(name: "exportAnnotationDocument", isIdempotent: false, payload: requestData)
    }
}

public struct ScreenshotPong: Codable, Equatable, Sendable {
    public let processID: Int32

    public init(processID: Int32) {
        self.processID = processID
    }
}

public struct ScreenshotServiceHealth: Codable, Equatable, Sendable {
    public let processID: Int32
    public let activeRequestCount: Int

    public init(processID: Int32, activeRequestCount: Int) {
        self.processID = processID
        self.activeRequestCount = activeRequestCount
    }
}

public enum ScreenshotServiceFailure: Error, Codable, Equatable, Sendable {
    case incompatibleProtocol(expected: Int, received: Int)
    case unsupportedAction(String)
    case malformedRequest(String)
    case internalFailure(String)
    case cancelled
    case permissionDenied
    case noDisplayAvailable
    case targetUnavailable
    case encodingFailed
    case recognitionFailed(String)
    case storageFailed(String)
}
