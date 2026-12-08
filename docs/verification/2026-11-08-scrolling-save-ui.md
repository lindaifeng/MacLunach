# 滚动截图完成后的选区收尾

日期：2026-11-08。用户反馈：点击“完成”弹出保存位置对话框时，蓝色选区边框仍然保留。

## 修改

`CaptureExtensionHUDController.setCompleting(true)` 在进入输出阶段立即隐藏选区边框和采集控制栏，保存弹窗期间不再显示采集界面。保存失败时 `setCompleting(false)` 仅恢复重试控制栏，不恢复选区边框。复用现有完成、取消、历史和导出流程，无新增依赖或源码文件，未运行 XcodeGen。

## 验证

- 从当前源码提取该方法，使用真实 AppKit NSPanel 在屏幕外验证窗口可见性：采集中两窗口可见；完成时均隐藏；失败重试仅控制栏可见。Swift 6 下通过。此验证不等于真实滚动录制与保存对话框的完整人工验收。
- `Scripts/package-adhoc-release.sh`：现有 Xcode 工程 arm64+x86_64 Release 构建、由内到外 ad-hoc 签名、App/Extension/XPC 双架构及严格签名检查通过。
- `hdiutil verify`：最终 DMG 校验 VALID。
- `git diff --check` 通过。核心逻辑没有变化，本轮未重复运行 TouchKit；完整主应用测试宿主仍受开发描述文件缺失限制。
- 原生验证脚本、日志、构建日志及源码 SHA-256 保存在 `.build/verification/scroll-save-ui-20261108/`。

## 交付

- DMG：`Artifacts/一念-1.0.0-beta.16-scroll-save-ui-AdHoc-内测版.dmg`。
- 大小：25,674,981字节。
- SHA-256：`728d525ee08dd70aba0427743b317f4d095e8e9196cd0480b02a994b5264bdf1`。
- 未自动安装或覆盖现有应用，保留此前内测包。
