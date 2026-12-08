import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum GIFRecordingAppendResult: Equatable, Sendable {
    case skipped
    case appended(frameCount: Int)
    case reachedDurationLimit
}

public struct GIFRecordingResult: Equatable, Sendable {
    public var outputURL: URL
    public var frameCount: Int
    public var duration: TimeInterval

    public init(outputURL: URL, frameCount: Int, duration: TimeInterval) {
        self.outputURL = outputURL
        self.frameCount = frameCount
        self.duration = duration
    }
}

public enum GIFRecordingError: Error, Equatable, Sendable {
    case invalidConfiguration
    case cannotCreateDestination
    case noFrames
    case alreadyFinished
    case encodingFailed
    case invalidTimestamp
}

public actor GIFRecordingEncoder {
    private let outputURL: URL
    private let frameInterval: TimeInterval
    private let maximumDuration: TimeInterval
    private let maximumPixelDimension: Int?
    private let destination: CGImageDestination
    private var firstTimestamp: TimeInterval?
    private var lastTimestamp: TimeInterval?
    private var pendingFrame: CGImage?
    private var encodedCentiseconds = 0
    private var elapsedToEncode: TimeInterval = 0
    private var frameCount = 0
    private var isFinished = false

    public init(
        outputURL: URL,
        framesPerSecond: Int = 15,
        maximumDuration: TimeInterval = 30,
        maximumPixelDimension: Int? = 1280
    ) throws {
        guard framesPerSecond > 0, maximumDuration > 0 else {
            throw GIFRecordingError.invalidConfiguration
        }
        self.outputURL = outputURL
        frameInterval = 1 / Double(framesPerSecond)
        self.maximumDuration = maximumDuration
        self.maximumPixelDimension = maximumPixelDimension.map { max(1, $0) }
        try? FileManager.default.removeItem(at: outputURL)
        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL,
            UTType.gif.identifier as CFString,
            0,
            nil
        ) else {
            throw GIFRecordingError.cannotCreateDestination
        }
        self.destination = destination
        CGImageDestinationSetProperties(destination, [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ] as CFDictionary)
    }

    public func append(_ image: CGImage, at timestamp: TimeInterval) throws -> GIFRecordingAppendResult {
        guard !isFinished else { throw GIFRecordingError.alreadyFinished }
        guard timestamp.isFinite else { throw GIFRecordingError.invalidTimestamp }
        if let lastTimestamp, timestamp < lastTimestamp { throw GIFRecordingError.invalidTimestamp }
        if let firstTimestamp, timestamp - firstTimestamp >= maximumDuration {
            return .reachedDurationLimit
        }
        if let lastTimestamp, timestamp - lastTimestamp + 0.000_001 < frameInterval { return .skipped }
        if let pendingFrame, let lastTimestamp {
            encode(pendingFrame, delay: timestamp - lastTimestamp)
        }
        if firstTimestamp == nil { firstTimestamp = timestamp }
        lastTimestamp = timestamp
        pendingFrame = downscaledIfNeeded(image)
        frameCount += 1
        return .appended(frameCount: frameCount)
    }

    private func encode(_ image: CGImage, delay: TimeInterval) {
        elapsedToEncode += delay
        let target = Int((elapsedToEncode * 100).rounded())
        let ticks = max(1, target - encodedCentiseconds)
        encodedCentiseconds += ticks
        let properties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: Double(ticks) / 100,
                kCGImagePropertyGIFUnclampedDelayTime: Double(ticks) / 100
            ]
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    }

    private func downscaledIfNeeded(_ image: CGImage) -> CGImage {
        guard let maxDim = maximumPixelDimension,
              max(image.width, image.height) > maxDim else {
            return image
        }
        let ratio = Double(maxDim) / Double(max(image.width, image.height))
        let targetWidth = max(1, Int((Double(image.width) * ratio).rounded()))
        let targetHeight = max(1, Int((Double(image.height) * ratio).rounded()))
        guard let context = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
        return context.makeImage() ?? image
    }

    public func finish(at stopTimestamp: TimeInterval? = nil) throws -> GIFRecordingResult {
        guard !isFinished else { throw GIFRecordingError.alreadyFinished }
        guard frameCount > 0 else { throw GIFRecordingError.noFrames }
        if let stopTimestamp, (!stopTimestamp.isFinite || stopTimestamp < (lastTimestamp ?? 0)) {
            throw GIFRecordingError.invalidTimestamp
        }
        if let pendingFrame, let lastTimestamp, let firstTimestamp {
            let end = min(stopTimestamp ?? (lastTimestamp + frameInterval), firstTimestamp + maximumDuration)
            encode(pendingFrame, delay: max(0.01, end - lastTimestamp))
        }
        pendingFrame = nil
        isFinished = true
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: outputURL)
            throw GIFRecordingError.encodingFailed
        }
        return .init(
            outputURL: outputURL,
            frameCount: frameCount,
            duration: Double(encodedCentiseconds) / 100
        )
    }

    public func cancel() {
        guard !isFinished else { return }
        isFinished = true
        pendingFrame = nil
        try? FileManager.default.removeItem(at: outputURL)
    }
}
