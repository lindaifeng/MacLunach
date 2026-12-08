import AppKit
import CryptoKit
import Foundation
import XCTest
import WebKit
import MarkdownPreviewFeature
@testable import 触达

@MainActor
final class MarkdownPreviewOutlineBridgeTests: XCTestCase {
    func testDocumentModelDoesNotModifyFileUntilSavedAndKeepsSourceOnDiscard() {
        let model = MarkdownPreviewModel()
        let url = URL(fileURLWithPath: "/tmp/文档.md")
        model.load(content: "# 原文", from: url)
        XCTAssertFalse(model.hasUnsavedChanges)
        model.scrollPreview(to: "title")
        let revision = model.scrollRequestRevision
        model.scrollPreview(to: "title")
        XCTAssertEqual(model.scrollRequestRevision, revision + 1)
        model.source += "\n修改"
        XCTAssertTrue(model.hasUnsavedChanges)
        model.discardChanges()
        XCTAssertEqual(model.source, "# 原文")
        XCTAssertEqual(model.fileURL, url)
        XCTAssertFalse(model.hasUnsavedChanges)
    }

    func testNativeWebKitRendersMathMermaidAndLocalImages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("touch-reader-\(UUID()) 中文", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aR00AAAAASUVORK5CYII=")!
        try png.write(to: directory.appendingPathComponent("示例.png"))
        let messages = MarkdownReaderTestMessages()
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(MarkdownReaderSchemeHandler(), forURLScheme: "touch-markdown")
        configuration.userContentController.add(messages, name: "touchMarkdownAction")
        configuration.userContentController.add(messages, name: "touchMarkdownOutline")
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
        defer {
            configuration.userContentController.removeAllScriptMessageHandlers()
            webView.stopLoading()
        }
        let base = MarkdownDocuments.resourceBaseURL(for: directory.appendingPathComponent("文档.md"))
        webView.loadHTMLString(MarkdownReaderPage.html, baseURL: MarkdownReaderPage.baseURL)
        for _ in 0..<150 where !messages.ready { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(messages.ready, "离线渲染脚本必须成功加载")
        guard messages.ready else { return }
        let source = "# 标题\n\n公式 $E=mc^2$\n\n![本地图](示例.png)\n\n```mermaid\ngraph LR\n A[打开] --> B[阅读]\n```\n\n[下一篇](other.md)"
        let payload: [String: Any] = [
            "source": source, "document": "fixture", "baseURL": base.absoluteString,
            "fontSize": 16, "dark": false, "reduceMotion": true,
            "palette": ["primaryText": "#1d2330", "secondaryText": "#697184", "weakText": "#a2a9b8", "accent": "#536f9a", "surface": "#f4f6fa", "background": "#ffffff", "border": "#e6e9f0"]
        ]
        let literal = String(data: try JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!
        _ = try await javascript("void window.touchMarkdown.render(\(literal));", in: webView)
        var rendered = ""
        for _ in 0..<150 {
            rendered = try await javascript("JSON.stringify({math: !!document.querySelector('.katex'), diagram: !!document.querySelector('.mermaid-source svg'), diagramText: document.querySelector('.mermaid-source svg')?.textContent.includes('打开'), image: !!document.querySelector('.image-frame.loaded'), fonts: document.fonts.check('16px KaTeX_Main'), link: document.querySelector('article a')?.href})", in: webView)
            if rendered.contains("\"diagram\":true") && rendered.contains("\"image\":true") && rendered.contains("\"fonts\":true") { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(rendered.contains("\"math\":true"), rendered)
        XCTAssertTrue(rendered.contains("\"diagram\":true"), rendered)
        XCTAssertTrue(rendered.contains("\"image\":true"), rendered)
        XCTAssertTrue(rendered.contains("\"diagramText\":true"), rendered)
        XCTAssertTrue(rendered.contains("\"fonts\":true"), rendered)
        XCTAssertTrue(rendered.contains("other.md"), rendered)
        XCTAssertEqual(messages.headings.first?.title, "标题")
    }

    func testLineIndexKeepsUTF16LineNumbersAndRescansOnlyEditedLines() {
        let source = NSMutableString(string: String(repeating: "中文😀\r\n下一行\n", count: 50_000))
        var index = MarkdownLineStartIndex(source)
        XCTAssertEqual(index.starts.count, 100_001)
        let location = index.starts[80_000] + 2
        let range = NSRange(location: location, length: 2)
        source.replaceCharacters(in: range, with: "新\n行")
        index.update(source, editedRange: NSRange(location: location, length: 3), changeInLength: 1)
        XCTAssertEqual(index.starts, MarkdownLineStartIndex(source).starts)
        XCTAssertLessThan(index.scannedCharacterCount, 50)
        XCTAssertEqual(index.lineIndex(at: index.starts[80_003] + 1), 80_003)
        // 二分定位可见起点不重新扫描前面八万行。
        XCTAssertLessThan(index.scannedCharacterCount, 50)
    }

    func testRulerDrawingDoesNotLayOutTheEntireLargeDocument() {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 2_000_000))
        textView.layoutManager?.allowsNonContiguousLayout = true
        textView.textContainer?.containerSize = NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude)
        textView.string = String(repeating: "line text\n", count: 100_000)
        scrollView.documentView = textView
        let ruler = MarkdownLineNumberRulerView(scrollView: scrollView, textView: textView)
        scrollView.hasVerticalRuler = true
        scrollView.verticalRulerView = ruler
        scrollView.rulersVisible = true
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 60, pixelsHigh: 420,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        ruler.drawHashMarksAndLabels(in: NSRect(x: 0, y: 0, width: 60, height: 420))
        XCTAssertLessThan(textView.layoutManager!.firstUnlaidCharacterIndex(), 10_000)
        textView.textStorage?.replaceCharacters(in: NSRange(location: 5, length: 2), with: "new\nline")
        ruler.drawHashMarksAndLabels(in: NSRect(x: 0, y: 0, width: 60, height: 420))
        XCTAssertLessThan(textView.layoutManager!.firstUnlaidCharacterIndex(), 10_000)
    }

    func testLineIndexHandlesEditsAcrossCRLFAndTrailingEmptyLine() {
        let source = NSMutableString(string: "甲\r\n乙\n😀\r丙\u{2028}丁\u{2029}")
        var index = MarkdownLineStartIndex(source)
        var seed: UInt64 = 121
        let replacements = ["", "\r", "\n", "😀", "甲\r\n乙", "\u{2028}"]
        for _ in 0..<500 {
            seed = seed &* 6364136223846793005 &+ 1
            let location = Int(seed % UInt64(source.length + 1))
            let length = min(2, source.length - location)
            let replacement = replacements[Int(seed % UInt64(replacements.count))]
            source.replaceCharacters(in: NSRange(location: location, length: length), with: replacement)
            let inserted = (replacement as NSString).length
            index.update(source, editedRange: NSRange(location: location, length: inserted),
                         changeInLength: inserted - length)
            XCTAssertEqual(index.starts, MarkdownLineStartIndex(source).starts)
        }
    }

    func testResourceQueueLimitsConcurrencyAndSuppressesStoppedTasks() async throws {
        let gate = MarkdownResourceTestGate()
        let handler = MarkdownReaderSchemeHandler { _, isCancelled in
            gate.enter()
            defer { gate.leave() }
            gate.semaphore.wait()
            if isCancelled() { throw CancellationError() }
            return .init(data: Data([1]), mime: "image/png")
        }
        defer { for _ in 0..<6 { gate.semaphore.signal() }; handler.cancelAll() }
        let webView = WKWebView()
        let tasks = (0..<3).map { MarkdownSchemeTestTask("touch-markdown://document/\($0).png") }
        for task in tasks { handler.webView(webView, start: task) }
        for _ in 0..<200 where gate.entered < 2 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(gate.entered, 2)
        XCTAssertEqual(gate.maximumConcurrent, 2)
        handler.webView(webView, stop: tasks[0])
        for _ in 0..<3 { gate.semaphore.signal() }
        for _ in 0..<200 where !tasks[2].finished { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(tasks[0].events, [])
        XCTAssertEqual(tasks[1].events, ["response", "data", "finish"])
        XCTAssertEqual(tasks[2].events, ["response", "data", "finish"])
        XCTAssertEqual(gate.maximumConcurrent, 2)
        // 页面关闭取消后，队列仍允许随后重新加载。
        let stopped = MarkdownSchemeTestTask("touch-markdown://document/stopped.png")
        handler.webView(webView, start: stopped)
        handler.cancelAll()
        gate.semaphore.signal()
        let recovered = MarkdownSchemeTestTask("touch-markdown://document/recovered.png")
        handler.webView(webView, start: recovered)
        gate.semaphore.signal()
        for _ in 0..<200 where !recovered.finished { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(stopped.events, [])
        XCTAssertTrue(recovered.finished)
    }

    func testStopReenteredFromResponsePreventsDataAndFinish() async throws {
        let handler = MarkdownReaderSchemeHandler { _, _ in .init(data: Data([1]), mime: "image/png") }
        let webView = WKWebView()
        let task = MarkdownSchemeTestTask("touch-markdown://document/a.png")
        task.onResponse = { handler.webView(webView, stop: task) }
        defer { task.onResponse = nil }
        handler.webView(webView, start: task)
        for _ in 0..<200 where task.events.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(task.events, ["response"])
        handler.cancelAll()
    }

    func testResourceReadPreservesSizeTypePathAndCancellationChecks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("image.png")
        try Data([1, 2, 3]).write(to: image)
        let resourceURL = MarkdownDocuments.resourceBaseURL(for: directory.appendingPathComponent("a.md"))
            .appendingPathComponent("image.png")
        let loaded = try MarkdownReaderSchemeHandler.readResource(url: resourceURL, isCancelled: { false })
        XCTAssertEqual(loaded.data, Data([1, 2, 3]))
        XCTAssertEqual(loaded.mime, "image/png")
        XCTAssertThrowsError(try MarkdownReaderSchemeHandler.readResource(url: resourceURL, isCancelled: { true })) {
            XCTAssertTrue($0 is CancellationError)
        }
        let file = try FileHandle(forWritingTo: image)
        try file.truncate(atOffset: 32 * 1024 * 1024 + 1)
        try file.close()
        XCTAssertThrowsError(try MarkdownReaderSchemeHandler.readResource(url: resourceURL, isCancelled: { false })) {
            XCTAssertEqual(($0 as NSError).code, CocoaError.fileReadTooLarge.rawValue)
        }
        let text = directory.appendingPathComponent("private.txt")
        try Data([4]).write(to: text)
        let link = directory.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: text)
        let linkResource = resourceURL.deletingLastPathComponent().appendingPathComponent("link.png")
        for url in [linkResource, URL(string: "touch-markdown://assets/../private.txt")!,
                    resourceURL.deletingLastPathComponent().appendingPathComponent("private.txt")] {
            XCTAssertThrowsError(try MarkdownReaderSchemeHandler.readResource(url: url, isCancelled: { false }))
        }
    }

    private func javascript(_ script: String, in webView: WKWebView) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            webView.evaluateJavaScript(script) { result, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: result as? String ?? "") }
            }
        }
    }
    func testDOMHeadingsKeepTheirRenderedAnchorsWithoutChangingMarkdownSource() {
        let source = """
        # 重复

        ## 重复
        """
        let sourceHashBeforeExtraction = SHA256.hash(data: Data(source.utf8))
        let headings = MarkdownPreviewOutlineBridge.headings(from: [
            ["level": 1, "title": "重复", "anchor": "rendered-2"],
            ["level": 2, "title": "重复", "anchor": "rendered-7"]
        ])
        let sourceHashAfterExtraction = SHA256.hash(data: Data(source.utf8))

        XCTAssertEqual(headings.map(\.anchor), ["rendered-2", "rendered-7"])
        XCTAssertEqual(sourceHashBeforeExtraction, sourceHashAfterExtraction)
    }

    func testBridgeEscapesRenderedAnchorForJavaScript() {
        XCTAssertEqual(
            MarkdownPreviewOutlineBridge.scrollToHeadingScript(anchor: "section-\"two\""),
            "document.getElementById(\"section-\\\"two\\\"\")?.scrollIntoView({ behavior: 'smooth', block: 'start' });"
        )
    }
}

@MainActor
private final class MarkdownReaderTestMessages: NSObject, WKScriptMessageHandler {
    var ready = false
    var headings: [RenderedMarkdownHeading] = []

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "touchMarkdownOutline" {
            headings = MarkdownPreviewOutlineBridge.headings(from: message.body)
        } else if let body = message.body as? [String: Any], body["action"] as? String == "ready" {
            ready = true
        }
    }
}

@MainActor
private final class MarkdownSchemeTestTask: NSObject, @preconcurrency WKURLSchemeTask {
    let request: URLRequest
    var events: [String] = []
    var onResponse: (() -> Void)?
    var finished: Bool { events.contains("finish") || events.contains("failure") }

    init(_ url: String) { request = URLRequest(url: URL(string: url)!); super.init() }
    func didReceive(_ response: URLResponse) {
        XCTAssertTrue(Thread.isMainThread)
        events.append("response")
        onResponse?()
    }
    func didReceive(_ data: Data) { XCTAssertTrue(Thread.isMainThread); events.append("data") }
    func didFinish() { XCTAssertTrue(Thread.isMainThread); events.append("finish") }
    func didFailWithError(_ error: Error) { XCTAssertTrue(Thread.isMainThread); events.append("failure") }
}

private final class MarkdownResourceTestGate: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var total = 0
    private var concurrent = 0
    private var maximum = 0
    var entered: Int { lock.withLock { total } }
    var maximumConcurrent: Int { lock.withLock { maximum } }
    func enter() { lock.withLock { total += 1; concurrent += 1; maximum = max(maximum, concurrent) } }
    func leave() { lock.withLock { concurrent -= 1 } }
}
