# 2026-07-25 功能完成度加固验收记录

## 本轮修复

- 截图选区工具栏的“翻译”已成为独立完成动作：只捕获一次并执行 OCR，关闭截图历史写入，不弹出 OCR 结果面板；成功后把清理后的文本交给翻译面板。空文本、识别失败和取消均会清理临时产物并显示可恢复反馈。
- `ScreenshotServiceEndpoint` 不再以 `try!` 创建应用支持目录。目录不可用时记录诊断并将截图工作目录降级至临时目录。
- “设置 → 权限”新增辅助功能、完全磁盘访问和登录项。完全磁盘访问明确显示为“需确认”，不伪造系统授权状态；登录项仅在 `SMAppService.Status.enabled` 时显示已启用，等待批准会给出系统设置恢复路径。
- 标注编辑器和裁剪栏替换系统 `.bordered` / `.borderedProminent` 按钮和系统强调色，改为主题令牌与自定义按钮样式；保留键盘快捷键、帮助、禁用态和无障碍标识。

## 已执行验证

- `swift test --package-path Packages/TouchKit`：通过（24 个 XCTest、237 个 Swift Testing）。
- `Scripts/test-super-right.sh build`：通过。主应用、Finder Extension、FileActionService 和 ScreenshotService 的 Debug 构建与签名校验通过。
- `xcodebuild build-for-testing`：通过。`TouchTests/FeatureAreaStoreTests` 共 36 项通过，覆盖功能区全局快捷键默认值、旧 `Command` 到 `Option + 当前功能主键` 的迁移、清空状态与冲突校验。
- 受影响 Swift 源文件 `swiftc -frontend -parse`：通过。
- 标注样式及权限状态的静态回归检查：通过。
- `git diff --check`：通过。

## 未覆盖项与原因

- 尚未执行完整 `TouchTests` / `TouchUITests`；本轮已完成受影响的功能区快捷键测试组。
- 未进行真实屏幕选区/OCR/翻译面板交互，也未更改用户的系统权限或登录项设置。
- 未进行发布签名、公证、DMG、自动更新及真实多主题视觉走查；这些属于阶段五、六工作，不应由本轮内部修复假定完成。
