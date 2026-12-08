# 超级右键剪切移动实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use `executing-plans` to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 为 Finder 超级右键实现安全的“剪切”和“粘贴到此处”工作流，支持多选、冲突策略和跨卷安全移动。

**Architecture:** `SuperRightFeature` 保存版本化的移动剪贴板和构建动态菜单；Finder Extension 捕获上下文并通过现有原子中继分发动作；FileActionService 预检并执行同卷移动或跨卷复制、校验、删除。发生同名冲突时主应用显示轻量决策窗口，再将用户选择作为新请求显式提交；服务从不静默覆盖。

**Tech Stack:** Swift 6、Foundation/FileManager、Swift Package、NSXPCConnection、Finder Sync、XCTest。

---

### Task 1: 移动剪贴板领域模型与原子存储

**Files:**
- Create: `Packages/TouchKit/Sources/SuperRightFeature/MoveClipboard.swift`
- Create: `Packages/TouchKit/Tests/FeaturePluginTests/MoveClipboardTests.swift`
- Modify: `Packages/TouchKit/Sources/SuperRightFeature/SuperRightConfiguration.swift`

- [ ] **Step 1: 写入失败测试**

```swift
func testMoveClipboardRoundTripRejectsExpiredAndChangedSources() throws {
    let root = try TemporaryDirectory.make()
    let source = root.appendingPathComponent("source.txt")
    try Data("source".utf8).write(to: source)
    let store = MoveClipboardStore(url: root.appendingPathComponent("move.json"))
    let snapshot = try MoveClipboardSnapshot.capture(urls: [source], now: .now)
    try store.save(snapshot)
    XCTAssertEqual(try store.loadValid(now: .now)?.items.map(\.url), [source.standardizedFileURL])
    try Data("replacement".utf8).write(to: source, options: .atomic)
    XCTAssertThrowsError(try store.loadValid(now: .now))
}
```

- [ ] **Step 2: 运行测试并确认失败**

Run: `swift test --package-path Packages/TouchKit --filter MoveClipboardTests/testMoveClipboardRoundTripRejectsExpiredAndChangedSources`

Expected: 编译失败，提示 `MoveClipboardStore`、`MoveClipboardSnapshot` 不存在。

- [ ] **Step 3: 实现最小持久化模型**

```swift
public struct MoveClipboardItem: Codable, Equatable, Sendable {
    public let url: URL
    public let resourceIdentifier: Data
    public let isDirectory: Bool
}

public struct MoveClipboardSnapshot: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public let version: Int
    public let items: [MoveClipboardItem]
    public let createdAt: Date
    public let expiresAt: Date
}

public struct MoveClipboardStore: Sendable {
    public func save(_ snapshot: MoveClipboardSnapshot) throws
    public func loadValid(now: Date = .now) throws -> MoveClipboardSnapshot?
    public func clear() throws
}
```

`capture` 必须使用 `.fileResourceIdentifierKey`、标准化文件 URL 和目录资源值；保存使用 `Data.write(options: .atomic)`，加载时拒绝未知版本、过期、空项目和资源标识不匹配的来源。

- [ ] **Step 4: 运行测试并确认通过**

Run: `swift test --package-path Packages/TouchKit --filter MoveClipboardTests`

Expected: `MoveClipboardTests` 全部通过。

### Task 2: 动态剪切与粘贴菜单描述

**Files:**
- Modify: `Packages/TouchKit/Sources/SuperRightFeature/SuperRightConfiguration.swift`
- Modify: `Packages/TouchKit/Tests/FeaturePluginTests/BuiltInFeatureTests.swift`

- [ ] **Step 1: 写入失败测试**

```swift
func testMenuShowsCutForSelectionAndPasteOnlyForValidTarget() throws {
    let source = try fixtureFile(named: "source.txt")
    let destination = try fixtureDirectory(named: "destination")
    let clipboard = try MoveClipboardSnapshot.capture(urls: [source], now: .now)
    let builder = FinderMenuBuilder(configuration: .init(), pendingMove: clipboard)
    XCTAssertTrue(builder.build(for: .init(targetedURL: source, selectedURLs: [source]))
        .contains { $0.command == .cut(urls: [source]) })
    XCTAssertTrue(builder.build(for: .init(targetedURL: destination, selectedURLs: []))
        .contains { $0.command == .paste(destination: destination, conflictPolicy: .cancel) })
}
```

- [ ] **Step 2: 运行测试并确认失败**

Run: `swift test --package-path Packages/TouchKit --filter BuiltInFeatureTests/testMenuShowsCutForSelectionAndPasteOnlyForValidTarget`

Expected: 编译失败，提示 `.paste`、`pendingMove` 或 `MoveConflictPolicy` 不存在。

- [ ] **Step 3: 增加命令与菜单输入**

```swift
public enum MoveConflictPolicy: String, Codable, Sendable { case skip, keepBoth, cancel }

public enum FinderMenuCommand: Equatable, Sendable {
    case cut(urls: [URL])
    case paste(destination: URL, conflictPolicy: MoveConflictPolicy)
    // 既有命令保持不变
}

public init(
    configuration: SuperRightFeatureConfiguration,
    pendingMove: MoveClipboardSnapshot? = nil
)
```

当剪切动作启用且有选中项时生成“剪切”；当有未过期待移动项、目标是目录、目标不等于任何来源父目录/来源本身时生成“粘贴到此处”。动态粘贴不写入 `actions` 配置数组。

- [ ] **Step 4: 运行测试并确认通过**

Run: `swift test --package-path Packages/TouchKit --filter BuiltInFeatureTests`

Expected: 现有菜单测试和新增可见性测试全部通过。

### Task 3: 版本化文件动作协议

**Files:**
- Modify: `Packages/TouchKit/Sources/FileActionServiceProtocol/FileActionServiceModels.swift`
- Modify: `Packages/TouchKit/Sources/FileActionServiceProtocol/FileActionServiceEnvelope.swift`
- Modify: `Packages/TouchKit/Tests/FeaturePluginTests/FileActionServiceProtocolTests.swift`

- [ ] **Step 1: 写入失败测试**

```swift
func testMoveRequestReturnsStructuredPerItemResults() {
    let action = FileActionServiceAction.move(
        sources: [URL(fileURLWithPath: "/tmp/source.txt")],
        destination: URL(fileURLWithPath: "/tmp/destination"),
        conflictPolicy: .keepBoth
    )
    let response = FileActionServiceRequestProcessor(actionHandler: { _ in
        .success(.init(moveResult: .init(items: [.init(source: action.sources![0], status: .moved)])))
    }).process(.init(action: action))
    XCTAssertEqual(response.payload.moveResult?.items.first?.status, .moved)
}
```

- [ ] **Step 2: 运行测试并确认失败**

Run: `swift test --package-path Packages/TouchKit --filter FileActionServiceProtocolTests/testMoveRequestReturnsStructuredPerItemResults`

Expected: 编译失败，提示 `move`、`moveResult` 或移动状态类型不存在。

- [ ] **Step 3: 扩展协议并升级版本**

```swift
public enum FileActionServiceProtocolVersion { public static let current = 3 }
public struct FileMoveItemResult: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable { case moved, skipped, failed }
    public let source: URL
    public let destination: URL?
    public let status: Status
    public let message: String?
}
public struct FileMoveResult: Codable, Equatable, Sendable { public let items: [FileMoveItemResult] }
```

为 `FileActionServiceAction` 增加 `sources`、`conflictPolicy` 和 `.move(...)` 工厂方法；为 `FileActionServiceActionResult` 增加可选 `moveResult`。所有新字段用 `decodeIfPresent` 保持旧请求可诊断地失败，不把旧请求解释为移动。

- [ ] **Step 4: 运行协议测试并确认通过**

Run: `swift test --package-path Packages/TouchKit --filter FileActionServiceProtocolTests`

Expected: 协议版本、失败信封和移动结果测试通过。

### Task 4: FileActionService 的安全移动执行器

**Files:**
- Create: `Packages/TouchKit/Sources/FileActionServiceCore/FileMoveExecutor.swift`
- Create: `Packages/TouchKit/Tests/FileActionServiceCoreTests/FileMoveExecutorTests.swift`
- Modify: `Packages/TouchKit/Package.swift`
- Modify: `project.yml`
- Modify: `Services/FileActionService/FileActionServiceEndpoint.swift`

- [ ] **Step 1: 写入失败测试**

```swift
func testCrossVolumeCopyFailureKeepsSourceAndCleansTemporaryDestination() throws {
    let fileSystem = FailingMoveFileSystem(copyError: CocoaError(.fileWriteNoPermission))
    let executor = FileMoveExecutor(fileSystem: fileSystem)
    let result = executor.move(sources: [fileSystem.source], to: fileSystem.destination, policy: .cancel)
    XCTAssertEqual(result.items.first?.status, .failed)
    XCTAssertTrue(fileSystem.sourceStillExists)
    XCTAssertFalse(fileSystem.hasTemporaryDestination)
}
```

- [ ] **Step 2: 运行测试并确认失败**

Run: `swift test --package-path Packages/TouchKit --filter FileMoveExecutorTests/testCrossVolumeCopyFailureKeepsSourceAndCleansTemporaryDestination`

Expected: 编译失败，提示 `FileMoveExecutor` 不存在。

- [ ] **Step 3: 实现文件系统注入与移动算法**

```swift
protocol FileMoveFileSystem: Sendable {
    func volumeIdentifier(for url: URL) throws -> String
    func copyItem(at source: URL, to destination: URL) throws
    func moveItem(at source: URL, to destination: URL) throws
    func removeItem(at url: URL) throws
    func fileExists(atPath path: String) -> Bool
    func contentDigest(for url: URL) throws -> Data
}

struct FileMoveExecutor: Sendable {
    func move(sources: [URL], to destination: URL, policy: MoveConflictPolicy) -> FileMoveResult
}
```

预检所有来源/目标、资源标识、可写性和目标内冲突。服务首次发现冲突时返回待决策项，不移动该项；主应用窗口收集选择后，以新请求继续。相同卷调用 `moveItem`；跨卷复制到唯一临时名、比较摘要、删除源、再改名为最终名。`keepBoth` 生成 `名称 副本`、`名称 副本 2`；`skip` 不动来源；`cancel` 停止未处理项。任何复制或摘要异常必须删除临时文件且保留源文件。

- [ ] **Step 4: 将 `.move` 接入服务端**

```swift
case "move":
    guard let sources = action.sources, let directory = action.directory,
          let policy = action.conflictPolicy else {
        return .failure(.malformedRequest("移动请求缺少来源、目标或冲突策略"))
    }
    return .success(.init(moveResult: moveExecutor.move(sources: sources, to: directory, policy: policy)))
```

在 `Package.swift` 新增 `FileActionServiceCore` target/product（依赖 `FileActionServiceProtocol`），并在 `project.yml` 让 `FileActionService` 依赖该 product。该操作新增编译源文件和 Package 产品：提醒关闭 Xcode 后运行 `xcodegen generate`，随后以现有稳定 Apple Development 签名构建。

- [ ] **Step 5: 运行服务测试并确认通过**

Run: `swift test --package-path Packages/TouchKit --filter FileMoveExecutorTests`

Expected: 同卷、多选、冲突、复制失败和来源保留测试通过。

### Task 5: Finder Extension 与中继接通

**Files:**
- Modify: `Extensions/FinderExtension/FinderSync.swift`
- Modify: `Extensions/FinderExtension/FinderActionDispatcher.swift`
- Modify: `Packages/TouchKit/Sources/SuperRightFeature/FileActionServiceClient.swift`
- Modify: `Packages/TouchKit/Sources/SuperRightFeature/SuperRightConfiguration.swift`
- Modify: `TouchTests/ThemeRegistryTests.swift`
- Create: `TouchApp/SuperRight/MoveConflictWindowController.swift`
- Create: `TouchTests/MoveConflictWindowControllerTests.swift`

- [ ] **Step 1: 写入失败测试**

```swift
func testFinderExtensionDispatchesCutAndPasteThroughTheRelay() throws {
    let source = try sourceFile("Extensions/FinderExtension/FinderSync.swift")
    XCTAssertTrue(source.contains("moveClipboardStore.save"))
    XCTAssertTrue(source.contains("performPaste"))
    XCTAssertFalse(source.contains("安全移动服务尚未接通"))
}
```

- [ ] **Step 2: 运行测试并确认失败**

Run: `xcodebuild test -project Touch.xcodeproj -scheme Touch -destination 'platform=macOS,arch=arm64' -only-testing:TouchTests/ThemeRegistryTests/testFinderExtensionDispatchesCutAndPasteThroughTheRelay`

Expected: 失败，因为 Finder Extension 尚未保存剪贴板或派发粘贴。

- [ ] **Step 3: 实现 Finder 侧动作**

```swift
@IBAction nonisolated func cut(_ sender: Any?) {
    let context = Self.captureFinderContext()
    Task { @MainActor [weak self] in self?.performCut(context: context) }
}

@IBAction nonisolated func paste(_ sender: Any?) {
    let context = Self.captureFinderContext()
    Task { @MainActor [weak self] in self?.performPaste(context: context) }
}
```

`performCut` 只捕获所选 URL 并保存 `MoveClipboardSnapshot`；`performPaste` 从有效剪贴板取得来源，请求 `FinderActionDispatcher.move`。把 `.paste` 映射到专用 selector；构建菜单时将有效快照传给 `FinderMenuBuilder`。服务返回冲突时写入待决策中继状态并唤起主应用；主应用的 `MoveConflictWindowController` 提供跳过、保留两者、取消，并以新请求继续移动。服务返回所有成功后清除剪贴板；部分失败只保留未成功来源。

- [ ] **Step 4: 运行 Finder 回归测试并确认通过**

Run: `xcodebuild test -project Touch.xcodeproj -scheme Touch -destination 'platform=macOS,arch=arm64' -only-testing:TouchTests/ThemeRegistryTests`

Expected: Finder 菜单、日志脱敏、终端白名单和剪切中继回归测试通过。

### Task 6: 全链路验证与 Finder 真实验收

**Files:**
- Modify: `docs/verification/phase-4-super-right-cut.md`

- [ ] **Step 1: 增加真实验收记录模板**

```markdown
| 场景 | 预期 | 实际结果 | 证据 |
| --- | --- | --- | --- |
| 同卷剪切单文件 | 源消失、目标出现 |  |  |
| 同名保留两者 | 两个文件均存在 |  |  |
| 跨卷复制校验失败 | 源保留、临时目标清理 |  |  |
```

- [ ] **Step 2: 重载签名产物**

Run: `Scripts/test-super-right.sh reload`

Expected: App、FinderExtension 与 FileActionService 签名校验通过，Finder Extension 处于启用状态。

- [ ] **Step 3: 在真实 Finder 执行验收**

在临时目录创建来源与目标：验证单文件、多选、文件夹、跳过、保留两者、取消；若有外接卷，再验证跨卷。将每个真实结果和日期写入验收记录，不把完整用户路径写入文档。

- [ ] **Step 4: 运行回归套件**

Run: `swift test --package-path Packages/TouchKit && xcodebuild test -project Touch.xcodeproj -scheme Touch -destination 'platform=macOS,arch=arm64' -only-testing:TouchTests && git diff --check`

Expected: Package、主应用测试和空白检查全部通过。
