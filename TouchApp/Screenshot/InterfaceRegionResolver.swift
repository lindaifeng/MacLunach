import CoreGraphics
import Foundation
import ScreenshotFeature
import Vision

/// 从冻结画面中预计算可识别的界面区域。
///
/// 这里只使用截图开始时的静态图像，不读取其他应用的辅助功能树，也不要求额外权限。
/// 采样与区域计算只在每次截图开始时执行一次；鼠标移动时仅查询缓存，避免阻塞框选。
///
/// 识别分两层互补：
/// 1. 像素级连通域：相邻像素之间做「局部」颜色比较，而不是与区域种子色比较。
///    缓慢渐变可以逐像素传递、合并成整体；而任何明显的颜色台阶都会终止扩张，
///    带圆角边框的面板因此能整体成区。
/// 2. 分块均值区域：把采样图按 4×4 采样点分块取均值，用「相邻块均值差」逐块
///    向外合并，兜底像素层无法穿越的高频纹理（棋盘格、密集图表等）。
///
/// 此外窗口几何是硬边界：现代界面里相邻窗口、窗口与桌面的背景色常常只差几个
/// 灰阶，纯靠颜色会把它们并成一个跨窗口的巨大区域，吸附结果就会落在与指针无关的
/// 大框上。因此连通域不允许跨越窗口边界（也不允许从桌面进入窗口）。
struct InterfaceRegionResolver: @unchecked Sendable {
    private struct Region: Sendable {
        let bounds: CGRect
    }

    /// 像素层：相邻像素之间允许的最大单通道差与三通道差之和。
    private static let pixelStepMaxChannelDelta = 12
    private static let pixelStepTotalDelta = 24
    /// 分块层：相邻块均值允许的最大单通道差与三通道差之和（较宽松，兜底用）。
    private static let tileMaxChannelDelta: Double = 24
    private static let tileTotalDelta: Double = 48
    /// 可选区域的最小尺寸（卡片/面板级）。粒度目标只有“窗口内的大块内容”，
    /// 64 pt 的下限把列表行、按钮、图标、分割线等小元素全部挡在候选之外，
    /// 识别只对足够大的界面块生效，牺牲细粒度换取稳定性；更细的意图交给手动拖拽。
    private static let minimumRegionWidth: CGFloat = 64
    private static let minimumRegionHeight: CGFloat = 64

    private let display: ScreenshotDisplayDescriptor
    private let sampleSize: CGSize
    private let regions: [Region]
    private let regionIndexByPixel: [Int]

    private let tileEdge: Int
    private let tileRegions: [Region]
    private let tileRegionIndexByTile: [Int]

    /// 每个采样点所属窗口的序号；-1 表示不在任何窗口内（桌面、菜单栏、程序坞等）。
    private let windowIndexBySample: [Int]
    /// 每个窗口的 Vision 矩形候选（桌面坐标）。
    private let panelCandidatesByWindow: [Int: [CGRect]]
    /// 每个窗口用于回退的最大内容块（桌面坐标）；识别失败时优先于整窗返回。
    private let largestContentByWindow: [Int: CGRect]

    init?(
        image: CGImage,
        display: ScreenshotDisplayDescriptor,
        windowFrames: [CGRect] = []
    ) {
        guard display.frame.width > 0, display.frame.height > 0,
              image.width > 0, image.height > 0 else { return nil }
        self.display = display

        // 320×240 采样（约 7.7 万点）让 24×24 pt 的最小可选区域也有 4 个以上采样点支撑，
        // 边界更准；识别仍然只在截图开始时执行一次，不随 Retina 分辨率放大成本。
        let width = min(320, image.width)
        let height = min(240, image.height)
        sampleSize = CGSize(width: width, height: height)
        guard let bytes = Self.sample(image, width: width, height: height) else { return nil }

        let displayFrame = CGRect(
            x: display.frame.x,
            y: display.frame.y,
            width: display.frame.width,
            height: display.frame.height
        )
        windowIndexBySample = Self.windowIndices(
            frames: windowFrames,
            displayFrame: displayFrame,
            width: width,
            height: height
        )

        (regions, regionIndexByPixel) = Self.pixelRegions(
            bytes: bytes,
            width: width,
            height: height,
            windowIndex: windowIndexBySample
        )

        let edge = 4
        tileEdge = edge
        (tileRegions, tileRegionIndexByTile) = Self.tileRegions(
            bytes: bytes,
            width: width,
            height: height,
            tileEdge: edge,
            windowIndex: windowIndexBySample
        )

        // 面板级矩形候选：用 Vision 在冻结帧上检测矩形轮廓，
        //     低对比度的圆角卡片、玻璃面板也能被贴出来；颜色近似但无边界的块不会成为候选。
        // P2：每个窗口预计算最大内容块（窗口中心所在的连通域），供识别失败时优先回退。
        let detectedRects = Self.detectRectangles(in: image, displayFrame: displayFrame)
        var panels: [Int: [CGRect]] = [:]
        for (index, windowFrame) in windowFrames.enumerated() {
            let clippedRects = detectedRects.compactMap { rect -> CGRect? in
                let clipped = rect.intersection(windowFrame)
                // 面板粒度：与颜色候选同一档下限，另加 4pt 容忍检测误差。
                guard clipped.width >= Self.minimumRegionWidth + 4,
                      clipped.height >= Self.minimumRegionHeight + 4 else { return nil }
                // 与窗口本体几乎等大的矩形就是「整个窗口」，作为候选没有收紧价值；
                // 但窗口内的文件框本身可能占满大部分窗口，因此只排除「四边都贴到窗口边」。
                let touchesAllSides = abs(clipped.minX - windowFrame.minX) <= 2
                    && abs(clipped.maxX - windowFrame.maxX) <= 2
                    && abs(clipped.minY - windowFrame.minY) <= 2
                    && abs(clipped.maxY - windowFrame.maxY) <= 2
                guard !touchesAllSides else { return nil }
                return clipped.insetBy(dx: 2, dy: 2)
            }
            if !clippedRects.isEmpty { panels[index] = clippedRects }
        }
        panelCandidatesByWindow = panels
        largestContentByWindow = Self.largestContentByWindow(
            windowFrames: windowFrames,
            displayFrame: displayFrame,
            bytes: bytes,
            width: width,
            height: height,
            regionIndexByPixel: regionIndexByPixel,
            regions: regions,
            windowIndexBySample: windowIndexBySample
        )
    }

    /// 返回桌面虚拟坐标中的界面区域。小色块与文字本身不会成为选区；
    /// 指针落在文字、图标或渐变上时，会寻找承载它们的界面区域。
    func region(at point: CGPoint) -> CGRect? {
        let displayFrame = CGRect(
            x: display.frame.x,
            y: display.frame.y,
            width: display.frame.width,
            height: display.frame.height
        )
        guard displayFrame.contains(point) else { return nil }
        let x = min(Int(sampleSize.width) - 1, max(0, Int(
            (point.x - displayFrame.minX) / displayFrame.width * sampleSize.width
        )))
        let y = min(Int(sampleSize.height) - 1, max(0, Int(
            (point.y - displayFrame.minY) / displayFrame.height * sampleSize.height
        )))

        let width = Int(sampleSize.width)
        let windowIndex = windowIndexBySample[y * width + x]

        // 三类候选平等参与比较，最终取「覆盖指针且面积最小」的那个：
        // - Vision 检测到的矩形面板：几何边界，低对比度但看得见的卡片能贴出来；
        //   已经在生成时限制为「明显小于窗口本体」，因此不会用整窗轮廓挤掉更贴的候选；
        // - 像素连通域：相邻连续性决定，能停在圆角边框与玻璃描边上；
        // - 分块均值域：兜底高频纹理。
        // 不再对像素候选做「绕圈色阶」校验：实测那种校验会把带真实边框的卡片误杀
        // （圆角卡片用例的可见比例只有 0.16），得不偿失。
        var candidates: [CGRect] = []
        if windowIndex >= 0, let panels = panelCandidatesByWindow[windowIndex] {
            candidates.append(contentsOf: panels.filter { $0.contains(point) })
        }
        if let pixel = usablePixelRegion(atX: x, y: y, in: displayFrame) {
            candidates.append(pixel)
        }
        if let block = usableTileRegion(atX: x, y: y, in: displayFrame) {
            candidates.append(block)
        }
        if let best = candidates.min(by: { $0.width * $0.height < $1.width * $1.height }) {
            return best
        }

        // 指针正好落在文字、图标、细描边这类自身不可选的元素上时，
        // 向外逐圈寻找「外接框仍覆盖指针」的承载区域，取其中最小（最贴合）的。
        if let nearby = coveringRegionNear(x: x, y: y, point: point, in: displayFrame) {
            return nearby
        }

        // 最后：识别失败时优先给窗口内最大内容块，而不是直接回退整窗。
        if windowIndex >= 0,
           let content = largestContentByWindow[windowIndex],
           content.contains(point) {
            return content
        }
        return nil
    }

    // MARK: - 区域查询

    private func usablePixelRegion(atX x: Int, y: Int, in displayFrame: CGRect) -> CGRect? {
        let width = Int(sampleSize.width)
        let height = Int(sampleSize.height)
        guard x >= 0, x < width, y >= 0, y < height else { return nil }
        let label = regionIndexByPixel[y * width + x]
        guard regions.indices.contains(label) else { return nil }
        return frame(for: regions[label].bounds, in: displayFrame)
    }

    private func usableTileRegion(atX x: Int, y: Int, in displayFrame: CGRect) -> CGRect? {
        let tilesX = Int(sampleSize.width) / tileEdge
        let tilesY = Int(sampleSize.height) / tileEdge
        guard tilesX > 0, tilesY > 0 else { return nil }
        let tileX = min(tilesX - 1, max(0, x / tileEdge))
        let tileY = min(tilesY - 1, max(0, y / tileEdge))
        return usableTileRegion(atTileX: tileX, tileY: tileY, in: displayFrame)
    }

    private func usableTileRegion(atTileX tileX: Int, tileY: Int, in displayFrame: CGRect) -> CGRect? {
        let tilesX = Int(sampleSize.width) / tileEdge
        let tilesY = Int(sampleSize.height) / tileEdge
        guard tileX >= 0, tileX < tilesX, tileY >= 0, tileY < tilesY else { return nil }
        let label = tileRegionIndexByTile[tileY * tilesX + tileX]
        guard tileRegions.indices.contains(label) else { return nil }
        return frame(for: tileRegions[label].bounds, in: displayFrame)
    }

    /// 指针附近寻找外接框仍覆盖指针的承载区域；先在像素层逐圈找，
    /// 找不到再用分块层（覆盖更远、粒度更粗）。
    private func coveringRegionNear(
        x: Int,
        y: Int,
        point: CGPoint,
        in displayFrame: CGRect
    ) -> CGRect? {
        for radius in 1...12 {
            var best: (area: CGFloat, frame: CGRect)?
            forEachPointOnRing(radius: radius, center: (x, y)) { px, py in
                guard let candidate = usablePixelRegion(atX: px, y: py, in: displayFrame),
                      candidate.contains(point) else { return }
                let area = candidate.width * candidate.height
                if area < (best?.area ?? .greatestFiniteMagnitude) {
                    best = (area, candidate)
                }
            }
            if let best { return best.frame }
        }

        for radius in 1...6 {
            var best: (area: CGFloat, frame: CGRect)?
            forEachPointOnRing(radius: radius * tileEdge, center: (x, y)) { px, py in
                guard let candidate = usableTileRegion(atX: px, y: py, in: displayFrame),
                      candidate.contains(point) else { return }
                let area = candidate.width * candidate.height
                if area < (best?.area ?? .greatestFiniteMagnitude) {
                    best = (area, candidate)
                }
            }
            if let best { return best.frame }
        }
        return nil
    }

    private func forEachPointOnRing(radius: Int, center: (Int, Int), _ body: (Int, Int) -> Void) {
        guard radius > 0 else { return }
        for offsetY in -radius...radius {
            for offsetX in -radius...radius where max(abs(offsetX), abs(offsetY)) == radius {
                body(center.0 + offsetX, center.1 + offsetY)
            }
        }
    }

    /// 采样坐标外接框转桌面坐标，并套用可选性过滤。
    /// 只有卡片、面板等大块界面（≥64×64 pt）成为候选；列表行、按钮、图标与
    /// 分割线这类小元素一律不进入自动吸附，需要精确截取时由手动拖拽完成。
    private func frame(for sampleBounds: CGRect, in displayFrame: CGRect) -> CGRect? {
        let frame = CGRect(
            x: displayFrame.minX + sampleBounds.minX / sampleSize.width * displayFrame.width,
            y: displayFrame.minY + sampleBounds.minY / sampleSize.height * displayFrame.height,
            width: sampleBounds.width / sampleSize.width * displayFrame.width,
            height: sampleBounds.height / sampleSize.height * displayFrame.height
        )
        guard frame.width >= Self.minimumRegionWidth,
              frame.height >= Self.minimumRegionHeight,
              frame.width <= displayFrame.width * 0.95,
              frame.height <= displayFrame.height * 0.95,
              frame.width / frame.height <= 48,
              frame.height / frame.width <= 48 else { return nil }
        return frame
    }

    // MARK: - 区域预计算

    private static func windowIndices(
        frames: [CGRect],
        displayFrame: CGRect,
        width: Int,
        height: Int
    ) -> [Int] {
        var indices = [Int](repeating: -1, count: width * height)
        guard !frames.isEmpty else { return indices }
        for sampleY in 0..<height {
            let pointY = displayFrame.minY + (Double(sampleY) + 0.5) / Double(height) * displayFrame.height
            for sampleX in 0..<width {
                let pointX = displayFrame.minX + (Double(sampleX) + 0.5) / Double(width) * displayFrame.width
                let point = CGPoint(x: pointX, y: pointY)
                for (index, frame) in frames.enumerated() where frame.contains(point) {
                    indices[sampleY * width + sampleX] = index
                    break
                }
            }
        }
        return indices
    }

    /// 像素级连通域。相邻像素之间做局部比较而不是与种子色比较：
    /// 缓慢渐变能一路传递（渐变工具栏整体成区），而任何局部颜色台阶都会终止扩张。
    /// 同时连通域不允许跨越窗口边界，避免不同窗口的近同色背景被并成一个大区域。
    private static func pixelRegions(
        bytes: [UInt8],
        width: Int,
        height: Int,
        windowIndex: [Int]
    ) -> (regions: [Region], labels: [Int]) {
        var labels = [Int](repeating: -1, count: width * height)
        var discoveredRegions: [Region] = []
        let rowStride = width * 4
        for startY in 0..<height {
            for startX in 0..<width {
                let start = startY * width + startX
                guard labels[start] == -1 else { continue }
                let startWindow = windowIndex[start]
                let label = discoveredRegions.count
                var queue = [start]
                labels[start] = label
                var cursor = 0
                var minX = startX
                var maxX = startX
                var minY = startY
                var maxY = startY

                while cursor < queue.count {
                    let pixel = queue[cursor]
                    cursor += 1
                    let x = pixel % width
                    let y = pixel / width
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                    let offset = y * rowStride + x * 4
                    let current = (bytes[offset], bytes[offset + 1], bytes[offset + 2])
                    for (nextX, nextY) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] {
                        guard nextX >= 0, nextX < width, nextY >= 0, nextY < height else { continue }
                        let next = nextY * width + nextX
                        guard labels[next] == -1, windowIndex[next] == startWindow else { continue }
                        let nextOffset = nextY * rowStride + nextX * 4
                        guard isLocallySimilar(bytes, at: nextOffset, to: current) else { continue }
                        labels[next] = label
                        queue.append(next)
                    }
                }

                discoveredRegions.append(Region(
                    bounds: CGRect(
                        x: minX,
                        y: minY,
                        width: maxX - minX + 1,
                        height: maxY - minY + 1
                    )
                ))
            }
        }
        return (discoveredRegions, labels)
    }

    /// 分块均值区域。每块取均值抹平文字与细线的噪声，相邻块之间做局部比较；
    /// 同样不允许跨越窗口边界。
    private static func tileRegions(
        bytes: [UInt8],
        width: Int,
        height: Int,
        tileEdge edge: Int,
        windowIndex: [Int]
    ) -> (regions: [Region], labels: [Int]) {
        let tilesX = width / edge
        let tilesY = height / edge
        guard tilesX > 0, tilesY > 0 else { return ([], []) }

        let rowStride = width * 4
        let tilePixelCount = Double(edge * edge)
        var means = [Double](repeating: 0, count: tilesX * tilesY * 3)
        var tileWindowIndex = [Int](repeating: -1, count: tilesX * tilesY)
        for tileY in 0..<tilesY {
            for tileX in 0..<tilesX {
                var red = 0
                var green = 0
                var blue = 0
                for localY in 0..<edge {
                    for localX in 0..<edge {
                        let offset = (tileY * edge + localY) * rowStride + (tileX * edge + localX) * 4
                        red += Int(bytes[offset])
                        green += Int(bytes[offset + 1])
                        blue += Int(bytes[offset + 2])
                    }
                }
                let index = (tileY * tilesX + tileX) * 3
                means[index] = Double(red) / tilePixelCount
                means[index + 1] = Double(green) / tilePixelCount
                means[index + 2] = Double(blue) / tilePixelCount
                tileWindowIndex[tileY * tilesX + tileX] = windowIndex[tileY * edge * width + tileX * edge]
            }
        }

        var labels = [Int](repeating: -1, count: tilesX * tilesY)
        var discoveredRegions: [Region] = []
        for startTile in 0..<(tilesX * tilesY) {
            guard labels[startTile] == -1 else { continue }
            let startWindow = tileWindowIndex[startTile]
            let label = discoveredRegions.count
            var queue = [startTile]
            labels[startTile] = label
            var cursor = 0
            var minX = startTile % tilesX
            var maxX = minX
            var minY = startTile / tilesX
            var maxY = minY

            while cursor < queue.count {
                let tile = queue[cursor]
                cursor += 1
                let tileX = tile % tilesX
                let tileY = tile / tilesX
                minX = min(minX, tileX)
                maxX = max(maxX, tileX)
                minY = min(minY, tileY)
                maxY = max(maxY, tileY)
                for (nextX, nextY) in [(tileX - 1, tileY), (tileX + 1, tileY), (tileX, tileY - 1), (tileX, tileY + 1)] {
                    guard nextX >= 0, nextX < tilesX, nextY >= 0, nextY < tilesY else { continue }
                    let next = nextY * tilesX + nextX
                    guard labels[next] == -1, tileWindowIndex[next] == startWindow else { continue }
                    guard isSimilarMean(means, at: next, to: tile) else { continue }
                    labels[next] = label
                    queue.append(next)
                }
            }

            discoveredRegions.append(Region(
                bounds: CGRect(
                    x: minX * edge,
                    y: minY * edge,
                    width: (maxX - minX + 1) * edge,
                    height: (maxY - minY + 1) * edge
                )
            ))
        }
        return (discoveredRegions, labels)
    }

    // MARK: - 面板级矩形候选器

    static func rectangleRequest(displayFrame: CGRect) -> VNDetectRectanglesRequest {
        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 40
        request.minimumConfidence = 0.4
        request.minimumAspectRatio = 0.08
        // Vision 的容差单位是度，不是弧度；minimumSize 相对图像短边。
        request.quadratureTolerance = 10
        request.minimumSize = Float(min(1, minimumRegionWidth / max(1, min(displayFrame.width, displayFrame.height))))
        return request
    }

    /// 用 Vision 在冻结帧上检测矩形轮廓（只读已截到的图像，不需要任何额外权限）。
    /// 返回桌面虚拟坐标中的矩形；检测失败或图像不可用时返回空数组。
    private static func detectRectangles(
        in image: CGImage,
        displayFrame: CGRect
    ) -> [CGRect] {
        let request = rectangleRequest(displayFrame: displayFrame)

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }
        guard let observations = request.results else { return [] }

        // Vision 归一化坐标原点在图像左下、y 向上；桌面坐标原点在左上、y 向下。
        let pointPerPixelX = displayFrame.width / CGFloat(image.width)
        let pointPerPixelY = displayFrame.height / CGFloat(image.height)
        return observations.compactMap { observation in
            let corners = [
                observation.topLeft,
                observation.topRight,
                observation.bottomRight,
                observation.bottomLeft
            ]
            let points = corners.map { corner in
                CGPoint(
                    x: displayFrame.minX + corner.x * CGFloat(image.width) * pointPerPixelX,
                    y: displayFrame.minY + (1 - corner.y) * CGFloat(image.height) * pointPerPixelY
                )
            }
            let minX = points.map(\.x).min() ?? 0
            let maxX = points.map(\.x).max() ?? 0
            let minY = points.map(\.y).min() ?? 0
            let maxY = points.map(\.y).max() ?? 0
            let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            guard rect.width > 0, rect.height > 0 else { return nil }
            return rect
        }
    }

    /// 每个窗口的最大内容块：取窗口中心采样点所在的连通域，用于识别失败时的回退。
    private static func largestContentByWindow(
        windowFrames: [CGRect],
        displayFrame: CGRect,
        bytes: [UInt8],
        width: Int,
        height: Int,
        regionIndexByPixel: [Int],
        regions: [Region],
        windowIndexBySample: [Int]
    ) -> [Int: CGRect] {
        var result: [Int: CGRect] = [:]
        guard width > 0, height > 0 else { return result }
        for (index, windowFrame) in windowFrames.enumerated() {
            let centerX = (windowFrame.midX - displayFrame.minX) / displayFrame.width * Double(width)
            let centerY = (windowFrame.midY - displayFrame.minY) / displayFrame.height * Double(height)
            let x = min(width - 1, max(0, Int(centerX)))
            let y = min(height - 1, max(0, Int(centerY)))
            guard windowIndexBySample[y * width + x] == index else { continue }
            let label = regionIndexByPixel[y * width + x]
            guard regions.indices.contains(label) else { continue }
            let bounds = regions[label].bounds
            let frame = CGRect(
                x: displayFrame.minX + bounds.minX / Double(width) * displayFrame.width,
                y: displayFrame.minY + bounds.minY / Double(height) * displayFrame.height,
                width: bounds.width / Double(width) * displayFrame.width,
                height: bounds.height / Double(height) * displayFrame.height
            )
            guard frame.width >= Self.minimumRegionWidth,
                  frame.height >= Self.minimumRegionHeight,
                  frame.width <= windowFrame.width * 0.97,
                  frame.height <= windowFrame.height * 0.97 else { continue }
            result[index] = frame
        }
        return result
    }

    private static func isSimilarMean(_ means: [Double], at next: Int, to current: Int) -> Bool {
        let red = abs(means[next * 3] - means[current * 3])
        let green = abs(means[next * 3 + 1] - means[current * 3 + 1])
        let blue = abs(means[next * 3 + 2] - means[current * 3 + 2])
        return max(red, green, blue) <= tileMaxChannelDelta
            && red + green + blue <= tileTotalDelta
    }

    private static func isLocallySimilar(
        _ bytes: [UInt8],
        at offset: Int,
        to current: (UInt8, UInt8, UInt8)
    ) -> Bool {
        let red = abs(Int(bytes[offset]) - Int(current.0))
        let green = abs(Int(bytes[offset + 1]) - Int(current.1))
        let blue = abs(Int(bytes[offset + 2]) - Int(current.2))
        return max(red, green, blue) <= pixelStepMaxChannelDelta
            && red + green + blue <= pixelStepTotalDelta
    }

    private static func sample(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let success: Bool = bytes.withUnsafeMutableBytes { buffer in
            guard let baseAddress = buffer.baseAddress,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: baseAddress,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return success ? bytes : nil
    }
}
