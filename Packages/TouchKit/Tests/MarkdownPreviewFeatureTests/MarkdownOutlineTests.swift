import XCTest
@testable import MarkdownPreviewFeature
final class MarkdownOutlineTests: XCTestCase {
    func testDocumentTypesDoNotClaimOtherTextOrRemoteURLs() {
        XCTAssertTrue(MarkdownDocuments.accepts(URL(fileURLWithPath: "/tmp/文档.MD")))
        XCTAssertTrue(MarkdownDocuments.accepts(URL(fileURLWithPath: "/tmp/a.markdown")))
        XCTAssertFalse(MarkdownDocuments.accepts(URL(fileURLWithPath: "/tmp/a.txt")))
        XCTAssertFalse(MarkdownDocuments.accepts(URL(string: "https://example.com/a.md")!))
    }

    func testResourceBasePreservesDocumentDirectoryAndEncodedNames() {
        let document = URL(fileURLWithPath: "/tmp/中文 空格/示例.md")
        let base = MarkdownDocuments.resourceBaseURL(for: document)
        let image = URL(string: "images/a.png", relativeTo: base)!.absoluteURL
        XCTAssertEqual(MarkdownDocuments.imageURL(for: image)?.path, "/tmp/中文 空格/images/a.png")
        let parentImage = URL(string: "../assets/b.png", relativeTo: base)!.absoluteURL
        XCTAssertEqual(MarkdownDocuments.imageURL(for: parentImage)?.path, "/tmp/assets/b.png")
        XCTAssertNil(MarkdownDocuments.imageURL(for: URL(string: "touch-markdown://document/tmp/passwords.txt")!))
        XCTAssertNil(MarkdownDocuments.imageURL(for: URL(string: "touch-markdown://assets/reader.js")!))
    }

    func testReaderResourcesAreBundledForOfflineUse() throws {
        for file in ["reader.js", "reader.css", "LICENSES.txt", "fonts/KaTeX_Main-Regular.woff2"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: MarkdownReaderResources.directoryURL.appendingPathComponent(file).path), file)
        }
    }
    func testLevelsDuplicatesAndEmptyHeadings() {
        let state = MarkdownOutlineBuilder().build(renderedHeadings: [(1," 标题 "),(2,"标题"),(6,"尾部"),(3,"   "),(7,"忽略")], mode: .reading)
        guard case let .available(headings) = state else { return XCTFail() }
        XCTAssertEqual(headings.map(\.level), [1,2,6])
        XCTAssertEqual(headings.map(\.id), ["标题", "标题-1", "尾部"])
    }
    func testEditingIsRestricted() {
        XCTAssertEqual(MarkdownOutlineBuilder().build(renderedHeadings: [(1,"A")], mode: .editing), .restricted(message: "切换到阅读或分栏模式以查看目录"))
    }

    func testOutlineKeepsRenderedAnchorInsteadOfRebuildingSourceAnchor() {
        let state = MarkdownOutlineBuilder().build(
            renderedHeadings: [.init(level: 2, title: "重复", anchor: "rendered-7")],
            mode: .split
        )

        guard case let .available(headings) = state else { return XCTFail() }
        XCTAssertEqual(headings.first?.id, "rendered-7")
    }

    func testEditingIsRestrictedWithoutSourceParsing() {
        XCTAssertEqual(
            MarkdownOutlineBuilder().build(
                renderedHeadings: [RenderedMarkdownHeading](),
                mode: .editing
            ),
            .restricted(message: "切换到阅读或分栏模式以查看目录")
        )
    }
    func testActiveHeadingUsesLastHeadingAboveViewport() {
        let headings = [MarkdownHeading(id:"a",level:1,title:"A",sourceIndex:0), MarkdownHeading(id:"b",level:2,title:"B",sourceIndex:1)]
        XCTAssertEqual(MarkdownOutlineBuilder().activeHeading(in: headings, visibleOffsets: ["a":-100,"b":10])?.id, "b")
    }
}
