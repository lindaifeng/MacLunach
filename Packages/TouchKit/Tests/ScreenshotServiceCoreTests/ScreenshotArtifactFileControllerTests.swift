import CoreGraphics
import Foundation
import ImageIO
import ScreenshotFeature
import ScreenshotServiceCore
import Testing

@Suite("ScreenshotArtifactFileController")
struct ScreenshotArtifactFileControllerTests {
    @Test("保存导出保留 Retina PNG 的完整像素、DPI 和原始字节")
    func exportsOriginalRetinaPNGWithoutResampling() throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var artifact = fileOperationArtifact(relativePath: "Captures/retina-original.png")
        artifact.thumbnailRelativePath = "Thumbnails/preview.png"
        var pixels = [UInt8]()
        for y in 0..<100 {
            for x in 0..<200 {
                let value: UInt8 = (x + y).isMultiple(of: 2) ? 255 : 0
                pixels.append(contentsOf: [value, value, value, 255])
            }
        }
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(CGImage(
            width: 200, height: 100, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: 800, space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        let originalData = try ImageIOScreenshotEncoder().encode(
            image, options: .init(format: .png, quality: 1), scaleFactor: 2
        )
        let source = root.appendingPathComponent(artifact.relativePath)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try originalData.write(to: source)
        let destination = root.appendingPathComponent("UserChosenDirectory/sharp.png")

        _ = try ScreenshotArtifactFileController(rootURL: root).export(
            .init(artifact: artifact, destinationURL: destination)
        )

        #expect(try Data(contentsOf: destination) == originalData)
        let savedSource = try #require(CGImageSourceCreateWithURL(destination as CFURL, nil))
        let saved = try #require(CGImageSourceCreateImageAtIndex(savedSource, 0, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(savedSource, 0, nil) as? [String: Any])
        #expect(saved.width == 200)
        #expect(saved.height == 100)
        let dpi = try #require((properties[kCGImagePropertyDPIWidth as String] as? NSNumber)?.doubleValue)
        #expect(abs(dpi - 144) < 0.1)
    }

    @Test("导出将私有截图复制到精确目标路径")
    func exportsArtifactToDestination() throws {
        let root = historyTemporaryRoot()
        let artifact = fileOperationArtifact(relativePath: "Captures/2026/07/source.png")
        let source = root.appendingPathComponent(artifact.relativePath)
        try FileManager.default.createDirectory(
            at: source.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("source-bytes".utf8).write(to: source)
        let destination = root.deletingLastPathComponent()
            .appendingPathComponent("Export-\(UUID().uuidString)/nested/result.png")
        defer { try? FileManager.default.removeItem(at: destination.deletingLastPathComponent().deletingLastPathComponent()) }
        let controller = ScreenshotArtifactFileController(rootURL: root)

        let result = try controller.export(.init(artifact: artifact, destinationURL: destination))

        #expect(result.destinationURL == destination.standardizedFileURL)
        #expect(try Data(contentsOf: destination) == Data("source-bytes".utf8))
    }

    @Test("路径遍历不能读取功能目录外文件")
    func rejectsTraversalSourcePath() throws {
        let root = historyTemporaryRoot()
        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).png")
        try Data("outside".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let artifact = fileOperationArtifact(relativePath: "../\(outside.lastPathComponent)")
        let destination = root.deletingLastPathComponent().appendingPathComponent("should-not-export-\(UUID().uuidString).png")
        let controller = ScreenshotArtifactFileController(rootURL: root)

        #expect(throws: ScreenshotFeatureError.self) {
            _ = try controller.export(.init(artifact: artifact, destinationURL: destination))
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test("目标已存在时拒绝覆盖")
    func refusesToOverwriteExistingDestination() throws {
        let root = historyTemporaryRoot()
        let artifact = fileOperationArtifact(relativePath: "Captures/source.png")
        let source = root.appendingPathComponent(artifact.relativePath)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: source)
        let destination = root.deletingLastPathComponent().appendingPathComponent("existing-\(UUID().uuidString).png")
        try Data("existing".utf8).write(to: destination)
        defer { try? FileManager.default.removeItem(at: destination) }
        let controller = ScreenshotArtifactFileController(rootURL: root)

        #expect(throws: ScreenshotFeatureError.self) {
            _ = try controller.export(.init(artifact: artifact, destinationURL: destination))
        }
        #expect(try Data(contentsOf: destination) == Data("existing".utf8))
    }

    @Test("系统保存面板确认替换时允许原子覆盖已有文件")
    func overwritesExistingDestinationWhenExplicitlyAllowed() throws {
        let root = historyTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let artifact = fileOperationArtifact(relativePath: "Captures/source.png")
        let source = root.appendingPathComponent(artifact.relativePath)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("new-content".utf8).write(to: source)
        let destination = root.deletingLastPathComponent().appendingPathComponent("existing-\(UUID().uuidString).png")
        try Data("old-content".utf8).write(to: destination)
        defer { try? FileManager.default.removeItem(at: destination) }
        let controller = ScreenshotArtifactFileController(rootURL: root)

        let result = try controller.export(
            .init(artifact: artifact, destinationURL: destination, allowsOverwrite: true)
        )
        #expect(result.destinationURL == destination.standardizedFileURL)
        #expect(try Data(contentsOf: destination) == Data("new-content".utf8))
    }

    @Test("拒绝伪造的相对导出目标")
    func rejectsRelativeDestinationPath() throws {
        let root = historyTemporaryRoot()
        let artifact = fileOperationArtifact(relativePath: "Captures/source.png")
        let source = root.appendingPathComponent(artifact.relativePath)
        try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("source".utf8).write(to: source)
        var request = ScreenshotArtifactExportRequest(
            artifact: artifact,
            destinationURL: root.appendingPathComponent("unused.png")
        )
        request.destinationPath = "relative/result.png"
        let controller = ScreenshotArtifactFileController(rootURL: root)

        #expect(throws: ScreenshotFeatureError.self) {
            _ = try controller.export(request)
        }
    }
}

private func fileOperationArtifact(relativePath: String) -> ScreenshotArtifact {
    ScreenshotArtifact(
        id: UUID(),
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        captureMode: .region,
        relativePath: relativePath,
        thumbnailRelativePath: nil,
        pointSize: .init(width: 100, height: 50),
        pixelSize: .init(width: 200, height: 100),
        uniformTypeIdentifier: "public.png",
        sha256: "file-operation-fixture",
        displays: []
    )
}
