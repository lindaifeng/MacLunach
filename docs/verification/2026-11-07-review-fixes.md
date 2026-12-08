# 七项审查问题修复验收

日期：2026-11-07（Asia/Taipei）。基于当前工作树修复，未覆盖、回退或提交用户既有修改，未运行 XcodeGen。范围为本轮最终审查列出的七项，不代表旧报告39项P2及其他积压已全部处理。

## 修复内容

| 项目 | 当前实现 | 验证范围 |
| --- | --- | --- |
| GIF 文件保留 | 完成时接入历史策略；历史关闭且不保留文件时删除本会话文件，仅复制 GIF 数据；登记失败、录制失败和取消都清理本会话文件 | 独立行为测试验证删除；真实私有剪贴板验证删除文件后 GIF 字节仍在、无失效 file URL |
| A3/A4 稳定器 | 只对同窗口且包含旧框的候选做空间滞回；Option 显式整窗立即生效，Tab/桌面和窗口切换清空旧状态 | 原回归及新增显式整窗、跨窗口用例通过 |
| B3 HUD | 完整面板、其他显示器、紧凑控制栏依次寻找选区外位置；完全无空间不覆盖选区，显示可重新截图的提示 | 满屏无解、第二屏和窄条空间行为测试通过；提示通过专用错误接回协调器和宿主收尾，新增主应用用例尚未运行 |
| B4 保存 | 内存复制后才询问路径，取消不创建截图文件/截图历史；导出成功后登记历史；导出失败保留内存长图和重试按钮，取消清理；作用域覆盖整个导出 | 取消无创建/登记、导出失败不登记、再次成功、取消阶段不导出、登记/删除失败传播均通过 |
| 快捷键 | 先注册新组合、成功后释放旧键；同组合只更新回调；宿主复用仍启用的控制器并在失败时恢复持久化偏好；退出/禁用仍注销 | 真实 Carbon 注册冲突下旧组合仍占用，非法映射不解绑；完整宿主编译通过 |
| 通知权限 | 状态读取和请求授权回调位于 nonisolated 包装；MainActor 更新界面，旧请求不能覆盖新结果；进入权限页、返回应用、重新检测及授权结束刷新；请求失败有文案 | 注入授权/拒绝与乱序完成行为测试通过；未真实切换系统通知权限 |
| 命名模板 | 普通截图、滚动导出及标注导出使用同一安全命名函数；支持 `{date}` / `{time}`，清理路径分隔与控制字符，有空模板及长度回退；内部文件仍使用受控 UUID | Package 新增命名展开、路径安全、空/超长模板测试通过 |
| Vision | `quadratureTolerance` 改为10度；minimumSize 按显示器 point 短边和64pt下限设置；清理过时投影/色阶校验注释和未使用变量 | 参数与原图形 fixture 测试通过，不作为真实界面准确率提升的量化结论 |

HUD 复用主题与自定义按钮，支持当前主题；共享按钮尊重减少动态效果。通知的旧静态断言已由行为测试替代；卡片文本色静态检查只约束文本着色，不再误伤装饰描边。旧验收文档的通知条目已更正，明确2026-11-07之前的“已修”记录不能作为证据。

## 关键异步边界

- 完成任务建立前同步捕获本会话文件 URL，不在旧任务中读取新会话的 outputURL。
- GIF 编码完成、滚动拼接返回、导出开始等边界检查 Task 取消和 sessionID，防止取消后晚写剪贴板或污染新会话 HUD。
- 旧会话 catch 不关闭新 UI，也不清空新会话文件引用。
- 真实录制失败会等待 encoder 取消后清理文件；失败清理与正常隐私策略分开执行。
- 无 HUD 空间属于重新框选问题，不能引导到权限页。提示可见时宿主不隐藏应用，提示的重新截图结果复用既有完成通知和权限入口。

## 已执行验证

- `swift test --package-path Packages/TouchKit`：XCTest36项、0失败；Swift Testing汇总276项通过，日志中明确标记1项6K压力测试跳过。不把跳过项算作已验收。
- 独立 Swift Package：37项通过、0失败，含现有吸附fixture与新增边界、真实 Carbon 热键注册、真实私有剪贴板测试。使用当前源码拷贝执行，不伪装成完整 TouchTests 运行。
- `Scripts/package-adhoc-release.sh`：最终源码 arm64+x86_64 Release 构建成功；主应用、FinderExtension、ScreenshotService、FileActionService 均验证双架构，内到外 ad-hoc 签名及 strict/deep 校验通过。
- 最终 DMG `hdiutil verify`：VALID。
- `Scripts/check-deployment-targets.sh`：macOS14.0一致。
- `git diff --check`：通过。
- 独立 reviewer 发现的 GIF 取消竞态与失败清理缺口已修；最终审查未发现剩余明确 P1/P2。此审查没有代替实机操作。

证据目录：`.build/verification/review-fixes-20261107/`，内含 `package-tests.log`、`behavior-tests.log`、`release-package.log`、`dmg-verify.log`、`debug-tests-blocked.log`、`source-sha256.json` 与独立 `harness/`。重跑行为测试：

```bash
swift test --package-path .build/verification/review-fixes-20261107/harness
```

该工程是本次源码快照；后续修改源码后需同步拷贝或恢复正式测试宿主运行，不能用旧快照证明新代码。

## 尚未完成的真实系统验证

稳定 Apple Development 签名的 `xcodebuild ... -only-testing:TouchTests test` 因缺少 `me.touch.launcher` 开发 provisioning profile 而构建失败，测试未开始。未为绕过该问题更改项目签名或制作无签名可运行 Debug 包。新增协调器无空间提示集成用例已登记在既有测试文件，但尚未在主应用宿主执行。

真实 Finder、生产 XPC、物理热键到遮罩时延、系统通知授权弹窗/切换、HUD三主题视觉与实际滚轮穿透、卡片识别主观准确性和 App Nap 效果仍待实机。未自动安装或覆盖 `/Applications/一念.app`。

## 交付

- DMG：`Artifacts/一念-1.0.0-beta.15-review-fixes-final-AdHoc-内测版.dmg`
- 大小：25,673,821字节。
- SHA-256：`9befcd8e1d46a468cfbbac5dfd06752c643e0ad96b593ffe52a81e835535a4c8`。
- 签名应用：`.build/adhoc-staging.Unps9R/一念.app`。
- 仅清理了本轮自己生成的两个过时中间DMG，保留用户此前的beta.11～beta.14及其他文件。
