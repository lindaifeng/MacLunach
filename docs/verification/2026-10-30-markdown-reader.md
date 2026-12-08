# Markdown 阅读器改造验收记录

日期：2026-10-30。

## 已实现

- 默认阅读、独立目录区域、居中正文、不透明主题背景；保留分栏、编辑、原生窗口机制和编辑快捷键。
- 替换旧正则解析和废弃 SwiftUI 渲染分支，使用本地打包的 markdown-it、必要插件、KaTeX、Mermaid、highlight.js、DOMPurify、YAML。
- 支持嵌套格式、常用 GFM、脚注、定义列表、公式、图表、代码高亮、安全 HTML。
- HTTP/HTTPS、相对路径、绝对路径和 file:// 图片；加载失败提示与重试、点击放大。
- 文内查找、字号调整、代码复制、从磁盘刷新、文档相对链接与外部网页跳转。
- 修复未保存确认位于废弃视图的问题，保留新建/导入/关闭/退出保护；保存后刷新读取最新文件。
- 导入 .md/.markdown 类型，接收系统文件打开事件；插件设置提供真实默认应用状态及主动设置操作。
- 修复 YAML 过滤误隐藏分隔线正文、重复目录点击不跳转、Mermaid 标签清理导致文字丢失，以及资源路径在 SwiftPM/Xcode 包结构间的差异。

## 通过的验证

1. `npm run build && npm test`（Scripts/markdown-renderer）：6 项渲染回归通过，包含正文分隔线保护。
2. `swift test --package-path Packages/TouchKit`：27 项 XCTest、265 项 Swift Testing 通过。
3. `xcodebuild -project Touch.xcodeproj -scheme Touch -configuration Release -destination 'platform=macOS' -derivedDataPath .build/markdown-release CODE_SIGNING_ALLOWED=NO ENABLE_TESTABILITY=YES -only-testing:TouchTests/MarkdownPreviewOutlineBridgeTests test`：4 项通过。
   - 真实 WebKit 离线资源启动。
   - KaTeX 公式及字体加载。
   - Mermaid SVG 存在且包含实际中文图表文字。
   - 中文目录本地图片加载、文档链接、目录锚点。
   - 原文修改/放弃状态与重复目录跳转请求。
4. 本地浏览器使用同一已打包渲染脚本进行正文排版检查：表格、公式、中文图表标签、本地 SVG、真实 HTTPS 外链 Swift 图像、失败占位、图片放大/关闭均正常。此项不是 macOS 窗口 UI 验收。
5. LaunchServices 注册后，`NSWorkspace.urlsForApplications(toOpen:)` 返回一念；交付包 Info.plist 声明 Editor/Alternate 和 .md/.markdown。未修改用户当前默认应用（检测时为 Sublime Text）。
6. 使用 `Scripts/package-adhoc-release.sh` 完成 arm64 + x86_64 Release 构建及由内到外签名；App、FinderExtension、两个 XPC 的架构与签名校验通过。
7. 交付应用中的 reader.js SHA256 与工作区生成文件一致；不包含测试 bundle；`git diff --check` 通过。

## 尚未完成的真实系统验证

- 稳定 Apple Development Debug 构建：脚本因本机 Xcode 没有开发者账号和所需描述文件失败；没有修改用户签名身份和工程配置。
- 完整 XCUITest：初次打开面板测试通过，其余测试遇到旧的控件类型断言和 SecurityAgent 干扰；已修正断言，并对 Markdown 测试启动使用剪贴板 fixture 隔离。重跑仍遇到应用辅助功能加载超时，已停止，不标为通过。
- Computer Use 无权读取 SecurityAgent（工具明确拒绝），未操作该安全对话框。
- Finder 菜单真实点击、冷/热启动文件打开、默认应用设置按钮及三套主题完整窗口视觉验收仍需在系统弹窗解除后执行。

## 交付物

- `Artifacts/一念-Markdown阅读器-20261030.dmg`
- 大小：25,370,607 bytes。
- SHA256：`021dc53969d14f089138bdae45600fde78f610463fda56ffaf17b31f2b278a49`。
- 测试文档：`docs/verification/fixtures/markdown-reader.md`，本地图：同目录 `markdown-reader.svg`。

安装到「应用程序」后，可在「设置 → 功能区 → Markdown」中选择「设为一念」。也可使用 Finder「显示简介 → 打开方式 → 全部更改」。本次不包含空格键 Quick Look 扩展。
