import Foundation

public struct ScreenshotArtifactExportRequest: Codable, Equatable, Sendable {
    public var artifact: ScreenshotArtifact
    public var destinationPath: String
    public var allowsOverwrite: Bool

    public init(
        artifact: ScreenshotArtifact,
        destinationURL: URL,
        allowsOverwrite: Bool = false
    ) {
        self.artifact = artifact
        destinationPath = destinationURL.path
        self.allowsOverwrite = allowsOverwrite
    }

    private enum CodingKeys: String, CodingKey {
        case artifact
        case destinationPath
        case allowsOverwrite
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        artifact = try container.decode(ScreenshotArtifact.self, forKey: .artifact)
        destinationPath = try container.decode(String.self, forKey: .destinationPath)
        allowsOverwrite = try container.decodeIfPresent(Bool.self, forKey: .allowsOverwrite) ?? false
    }

    public var destinationURL: URL {
        URL(fileURLWithPath: destinationPath)
    }
}

public struct ScreenshotArtifactExportResult: Codable, Equatable, Sendable {
    public var destinationPath: String

    public init(destinationURL: URL) {
        destinationPath = destinationURL.path
    }

    public var destinationURL: URL {
        URL(fileURLWithPath: destinationPath)
    }
}

public struct ScreenshotArtifactDeletionRequest: Codable, Equatable, Sendable {
    public var artifact: ScreenshotArtifact

    public init(artifact: ScreenshotArtifact) {
        self.artifact = artifact
    }
}
