# 首批性能与交互修复实施计划

**Goal:** 修复用户确认的五项性能与交互问题。
**Architecture:** 在已有协调器、索引环境和加密仓库中增量修复，复用主题与现有窗口机制。图片和磁盘工作离开主线程，不新增依赖或 XPC 消息。
**Tech Stack:** Swift 6、SwiftUI、AppKit、ScreenCaptureKit、SQLite、XCTest。

## 任务 1：启动器焦点与搜索结果

文件：SearchCoordinator.swift、SearchBarView.swift、LauncherPanelController.swift、SearchCoordinatorTests.swift、SearchFlowTests.swift。
- [x] 更新默认状态及回归用例：`mode = .applications; isSearchFieldFocused = true`。
- [x] Tab 按应用、动作、文件循环；按钮排序一致。
- [x] 非空查询每次调度时执行 `state = .init(phase: .searching, results: [], selectedIndex: nil)`，禁止过期激活。
- [x] 用旧动作结果、修改查询后立即回车验证动作计数不增加；补模式切换回归。

## 任务 2：索引开库竞态

文件：SearchEnvironment.swift、SearchEnvironmentRecoveryTests.swift。
- [x] 使用共享 `Task<FileIndexStore?, Never>` 等待开库，成功后才设置索引准备状态。
- [x] 注入开库器，测试两个重叠调用仅打开一次、监听正常、失败后可以重试。

## 任务 3：截图准备与后台解码

文件：SelectionOverlayController.swift、ScreenshotCoordinator.swift、CaptureCountdownPanel.swift、ScreenCaptureEngine.swift 及现有截图测试。
- [x] 将原帧读取解码封装为可取消后台任务，保留全像素和颜色属性。
- [x] 冻结前展示主题化准备浮层，完成选区准备时关闭；会话取消结束任务并清理浮层。
- [x] ScreenCaptureKit 按窗口标题排除准备浮层，保留既有排除应用和钉图例外。
- [x] 测试准备期间取消不会显示遮罩，成功/失败都会清理；验证全屏原帧仍按原尺寸读取。

## 任务 4：剪贴板有界摘要与惰性内容

文件：EncryptedClipboardRepository.swift、ClipboardModels.swift、ClipboardPanelController.swift、ClipboardFeatureTests.swift、FeatureAreaStoreTests.swift。
- [x] 加入摘要分页结果，`nextOffset` 记录实际扫描进度，文本摘要截断到固定长度。
- [x] 搜索不读取图片密文，逐条检查取消，分页覆盖收藏与普通条目。
- [x] 界面分页追加摘要，按需加载选中内容/缩略图/复制，大图继续使用原始内容。
- [x] 回归去重、收藏、密钥丢失、坏记录、跨页搜索与复制。

## 任务 5：集成验证与复核

- [x] `swift test --package-path Packages/TouchKit`：所有受影响 Package 测试成功。
- [x] 用本机稳定 Apple Development 证书手动签名后执行 TouchTests；XCUITest 受系统 AX 授权阻塞，启动器通过桌面控制补验，截图浮层通过真实捕获像素测试验收。
- [x] `git diff --check`：无空白错误。
- [x] 复核本次变更，记录实际通过与权限/环境限制，不提交或覆盖用户改动。
