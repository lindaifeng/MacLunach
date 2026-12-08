# 七项审查问题修复计划

> 按用户已确认的修复范围在当前工作树逐项执行；保留未提交修改，不自动提交。实现由当前代理完成，结束前按 requesting-code-review 做一次独立复核。

**Goal:** 关闭本轮七项审查问题的代码缺口，并保留可重复测试证据。

**Architecture:** 复用截图配置、历史客户端和当前 Swift/AppKit 组件。新增小型可注入行为入口写在已有源码中，不引入新 Package 或配置层。

**Tech Stack:** Swift 6、SwiftUI、AppKit、Vision、XCTest、Swift Testing。

- [x] 吸附与 Vision：修改 AdaptiveSelectionResolver、SelectionOverlayController、InterfaceRegionResolver 和现有对应测试。新增显式候选优先与跨窗回归；用独立 Swift Package 运行当前源码和测试。
- [x] 输出与 HUD：修改 ScreenshotEnvironment、ScreenshotPasteboardWriter 和 ScreenshotCoordinatorTests。为位置无解返回 nil，紧凑/多屏候选继续检测相交；提取现有输出完成动作以注入保存、导出、登记、删除用于故障测试。
- [x] 通知与快捷键：修改 GeneralSettingsView、GlobalHotKeyController、AppDelegate 和现有测试。状态读取使用 nonisolated async 包装；热键新注册成功才交换引用，并同步回滚配置。
- [x] 命名：在 ScreenshotConfiguration 增加安全文件名函数，普通保存与滚动导出调用；在现有 Package 测试中覆盖时间、路径字符与空模板。
- [x] 验证与复核：运行 `swift test --package-path Packages/TouchKit`、独立行为测试、现有 Xcode 稳定签名测试；按实际环境补编译验证。最后执行 `git diff --check`，更新验收文档，记录真实系统验证边界。
