# 首批性能与交互修复验收

日期：2026-12-04。范围为用户确认的首批五项，规格与计划位于同日 superpowers 文档。

## 实现

1. 启动器默认应用搜索并聚焦输入框，按钮及 Tab 顺序为应用、动作、文件；保留各模式查询和原有功能区显示行为。
2. 查询/模式改变立即清空旧结果及选中项，搜索未完成不能执行旧结果。
3. 文件索引并发准备共享后台开库任务；成功后才标记索引准备，失败保留错误并允许重试。
4. 截图冻结与解码期间显示可取消、随主题变化的准备浮层。全分辨率解码移出主线程；取消与会话身份检查防止旧浮层/遮罩复活。ScreenCaptureKit 精确排除准备浮层，保留下方窗口。原帧、Retina 像素、临时文件引用及 XPC Codable 协议保持既有契约。
5. 剪贴板每页读取 40 条摘要，文字摘要最多 240 字；搜索逐条解密文字并检查取消，不读取图片密文。列表可继续分页，可见缩略图及详情按需加载，复制和大图按需读取完整原文/原图。缩略图后台生成并在离屏后释放，关闭工作台取消任务。密钥缺失和坏记录继续隔离保留。

## 代码与单元测试

- TouchKit：41 项 XCTest + 289 项 Swift Testing，共 330 项通过，0 失败。
- 主应用 TouchTests：366 项，363 通过，3 项因屏幕录制权限跳过，0 失败。包含默认焦点/Tab、过期结果、并发开库/失败重试、截图准备取消、剪贴板分页/原文按需读取与原图/缩略图尺寸测试。
- 新增真实捕获验证：上层红色准备窗口被排除，下层同进程黑色窗口的中心像素正常保留；同时验证准备窗口不进入吸附快照。双显示器真实冻结/裁剪继续验证 Retina 原生尺寸。
- 修正三个旧测试契约：翻译初始捕获失败断言独立取消回调；缩略图保存测试显式指定命名模板；索引重建测试断言恢复副本按既有策略清理。未改变对应生产功能来迎合旧断言。
- 所有受影响 Target 使用现有 Xcode 工程成功编译；未运行 XcodeGen，未新增依赖或编译源文件。`git diff --check` 通过。

## 原生交互验证

XCUITest 的 7 项定向用例尝试被系统拒绝 UI 自动化（Not authorized for performing UI testing actions），不能记作通过。

改用已有桌面控制通道，在本次 Debug 搜索 fixture 中观察到：
- 启动后“应用”选中，实际焦点位于 search.query。
- 未点击输入框，直接输入 finder，出现 Finder 应用结果。
- Tab 进入动作并离开输入框；再次 Tab 进入文件并恢复输入焦点。
- 输入 design 出现文件结果；再次 Tab 返回应用，恢复 finder 查询及输入焦点。
- 清空查询后原有功能区正常显示。已查看真实窗口截图确认应用/动作/文件顺序及搜索框布局。

## 签名与验证边界

本机 Xcode 未配置开发者账号/描述文件，自动签名测试失败。验证采用编译阶段关闭自动签名、随后用钥匙串现有 Apple Development 证书从内到外手动签名的测试产物；未替换签名身份，也未改源码 entitlements。测试宿主使用本地调试 entitlement，不附带开发描述文件，不能用来证明系统 Translation 语言包下载等需描述文件的能力。

主应用、FinderExtension、ScreenshotService、FileActionService 的严格签名验证及 bundle identifier 检查通过。

真实截图 XPC 捕获两项、钉图实屏像素一项因测试宿主未取得屏幕录制权限跳过。全局物理快捷键按下到选区首帧的完整 P95、第三方快捷键冲突和真实 Finder 操作本轮未验收；不能把后台解码/准备反馈改进表述为所有机器延迟已达标。

## 证据位置

日志归档：`.build/verification/2026-12-04-first-batch-reliability/`。

- `package-tests.log`：330 项 Package 测试及真实准备浮层排除、双屏原帧测试。
- `app-tests.log`：最终主应用 366 项测试结果。
- `ui-tests-permission-blocked.log`：系统拒绝 XCUITest 的证据。
- `build-for-testing.log`、`development-signing.log`、`signature-verification.log`：编译与稳定签名证据。
- `automatic-signing-blocked.log`：本机账号/描述文件限制。

本轮未处理其余审查项：过期热键过滤及启动时冲突提醒、文件事件合并与扫描背压、应用目录持续刷新、GIF 按实际采样时间编码。

## macOS 安装包交付

- DMG：`Artifacts/一念-1.0.0-beta.4-20261204-性能与交互修复-macOS.dmg`，26,636,645 bytes。
- 使用现有脚本构建 Universal Release；主应用、Finder 扩展及两个 XPC 均包含 arm64 与 x86_64，最低 macOS 14.0。
- 按项目内测流程 ad-hoc 签名，未公证；DMG 完整性、只读挂载后包内签名与 bundle identifier 再次验证通过。
- SHA-256：`a6820f1e18d68c319f2e49e3eff66f86a20a2a2ade64aeaf090164da233c8c78`。
- 构建日志：`.build/verification/2026-12-04-first-batch-reliability/release-package.log`；DMG 验证日志：同目录 `dmg-verification.log`。
- 仅生成安装包，未替换本机已安装应用。
