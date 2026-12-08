# 剩余九项修复实施计划

> **For agentic workers:** 使用 executing-plans，Markdown 与布局按 dispatching-parallel-agents 独立实现，主代理负责截图/XPC/快捷键及集成。不得覆盖首批或用户未提交改动。

**Goal:** 完成审查编号 07、08、09、10、15、16、17、18、24，交付新的 macOS 双架构安装包。

**Architecture:** 保留多屏冻结与原图质量；完成选区后只读取目标屏，跨屏窗口读取全部相交屏，全屏组合读取用户指定全部屏。连续捕获移入现有 ScreenshotService，版本化会话接口传受控文件引用；资源和 UI 工作使用有界队列。

**Tech Stack:** Swift 6、AppKit/SwiftUI、ScreenCaptureKit、XPC、ImageIO、WebKit、XCTest。

用户特别确认：外接显示器上的区域、窗口、整屏及现有多屏组合截图必须继续支持。

- [x] 保存执行前源码快照，按领域明确文件责任，不运行 xcodegen。
- [ ] 添加外接屏目标回归：故意使无关内建屏冻结帧不可读，外接屏裁剪仍成功；跨屏窗口及全屏组合继续验证像素。
- [ ] captureFrozen 先求目标屏集合，再仅加载相关原帧；准备阶段继续冻结所有屏。
- [ ] 连续捕获添加 begin/frame/end Codable 会话消息，升级协议版本，核心存储限制一帧及在途采样，取消清理并拒绝迟到产物。
- [ ] 主应用通过有硬超时的 XPC 客户端读取连续帧；服务端不可取消的捕获超时由服务 watchdog 隔离恢复，不能用 TaskGroup 等待冒充超时。
- [ ] 快捷键在回调和主线程派发时检查原始事件年龄，过期丢弃并给轻量提示；注册失败给可感知提示和对应设置入口，保留旧绑定。
- [ ] Markdown 行号缓存与可见范围布局，后台最多两个资源读取，停止后不回调，覆盖取消和大小限制。
- [ ] visibleFrame 窗口/内容适配、自定义滚动条拖拽/键盘/辅助功能、卡片更多提示及通用页说明；保持三主题、标准编辑快捷键、原生窗口按钮与标题拖动区域。
- [ ] 跑完整 TouchKit 与 TouchTests、适用 UI/真实多屏验证，独立复核新增竞态和外接屏能力。
- [ ] 生成 beta.6 macOS 双架构包，挂载核对 App/扩展/XPC 的版本、签名、架构与资源；不自动安装。

## 验收

纯测试和真实权限/XPC/UI 分开记录。关键命令：`swift test --package-path Packages/TouchKit`、现有工程 `xcodebuild ... build-for-testing` 与 `test-without-building`、`git diff --check`、`Scripts/package-adhoc-release.sh`。只对新发现问题或新修改重复相应测试。
