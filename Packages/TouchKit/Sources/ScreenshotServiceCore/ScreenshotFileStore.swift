import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import ScreenshotFeature
import UniformTypeIdentifiers

public struct ScreenshotImageFormatDescriptor: Equatable, Sendable {
    public let uniformTypeIdentifier: String
    public let filenameExtension: String
    public let preservesAlpha: Bool

    public init(
        uniformTypeIdentifier: String,
        filenameExtension: String,
        preservesAlpha: Bool
    ) {
        self.uniformTypeIdentifier = uniformTypeIdentifier
        self.filenameExtension = filenameExtension
        self.preservesAlpha = preservesAlpha
    }

    public static func `for`(_ format: ScreenshotImageFormat) -> Self {
        switch format {
        case .png:
            .init(
                uniformTypeIdentifier: UTType.png.identifier,
                filenameExtension: "png",
                preservesAlpha: true
            )
        case .jpeg:
            .init(
                uniformTypeIdentifier: UTType.jpeg.identifier,
                filenameExtension: "jpg",
                preservesAlpha: false
            )
        case .heif:
            .init(
                uniformTypeIdentifier: UTType.heic.identifier,
                filenameExtension: "heic",
                preservesAlpha: false
            )
        }
    }
}

/// 截图服务的文件存储根目录。
///
/// 用户 Application Support 不可用时，服务改用临时目录继续处理请求；此时产物不保证持久保留。
public struct ScreenshotServiceStorageRoot: Equatable, Sendable {
    public let url: URL
    public let isEphemeral: Bool

    public init(
        applicationSupport: Result<URL, any Error>,
        temporaryDirectory: URL
    ) {
        switch applicationSupport {
        case let .success(applicationSupport):
            url = Self.screenshotDirectory(in: applicationSupport)
            isEphemeral = false
        case .failure:
            url = Self.screenshotDirectory(in: temporaryDirectory)
            isEphemeral = true
        }
    }

    private static func screenshotDirectory(in parent: URL) -> URL {
        parent
            .appendingPathComponent("Touch", isDirectory: true)
            .appendingPathComponent("Features", isDirectory: true)
            .appendingPathComponent("me.touch.screenshot", isDirectory: true)
    }
}

public protocol ScreenshotImageEncoding: Sendable {
    func encode(_ image: CGImage, options: ScreenshotOutputOptions, scaleFactor: Double) throws -> Data
}

extension ScreenshotImageEncoding {
    /// 后向兼容：未提供 scaleFactor 时默认使用 1（72 DPI）。
    public func encode(_ image: CGImage, options: ScreenshotOutputOptions) throws -> Data {
        try encode(image, options: options, scaleFactor: 1)
    }
}

public struct ImageIOScreenshotEncoder: ScreenshotImageEncoding {
    public init() {}

    public func encode(_ image: CGImage, options: ScreenshotOutputOptions, scaleFactor: Double) throws -> Data {
        let descriptor = ScreenshotImageFormatDescriptor.for(options.format)
        let imageToEncode = descriptor.preservesAlpha ? image : try flattenedOnWhite(image)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            descriptor.uniformTypeIdentifier as CFString,
            1,
            nil
        ) else {
            throw ScreenshotFeatureError.encodingFailed
        }
        // Retina 2x → 144 DPI, 非 Retina 1x → 72 DPI。
        // macOS 系统截图 screencapture 也使用这个约定；缺少 DPI 时默认 72 会
        // 导致外部查看器（Preview/QuickLook/粘贴目标）将 Retina 截图按 2 倍尺寸
        // 显示，强制缩回后经过插值变模糊。
        let dpi = max(1, scaleFactor) * 72.0
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: min(1, max(0, options.quality)),
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(destination, imageToEncode, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ScreenshotFeatureError.encodingFailed
        }
        return data as Data
    }

    private func flattenedOnWhite(_ image: CGImage) throws -> CGImage {
        guard let context = CGContext(
            data: nil,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ScreenshotFeatureError.encodingFailed
        }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let flattened = context.makeImage() else {
            throw ScreenshotFeatureError.encodingFailed
        }
        return flattened
    }
}

public enum AtomicFileOperation: Equatable, Sendable {
    case temporaryFileCreated(URL)
    case fileSynchronized(URL)
    case renamed(from: URL, to: URL)
    case directorySynchronized(URL)
}

/// 将同目录临时文件原子发布到目标路径。
///
/// `replacingExisting == false` 不只是调用前检查：实现必须在最终 rename 时以排他
/// 语义拒绝已存在目标，避免其他进程在检查与发布之间创建文件后被意外覆盖。
public protocol ScreenshotAtomicWriting: Sendable {
    func write(
        _ data: Data,
        to destinationURL: URL,
        replacingExisting: Bool
    ) throws
}

public struct POSIXAtomicFileWriter: ScreenshotAtomicWriting {
    public typealias Observer = @Sendable (AtomicFileOperation) -> Void
    private let observer: Observer

    public init(observer: @escaping Observer = { _ in }) {
        self.observer = observer
    }

    public func write(
        _ data: Data,
        to destinationURL: URL,
        replacingExisting: Bool
    ) throws {
        let directory = destinationURL.deletingLastPathComponent()
        let temporaryURL = directory.appendingPathComponent(
            ".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)"
        )
        let descriptor = Darwin.open(temporaryURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw posixError(path: temporaryURL.path) }
        observer(.temporaryFileCreated(temporaryURL))

        var isOpen = true
        var shouldRemoveTemporary = true
        defer {
            if isOpen { _ = Darwin.close(descriptor) }
            if shouldRemoveTemporary { _ = Darwin.unlink(temporaryURL.path) }
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var remaining = rawBuffer.count
            var pointer = baseAddress
            while remaining > 0 {
                let written = Darwin.write(descriptor, pointer, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw posixError(path: temporaryURL.path)
                }
                guard written > 0 else { throw posixError(path: temporaryURL.path) }
                remaining -= written
                pointer = pointer.advanced(by: written)
            }
        }

        guard Darwin.fsync(descriptor) == 0 else { throw posixError(path: temporaryURL.path) }
        observer(.fileSynchronized(temporaryURL))
        guard Darwin.close(descriptor) == 0 else { throw posixError(path: temporaryURL.path) }
        isOpen = false

        let renameResult = if replacingExisting {
            Darwin.rename(temporaryURL.path, destinationURL.path)
        } else {
            Darwin.renamex_np(
                temporaryURL.path,
                destinationURL.path,
                UInt32(RENAME_EXCL)
            )
        }
        guard renameResult == 0 else {
            throw posixError(path: destinationURL.path)
        }
        shouldRemoveTemporary = false
        observer(.renamed(from: temporaryURL, to: destinationURL))

        let directoryDescriptor = Darwin.open(directory.path, O_RDONLY)
        guard directoryDescriptor >= 0 else { throw posixError(path: directory.path) }
        defer { _ = Darwin.close(directoryDescriptor) }
        guard Darwin.fsync(directoryDescriptor) == 0 else { throw posixError(path: directory.path) }
        observer(.directorySynchronized(directory))
    }

    private func posixError(path: String) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(errno),
            userInfo: [NSFilePathErrorKey: path]
        )
    }
}

public actor ScreenshotFileStore {
    private let rootURL: URL
    private let encoder: any ScreenshotImageEncoding
    private let writer: any ScreenshotAtomicWriting
    private let fileManager: FileManager
    private let now: @Sendable () -> Date

    public init(
        rootURL: URL,
        encoder: any ScreenshotImageEncoding = ImageIOScreenshotEncoder(),
        writer: any ScreenshotAtomicWriting = POSIXAtomicFileWriter(),
        fileManager: FileManager = .default,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.rootURL = rootURL.standardizedFileURL
        self.encoder = encoder
        self.writer = writer
        self.fileManager = fileManager
        self.now = now
    }

    public func purgeStaleFrozenImages(maxAge: TimeInterval = 0) {
        let canonicalRoot = rootURL.resolvingSymlinksInPath()
        let directory = canonicalRoot.appendingPathComponent("Frozen", isDirectory: true)
        guard fileManager.fileExists(atPath: directory.path),
              directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.standardizedFileURL.path else {
            return
        }
        for url in (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? [] {
            if maxAge <= 0 {
                try? fileManager.removeItem(at: url)
            } else if let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      now().timeIntervalSince(date) > maxAge {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    // 冻结帧不生成缩略图、不进入历史；异常退出留下的帧在服务启动或下一次截图时清理。
    public func storeFrozenImage(image: CGImage, display: ScreenshotDisplayDescriptor) throws -> ScreenshotArtifact {
        let canonicalRoot = rootURL.resolvingSymlinksInPath()
        let directory = canonicalRoot.appendingPathComponent("Frozen", isDirectory: true)
        guard directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.standardizedFileURL.path else {
            throw ScreenshotFeatureError.storageFailed(message: "冻结目录不能指向其他目录")
        }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        purgeStaleFrozenImages(maxAge: 300)
        let id = UUID()
        let path = "Frozen/\(id.uuidString.lowercased()).tiff"
        let data = try encodeFrozenImage(image, scaleFactor: display.scaleFactor)
        let url = try ScreenshotFeaturePaths(rootURL: rootURL).resolve(relativePath: path)
        do {
            try writer.write(data, to: url, replacingExisting: false)
            try Task.checkCancellation()
        } catch {
            try? fileManager.removeItem(at: url)
            throw error
        }
        return .init(id: id, createdAt: now(), captureMode: .fullScreen, relativePath: path,
            thumbnailRelativePath: nil, pointSize: .init(width: display.frame.width, height: display.frame.height),
            pixelSize: .init(width: Double(image.width), height: Double(image.height)), uniformTypeIdentifier: UTType.tiff.identifier,
            sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(), displays: [display])
    }

    // 选区出现前只需要冻结原始像素，无需在这条关键路径上压缩整个桌面。
    // TIFF 的无压缩模式保留像素、alpha、色彩空间和 DPI；正式产物仍按用户格式导出。
    private func encodeFrozenImage(_ image: CGImage, scaleFactor: Double) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil) else {
            throw ScreenshotFeatureError.encodingFailed
        }
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1],
            kCGImagePropertyDPIWidth: max(1, scaleFactor) * 72,
            kCGImagePropertyDPIHeight: max(1, scaleFactor) * 72
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ScreenshotFeatureError.encodingFailed }
        return data as Data
    }

    public func loadFrozenImage(_ artifact: ScreenshotArtifact) throws -> CapturedScreenImage {
        guard let source = CGImageSourceCreateWithURL(try frozenURL(for: artifact) as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ScreenshotFeatureError.targetUnavailable
        }
        return .init(image: image)
    }

    public func discardFrozenImages(_ artifacts: [ScreenshotArtifact]) throws {
        for artifact in artifacts {
            let url = try frozenURL(for: artifact)
            if fileManager.fileExists(atPath: url.path) { try fileManager.removeItem(at: url) }
        }
    }

    private func frozenURL(for artifact: ScreenshotArtifact) throws -> URL {
        // 同时允许此前的 PNG 冻结帧，确保更新前已开始的截图仍可清理。
        let fileExtension: String
        switch artifact.uniformTypeIdentifier {
        case UTType.png.identifier: fileExtension = "png"
        case UTType.tiff.identifier: fileExtension = "tiff"
        default: throw ScreenshotFeatureError.targetUnavailable
        }
        let name = "\(artifact.id.uuidString.lowercased()).\(fileExtension)"
        guard artifact.relativePath == "Frozen/\(name)" else { throw ScreenshotFeatureError.targetUnavailable }
        let expected = rootURL.resolvingSymlinksInPath().appendingPathComponent("Frozen").appendingPathComponent(name).standardizedFileURL
        let resolved = try ScreenshotFeaturePaths(rootURL: rootURL).resolve(relativePath: artifact.relativePath)
        guard resolved.standardizedFileURL.path == expected.path else { throw ScreenshotFeatureError.targetUnavailable }
        return resolved
    }

    public func store(
        image: CGImage,
        request: ScreenshotCaptureRequest,
        pointSize: ScreenshotSize,
        displays: [ScreenshotDisplayDescriptor]
    ) throws -> ScreenshotArtifact {
        try Task.checkCancellation()
        let descriptor = ScreenshotImageFormatDescriptor.for(request.output.format)
        let scaleFactor = displays.map(\.scaleFactor).max() ?? 1
        let encoded = try encoder.encode(image, options: request.output, scaleFactor: scaleFactor)
        try Task.checkCancellation()

        let createdAt = now()
        let components = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: createdAt)
        let year = String(format: "%04d", components.year ?? 0)
        let month = String(format: "%02d", components.month ?? 0)
        let relativeDirectory = "Captures/\(year)/\(month)"
        let directory = rootURL.appendingPathComponent(relativeDirectory, isDirectory: true)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw ScreenshotFeatureError.storageFailed(message: String(describing: error))
        }
        let filename = "\(request.id.uuidString.lowercased()).\(descriptor.filenameExtension)"
        let destination = directory.appendingPathComponent(filename)
        do {
            try writer.write(encoded, to: destination, replacingExisting: false)
            try Task.checkCancellation()
        } catch is CancellationError {
            // 捕获路径由请求 UUID 唯一命名，且使用排他写入；取消后可安全删除本次产物。
            try? fileManager.removeItem(at: destination)
            throw CancellationError()
        } catch {
            throw ScreenshotFeatureError.storageFailed(message: String(describing: error))
        }

        var thumbnailRelativePath: String?
        do {
            thumbnailRelativePath = try storeThumbnail(image: image, artifactID: request.id)
            try Task.checkCancellation()
        } catch is CancellationError {
            try? fileManager.removeItem(at: destination)
            if let thumbnailRelativePath {
                try? fileManager.removeItem(at: rootURL.appendingPathComponent(thumbnailRelativePath))
            }
            throw CancellationError()
        } catch {
            // 缩略图只用于捕获后的即时预览；生成失败不能覆盖已经成功的原图。
            thumbnailRelativePath = nil
        }

        let digest = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
        return ScreenshotArtifact(
            id: request.id,
            createdAt: createdAt,
            captureMode: request.mode,
            relativePath: "\(relativeDirectory)/\(filename)",
            thumbnailRelativePath: thumbnailRelativePath,
            pointSize: pointSize,
            pixelSize: .init(width: Double(image.width), height: Double(image.height)),
            uniformTypeIdentifier: descriptor.uniformTypeIdentifier,
            sha256: digest,
            displays: displays
        )
    }

    /// 将项目 JSON 与原图分离，并复用截图文件的 fsync + rename 原子写入协议。
    @discardableResult
    public func saveAnnotationProject(_ document: AnnotationDocument) throws -> String {
        try Task.checkCancellation()
        let relativePath = AnnotationProjectPaths.relativePath(documentID: document.id)
        let destination = try projectURL(for: relativePath)
        do {
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(document)
            try Task.checkCancellation()
            try writer.write(data, to: destination, replacingExisting: true)
            return relativePath
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ScreenshotFeatureError.storageFailed(message: String(describing: error))
        }
    }

    /// 读取失败或 JSON 损坏时返回仅含原图引用的文档，让编辑器仍能打开原截图。
    public func loadAnnotationProject(
        relativePath: String,
        fallbackDocument: AnnotationDocument
    ) throws -> AnnotationProjectLoadResult {
        let source = try projectURL(for: relativePath)
        guard fileManager.fileExists(atPath: source.path) else {
            return .init(
                document: fallbackDocument.restoringOriginalImage(
                    updatedAt: fallbackDocument.updatedAt
                ),
                status: .recoveredFromMissingProject
            )
        }
        do {
            let data = try Data(contentsOf: source, options: [.mappedIfSafe])
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            let document = try decoder.decode(AnnotationDocument.self, from: data)
            return .init(document: document, status: .loaded)
        } catch {
            return .init(
                document: fallbackDocument.restoringOriginalImage(
                    updatedAt: fallbackDocument.updatedAt
                ),
                status: .recoveredFromCorruptProject
            )
        }
    }

    /// 按项目图层渲染最终像素并导出到用户选定路径。原图始终从插件私有根目录
    /// 通过相对路径解析；目标必须是无路径遍历的绝对路径。只有调用方明确标记
    /// 用户已确认覆盖时，才允许原子替换已有文件。
    public func exportAnnotationDocument(
        _ request: AnnotationDocumentExportRequest
    ) throws -> AnnotationDocumentExportResult {
        try Task.checkCancellation()
        let source: URL
        do {
            source = try ScreenshotFeaturePaths(rootURL: rootURL).resolve(
                relativePath: request.document.sourceImageRelativePath
            )
        } catch {
            throw ScreenshotFeatureError.storageFailed(message: "截图源路径无效：\(error)")
        }
        guard fileManager.fileExists(atPath: source.path),
              let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
              let sourceImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            throw ScreenshotFeatureError.targetUnavailable
        }

        guard NSString(string: request.destinationPath).isAbsolutePath,
              !NSString(string: request.destinationPath).pathComponents.contains("..") else {
            throw ScreenshotFeatureError.storageFailed(message: "导出目标必须是无路径遍历的绝对路径")
        }
        let destination = request.destinationURL.standardizedFileURL
        try validateDestinationAvailability(
            destination,
            allowsOverwrite: request.allowsOverwrite
        )
        try validateExportExtension(destination, format: request.output.format)

        do {
            let rendered = try AnnotationRenderer().render(
                image: sourceImage,
                document: request.document
            )
            try Task.checkCancellation()
            // 从原图像素与文档 point 画布尺寸推算 scale；无法推算时保守使用 1。
            let canvasWidth = request.document.canvasSize.width
            let exportScale = canvasWidth > 0
                ? Double(sourceImage.width) / canvasWidth
                : 1.0
            let data = try encoder.encode(rendered, options: request.output, scaleFactor: exportScale)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try validateDestinationAvailability(
                destination,
                allowsOverwrite: request.allowsOverwrite
            )
            try writer.write(
                data,
                to: destination,
                replacingExisting: request.allowsOverwrite
            )
            try Task.checkCancellation()
            return AnnotationDocumentExportResult(destinationURL: destination)
        } catch is CancellationError {
            // 覆盖导出无法可靠恢复旧文件；原子 writer 只清理自身临时文件，
            // 此处绝不能删除用户原有或刚确认覆盖的目标。
            throw CancellationError()
        } catch let error as ScreenshotFeatureError {
            throw error
        } catch {
            throw ScreenshotFeatureError.storageFailed(message: "导出标注截图失败：\(error)")
        }
    }

    private func projectURL(for relativePath: String) throws -> URL {
        let components = NSString(string: relativePath).pathComponents
        guard components.count == 2,
              components.first == "Projects",
              relativePath.hasSuffix(".touch-annotation.json") else {
            throw ScreenshotFeatureError.storageFailed(message: "Invalid annotation project path")
        }
        do {
            return try ScreenshotFeaturePaths(rootURL: rootURL).resolve(relativePath: relativePath)
        } catch {
            throw ScreenshotFeatureError.storageFailed(message: String(describing: error))
        }
    }

    private func validateDestinationAvailability(
        _ destination: URL,
        allowsOverwrite: Bool
    ) throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: destination.path, isDirectory: &isDirectory) else {
            return
        }
        guard allowsOverwrite, !isDirectory.boolValue else {
            let message = isDirectory.boolValue ? "导出目标不能是目录" : "目标文件已存在"
            throw ScreenshotFeatureError.storageFailed(message: message)
        }
    }

    private func validateExportExtension(
        _ destination: URL,
        format: ScreenshotImageFormat
    ) throws {
        let actual = destination.pathExtension.lowercased()
        let allowed: Set<String> = switch format {
        case .png: ["png"]
        case .jpeg: ["jpg", "jpeg"]
        case .heif: ["heic", "heif"]
        }
        guard allowed.contains(actual) else {
            throw ScreenshotFeatureError.storageFailed(message: "导出文件扩展名与图片格式不匹配")
        }
    }

    private func storeThumbnail(image: CGImage, artifactID: UUID) throws -> String {
        try Task.checkCancellation()
        let thumbnail = try Self.makeThumbnail(image)
        let bytes = try ImageIOScreenshotEncoder().encode(
            thumbnail,
            options: .init(format: .png, quality: 1)
        )
        let relativeDirectory = "Thumbnails"
        let directory = rootURL.appendingPathComponent(relativeDirectory, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = "\(artifactID.uuidString.lowercased()).png"
        let destination = directory.appendingPathComponent(filename)
        do {
            try writer.write(bytes, to: destination, replacingExisting: false)
            try Task.checkCancellation()
        } catch is CancellationError {
            // 缩略图路径同样由 artifact UUID 唯一命名，排他写入后取消可安全清理。
            try? fileManager.removeItem(at: destination)
            throw CancellationError()
        }
        return "\(relativeDirectory)/\(filename)"
    }

    private static func makeThumbnail(_ image: CGImage) throws -> CGImage {
        let maximumWidth = 360.0
        let maximumHeight = 240.0
        let scale = min(
            1,
            maximumWidth / Double(max(1, image.width)),
            maximumHeight / Double(max(1, image.height))
        )
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ScreenshotFeatureError.encodingFailed
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let thumbnail = context.makeImage() else {
            throw ScreenshotFeatureError.encodingFailed
        }
        return thumbnail
    }
}
