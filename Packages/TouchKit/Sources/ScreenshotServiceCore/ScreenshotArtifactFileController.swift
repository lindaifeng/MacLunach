import Foundation
import ScreenshotFeature

public protocol ScreenshotArtifactExportFileOperating: Sendable {
    func createDirectory(at url: URL) throws
    func copyItem(at source: URL, to destination: URL) throws
    func replaceItem(from source: URL, to destination: URL) throws
    func fileExists(at url: URL) -> Bool
}

public extension ScreenshotArtifactExportFileOperating {
    func replaceItem(from source: URL, to destination: URL) throws {
        let temporary = destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        try copyItem(at: source, to: temporary)
        do {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }
}

public struct LocalScreenshotArtifactExportFileOperations: ScreenshotArtifactExportFileOperating, @unchecked Sendable {
    private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func createDirectory(at url: URL) throws {
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func copyItem(at source: URL, to destination: URL) throws {
        try fileManager.copyItem(at: source, to: destination)
    }

    public func replaceItem(from source: URL, to destination: URL) throws {
        let temporary = destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID().uuidString)")
        try fileManager.copyItem(at: source, to: temporary)
        do {
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(destination, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }

    public func fileExists(at url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path)
    }
}

public struct ScreenshotArtifactFileController: Sendable {
    private let paths: ScreenshotFeaturePaths
    private let fileOperations: any ScreenshotArtifactExportFileOperating

    public init(
        rootURL: URL,
        fileOperations: any ScreenshotArtifactExportFileOperating = LocalScreenshotArtifactExportFileOperations()
    ) {
        paths = ScreenshotFeaturePaths(rootURL: rootURL)
        self.fileOperations = fileOperations
    }

    /// 将服务私有目录内的截图复制到用户选定的精确目标路径。
    /// 自动导出拒绝覆盖已有文件；仅当用户在系统保存面板明确确认「替换」时允许原子覆盖。
    public func export(_ request: ScreenshotArtifactExportRequest) throws -> ScreenshotArtifactExportResult {
        let source: URL
        do {
            source = try paths.resolve(relativePath: request.artifact.relativePath)
        } catch {
            throw ScreenshotFeatureError.storageFailed(message: "截图源路径无效：\(error)")
        }
        guard fileOperations.fileExists(at: source) else {
            throw ScreenshotFeatureError.targetUnavailable
        }

        guard NSString(string: request.destinationPath).isAbsolutePath else {
            throw ScreenshotFeatureError.storageFailed(message: "导出目标必须是绝对路径")
        }
        let destination = request.destinationURL.standardizedFileURL
        let destinationExists = fileOperations.fileExists(at: destination)
        if destinationExists, !request.allowsOverwrite {
            throw ScreenshotFeatureError.storageFailed(message: "目标文件已存在")
        }

        do {
            try fileOperations.createDirectory(at: destination.deletingLastPathComponent())
            if destinationExists && request.allowsOverwrite {
                try fileOperations.replaceItem(from: source, to: destination)
            } else {
                try fileOperations.copyItem(at: source, to: destination)
            }
            return ScreenshotArtifactExportResult(destinationURL: destination)
        } catch let error as ScreenshotFeatureError {
            throw error
        } catch {
            throw ScreenshotFeatureError.storageFailed(message: "导出截图失败：\(error)")
        }
    }
}
