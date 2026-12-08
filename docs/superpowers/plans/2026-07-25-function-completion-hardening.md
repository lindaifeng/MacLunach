# 功能完善与稳定性加固实施计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 接通截图选区翻译、消除 ScreenshotService 初始化崩溃路径、补齐权限中心并统一标注编辑器视觉。

**Architecture:** 翻译工具作为独立的选区完成动作，由协调器完成单次 OCR 后将 `TextTranslationRequest` 回调交给既有翻译面板。存储根目录的路径选择放入既有 ScreenshotServiceCore 文件并可由测试注入成功或失败路径；XPC 端只记录降级日志。设置和标注按钮复用既有主题令牌。

**Tech Stack:** Swift 6、SwiftUI、AppKit、ScreenCaptureKit、XCTest、Swift Testing。

---

### Task 1: 接通截图工具栏翻译

**Files:**
- Modify: `TouchApp/Screenshot/SelectionOverlayController.swift`
- Modify: `TouchApp/Screenshot/SelectionToolbarModel.swift`
- Modify: `TouchApp/Screenshot/ScreenshotCoordinator.swift`
- Modify: `TouchApp/Screenshot/ScreenshotEnvironment.swift`
- Modify: `TouchApp/App/AppDelegate.swift`
- Test: `TouchTests/Screenshot/SelectionToolbarTests.swift`
- Test: `TouchTests/Screenshot/ScreenshotCoordinatorTests.swift`

- [ ] **Step 1: 写失败测试**

在 `SelectionToolbarTests` 添加：

```swift
func testTranslateToolbarItemMapsToDedicatedCompletionAction() {
    XCTAssertEqual(SelectionToolbarItem.translate.selectionCompletionAction, .translate)
}
```

在 `ScreenshotCoordinatorTests` 使用记录 `TextTranslationRequest` 的闭包，断言 `.translate` 只捕获和识别一次、不调用 OCR presenter，并收到：

```swift
.init(text: "Hello", source: .screenCapture, recognizedLanguageCode: "en")
```

- [ ] **Step 2: 运行确认失败**

```bash
xcodebuild -project Touch.xcodeproj -scheme Touch -configuration Debug -destination 'platform=macOS' -only-testing:TouchTests/SelectionToolbarTests -only-testing:TouchTests/ScreenshotCoordinatorTests test
```

预期：翻译完成动作或翻译回调尚不存在。

- [ ] **Step 3: 最小实现**

为 `ScreenshotSelectionCompletionAction` 添加 `.translate`，让 `SelectionToolbarItem.translate` 返回它。为 `ScreenshotCoordinator` 添加 `TranslationRequestPresenter` 闭包依赖；`.translate` 使用 `.ocrRegion` 捕获和一次 `captureService.recognize`，构造 `TextTranslationRequest` 后调用该闭包。错误与空文本沿用工作台现有失败路径，不显示 OCR 结果面板。`ScreenshotEnvironment` 将该闭包暴露为初始化参数，`AppDelegate` 注入 `translationPanelController?.show(request:)`。

- [ ] **Step 4: 运行确认通过**

重复 Step 2 命令，预期两个测试类通过。

### Task 2: 让 ScreenshotService 存储初始化可恢复

**Files:**
- Modify: `Packages/TouchKit/Sources/ScreenshotServiceCore/ScreenshotFileStore.swift`
- Modify: `Packages/TouchKit/Tests/ScreenshotServiceCoreTests/ScreenshotFileStoreTests.swift`
- Modify: `Services/ScreenshotService/ScreenshotServiceEndpoint.swift`

- [ ] **Step 1: 写失败测试**

在 `ScreenshotFileStoreTests` 添加：

```swift
let root = ScreenshotServiceStorageRoot(
    applicationSupport: .failure(TestError.failed),
    temporaryDirectory: temporaryDirectory
)
XCTAssertEqual(root.url, temporaryDirectory.appendingPathComponent("Touch/Features/me.touch.screenshot"))
XCTAssertTrue(root.isEphemeral)
```

- [ ] **Step 2: 运行确认失败**

```bash
swift test --package-path Packages/TouchKit --filter ScreenshotFileStoreTests
```

预期：`ScreenshotServiceStorageRoot` 不存在。

- [ ] **Step 3: 最小实现**

在既有 `ScreenshotFileStore.swift` 添加 `ScreenshotServiceStorageRoot`，接收 `Result<URL, Error>` 和临时目录；成功时使用 Application Support，失败时使用临时目录并标记 `isEphemeral`。`ScreenshotServiceEndpoint` 用 `do/catch` 获取 Application Support，失败时写入 `NSLog` 并传入失败结果；删除 `try!`。

- [ ] **Step 4: 运行确认通过**

```bash
swift test --package-path Packages/TouchKit --filter ScreenshotFileStoreTests
Scripts/test-super-right.sh build
```

预期：测试通过，签名 Debug 构建校验 ScreenshotService。

### Task 3: 补齐权限中心的真实恢复路径

**Files:**
- Modify: `TouchApp/Settings/GeneralSettingsView.swift`
- Test: `TouchTests/ThemeRegistryTests.swift`

- [ ] **Step 1: 写失败测试**

在 `ThemeRegistryTests` 的设置源码回归中断言：权限页引用 `AXIsProcessTrusted`、`SMAppService.mainApp.status` 和完全磁盘访问系统设置 URL；通用页不再含 `settings.launch-at-login`。

- [ ] **Step 2: 运行确认失败**

```bash
xcodebuild -project Touch.xcodeproj -scheme Touch -configuration Debug -destination 'platform=macOS' -only-testing:TouchTests/ThemeRegistryTests test
```

预期：辅助功能、登录项和完全磁盘访问卡片尚未全部存在。

- [ ] **Step 3: 最小实现**

权限页增加：`AXIsProcessTrusted()` 状态与 `Privacy_Accessibility` 跳转；以 `SMAppService.mainApp.status` 驱动的登录项状态、启停和系统批准说明；以及明确标为“需在系统设置确认”的完整磁盘访问卡片与 `Privacy_AllFiles` 跳转。通用页仅保留启动器快捷键，不再重复登录项开关。

- [ ] **Step 4: 运行确认通过**

重复 Step 2 命令，预期 `ThemeRegistryTests` 通过。

### Task 4: 替换标注编辑器默认按钮

**Files:**
- Modify: `TouchApp/Screenshot/AnnotationEditorView.swift`
- Modify: `TouchApp/Screenshot/AnnotationCanvasView.swift`
- Modify: `TouchApp/Screenshot/AnnotationEditorAppearance.swift`
- Test: `TouchTests/ThemeRegistryTests.swift`

- [ ] **Step 1: 写失败测试**

在 `ThemeRegistryTests` 断言两个标注视图不含：

```swift
".buttonStyle(.bordered)"
".buttonStyle(.borderedProminent)"
".accentColor"
```

并断言它们引用 `AnnotationEditorAppearance` 的自定义填充。

- [ ] **Step 2: 运行确认失败**

```bash
xcodebuild -project Touch.xcodeproj -scheme Touch -configuration Debug -destination 'platform=macOS' -only-testing:TouchTests/ThemeRegistryTests test
```

预期：当前系统边框按钮样式使测试失败。

- [ ] **Step 3: 最小实现**

在 `AnnotationEditorAppearance` 增加工具按钮和主操作按钮令牌；工具按钮改为主题背景、圆角、选中态与自定义按下态；“应用裁剪”使用同一主操作令牌。保留快捷键、禁用条件、帮助与 accessibility identifier。

- [ ] **Step 4: 运行确认通过**

重复 Step 2 命令，预期 `ThemeRegistryTests` 通过。

### Task 5: 验收与边界记录

**Files:**
- Create: `docs/verification/2026-07-25-function-completion-hardening.md`

- [ ] **Step 1: 运行最终验证**

```bash
swift test --package-path Packages/TouchKit
Scripts/test-super-right.sh build
git diff --check
```

如果本机签名环境允许，再运行：

```bash
xcodebuild -project Touch.xcodeproj -scheme Touch -configuration Debug -destination 'platform=macOS' -only-testing:TouchTests test
```

- [ ] **Step 2: 记录边界**

验证记录必须分别列出代码测试、签名构建与实际 UI；明确真实屏幕录制、语言包首次下载、macOS 14、Developer ID、公证和应用内更新均未因此变为已通过。
