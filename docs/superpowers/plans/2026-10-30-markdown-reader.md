# Markdown 阅读器实施计划

> 当前会话内顺序执行；用户要求非必要不派发子代理。设计已获确认，不重复请求审批。

**Goal:** 把现有 Markdown 工作区升级为默认阅读器，并接通 Finder 文件打开和主动默认关联。

**Architecture:** 保留原有 NSPanel、文本编辑器和目录模型，替换正则解析器为本地 JavaScript 渲染资源。文件事件由 AppDelegate 路由；插件设置 provider 管理系统关联，宿主提供主题颜色。

**Tech Stack:** Swift 6、SwiftUI、AppKit、WebKit、SwiftPM Resources、markdown-it、KaTeX、Mermaid、highlight.js、DOMPurify。

## Task 1：本地渲染资源
- [x] 在 Scripts/markdown-renderer 建立锁定依赖的可重复构建，输出到 MarkdownPreviewFeature/Resources/Reader。
- [x] 实现语法渲染、清理、代码复制、图片状态/放大、主题排版和 DOM 目录桥。
- [x] SwiftPM 声明 .copy("Resources")，插件公开资源目录；离线资源加载失败明确反馈。

## Task 2：阅读工作区
- [x] 修改 MarkdownPreviewPanelController.swift：公开文件导入、阅读默认模式、文档基址、安全资源处理器、增量预览更新。
- [x] 删除旧 MarkdownBlock、SwiftUI renderedBlock 和正则 HTMLRenderer；未保存确认移至实际根视图。
- [x] 实现目录独立布局、文内搜索、字号、刷新与错误状态；保留编辑快捷键和原生窗口行为。

## Task 3：文件关联和插件设置
- [x] Info.plist 声明 net.daringfireball.markdown 的导入类型和 Editor/Alternate 文档角色。
- [x] AppDelegate 接收 openFiles，缓存启动前文件，取消启动器延迟展示并在初始化完成后导入。
- [x] MarkdownPreviewFeaturePlugin.swift 提供主题化设置，读取实际默认处理应用；调用 NSWorkspace.setDefaultApplication(at:toOpen:completion:) 主动设置并重新检测。
- [x] FeatureSettingsContext 传入现有主题语义颜色，插件不依赖宿主内部类型。

## Task 4：验证和交付
- [x] 扩展现有 Markdown 测试：DOM 渲染、资源基址、类型过滤、修改保护，更新以阅读为默认的 UI 断言。
- [x] `swift test --package-path Packages/TouchKit`：核心和资源测试。
- [ ] `Scripts/test-super-right.sh build`：本机未登录 Xcode 开发者账号、缺失开发描述文件；已完成双架构 Release 内测包替代编译验证，未更改签名配置。
- [x] 对应 xcodebuild test 的真实 WebKit 验证；系统注册接口识别 Markdown 处理应用。
- [ ] 完整 UI/Finder 点击与默认关联设置验收：本机 SecurityAgent 对话框及应用辅助功能加载超时阻挡，未标为通过。
- [x] `git diff --check` 并更新 docs/verification 的执行证据。
