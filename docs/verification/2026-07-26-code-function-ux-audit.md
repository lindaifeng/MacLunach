# 一念当前代码、功能与用户体验审查记录

**审查日期：** 2026-07-26  
**审查分支：** `codex/fix-flow-calendar`  
**审查对象：** 当前工作区中的代码和未提交改动  
**文档性质：** 问题清单、修复建议与后续验收依据，不代表问题已经修复

## 1. 范围与排除项

本次审查覆盖：

- Finder 超级右键、文件操作中继和 XPC 服务；
- 截图、OCR、截图翻译、滚动截图、GIF、截图历史和钉图；
- 搜索、每日任务、日历、剪贴板和设置中心；
- 主题一致性、窗口流程、键盘操作和 VoiceOver；
- 单元测试、UI 测试和诊断脚本的证明能力。

当前项目仍处于开发阶段，因此以下发布阶段工作不作为当前代码缺陷，也不纳入本轮修复优先级：

- Developer ID 正式签名及相关证书购买；
- 正式分发 provisioning profile；
- Apple 公证、staple、DMG 和正式发布流水线；
- 正式更新服务和最终用户升级链路。

开发构建仍应继续使用当前稳定的 Apple Development 签名，保证本机 TCC 权限、Finder Extension 和 XPC 调试身份稳定。

## 2. 总体结论

应用的原生壳层、功能插件体系、应用与文件搜索、统一主题基础和主要功能窗口已经形成可用框架。当前主要风险不是普通编译错误，而是以下四类问题：

1. 文件移动等破坏性操作缺少完整事务和身份认证；
2. 权限、错误和异步操作的恢复路径不完整；
3. 截图历史、钉图、GIF 等功能存在“底层已接通但用户无法完整管理”的状态；
4. 部分界面仍未完整遵循主题、键盘和无障碍规则。

优先级定义：

- **P1：** 可能造成数据损失、安全边界绕过、错误操作继续执行，或关键功能表现为无响应；
- **P2：** 功能不完整、恢复路径缺失、主要交互不利于使用，或存在明显测试盲区；
- **P3：** 一致性、可维护性或较低频体验问题。

本次未确认远程代码执行、凭据泄漏等 P0 漏洞。

## 3. P1 问题与建议

### 3.1 Finder ActionRelay 文件中继缺少来源认证

**修复进度（2026-07-26）：部分修复，尚未关闭。**

本轮已完成文件中继边界加固：请求文件必须是当前用户拥有、单硬链接、大小受限的普通文件；使用 `O_NOFOLLOW` 拒绝符号链接；文件名必须与 JSON 内请求 ID 完全一致；Host 删除和复核实际枚举到的文件，并在执行前再次校验设备号和 inode；请求、响应和取消产物使用 `0600`，目录使用 `0700`；响应增加每次请求随机 challenge，错误 challenge 不会被 Finder 接受。已增加合法请求、ID 不一致和符号链接请求回归测试。

剩余风险：同一登录用户下的其他进程仍可读取用户私有目录，文件队列目前没有密码学 MAC，也没有可校验对端身份的 IPC，因此“同用户恶意进程伪造请求”尚未从根本上消除。后续仍需迁移到可认证 IPC，或建立不会向普通同用户进程暴露的共享密钥和 MAC 方案；在此之前本项不得标记完成。

**证据：**

- `Packages/TouchKit/Sources/SuperRightFeature/FileActionServiceClient.swift:365-443`
- `Packages/TouchKit/Sources/SuperRightFeature/FileActionServiceClient.swift:480-503`
- `Packages/TouchKit/Sources/SuperRightFeature/FileActionServiceClient.swift:592-638`

**问题：**

中继会读取 Requests 目录中任意可解码 JSON，没有验证文件所有者、普通文件类型、文件名 UUID 与 JSON 请求 ID 的绑定，也没有请求签名或 MAC。Responses 同样缺少真实性校验。

同一用户环境中的其他进程可能伪造文件移动、新建文件或打开终端请求，再由合法主应用调用已通过签名校验的 XPC 服务，形成 confused deputy。文件名和内部请求 ID 不一致时，还可能导致请求无法被正确删除并重复处理。

**推荐方案：**

1. 优先评估使用可认证 IPC 取代文件队列；
2. 如果必须保留中继，为请求和响应增加受控密钥签名；
3. 签名内容必须绑定请求 ID、协议版本、创建时间、过期时间、动作类型和载荷；
4. 枚举请求时验证文件名与内部请求 ID 一致；
5. 拒绝符号链接、目录和其他非普通文件；
6. 删除实际枚举到的文件 URL，不能只根据 JSON 内的 ID 重新拼接路径；
7. 增加伪造请求、伪造响应、ID 不一致和重复请求测试。

**验收条件：**

- 未认证或被修改的请求不会进入 XPC；
- 请求文件名与内部 ID 不一致时被隔离且不会循环处理；
- 伪造成功响应不会使 Finder 清空移动剪贴板。

### 3.2 跨卷移动未校验完整性就删除源文件

**修复进度（2026-07-26）：生产代码和单元回归已完成，真实跨卷故障验收待完成。**

本轮已将跨卷移动改为：复制到目标卷隐藏临时路径；递归校验目录相对路径、项目类型、文件大小、SHA-256 内容摘要和符号链接目标；同步普通文件和目录；确认最终目标不存在后原子发布；仅在发布成功后删除源文件。复制、校验、同步或发布阶段失败时会清理临时副本并保留来源；顶层符号链接按链接本身处理，不会把目标文件误当成移动对象。已增加成功发布、校验失败保留来源、清理临时副本和顶层符号链接语义测试。

剩余验收：尚未在临时 APFS/exFAT 磁盘映像上执行空间耗尽、卷断开、I/O 错误和进程崩溃故障注入；跨卷阶段持久化恢复记录也尚未实现。因此当前可以确认代码路径和单元故障分支通过，但不能宣称真实跨文件系统场景已完全关闭。

**证据：**

- `Packages/TouchKit/Sources/FileActionServiceCore/FileActionServiceCore.swift:117-132`
- `docs/superpowers/plans/2026-07-25-super-right-cut-move.md:222`

**问题：**

当前跨卷路径先使用 `copyItem` 复制到最终目标，只检查目标路径存在，随后立即删除源文件。目标存在不能证明文件内容、大小、目录树和元数据完整。

外置盘断开、磁盘空间不足、异常文件系统或并发修改时，可能留下不完整目标并删除正确源文件。

**推荐方案：**

1. 复制到目标卷内唯一临时路径；
2. 普通文件至少校验大小和内容摘要；
3. 目录校验文件数量、相对路径、类型、大小和摘要；
4. 完成必要的同步写盘后，原子重命名为最终目标；
5. 最终目标发布成功后才删除源文件；
6. 任意失败均清理临时目标并保留源文件；
7. 对跨卷移动阶段进行持久化记录，以便崩溃后诊断和恢复。

**验收条件：**

- 复制中断、校验失败和目标盘断开时源文件始终存在；
- 不会把未校验的临时文件暴露为最终目标；
- 使用临时 APFS/exFAT 磁盘映像完成故障注入测试。

### 3.3 文件操作超时或取消后，服务端动作仍可能继续

**修复进度（2026-07-28）：状态查询、协作取消和跨服务重启终态重放已完成；真实长时移动验收待完成。**

FileActionService 协议已升级到 v6。客户端可按 request ID 查询状态或请求取消；服务端将请求状态保存在受锁定的存储中，并把取消信号传入移动执行器。跨卷复制完成后、发布目标前、删除来源前都会检查取消，取消会保留来源并清理未发布的临时副本。Finder 中继发现取消标记后会主动向 XPC 发出取消命令。

当前状态存储有 10 分钟、256 条上限，终态写入受控 Application Support 目录（目录 `0700`、文件 `0600`），服务重启后同一 request ID 重放既有成功结果或失败；读写失败或记录过期时返回 `unknown`，不伪造“未执行”结论。它不是跨卷复制的逐阶段崩溃恢复事务；真实长时跨卷复制下取消请求能否及时抵达 XPC 也仍需实机验收。

**证据：**

- `Packages/TouchKit/Sources/FileActionServiceProtocol/FileActionServiceXPCProtocol.swift`
- `Packages/TouchKit/Sources/SuperRightFeature/FileActionServiceClient.swift:283`
- `Packages/TouchKit/Sources/SuperRightFeature/FileActionServiceClient.swift:480-507`
- `Services/FileActionService/FileActionServiceEndpoint.swift:138-170`

**问题：**

Finder 等待和 Host 到 XPC 都有超时，但 XPC 协议没有真正的取消或状态查询。连接失效只会停止客户端等待，不能保证已经开始的复制、移动或删除动作停止。

用户可能已经看到“失败”并重试，而旧请求仍在后台继续，造成重复动作、冲突或来源稍后消失。

**推荐方案：**

1. 所有破坏性请求携带稳定 request ID；
2. 服务端持久记录请求的 pending、running、completed、failed、cancelled 状态；
3. 增加状态查询和 `cancel(requestID:)`；
4. 移动执行器改为可协作取消的分块状态机；
5. 每个文件开始前、发布目标前和删除源文件前检查取消；
6. 重复 request ID 必须返回既有终态，不能重新执行；
7. 客户端超时后先查询状态，再决定展示等待、完成或允许重试。

**验收条件：**

- 超时后能够明确判断动作是否完成；
- 同一个 request ID 不会执行两次；
- 取消后不会再进入删除源文件阶段。

### 3.4 OCR 和截图翻译首次失败时没有可见反馈

**证据：**

- `TouchApp/FeatureArea/OCRPanelController.swift:148-157`
- `TouchApp/FeatureArea/TranslationPanelController.swift:152-167`
- `TouchApp/App/AppDelegate.swift:777`

**问题：**

启动器会在进入选区流程前隐藏。发生无文字、权限错误、XPC 超时或识别失败时，错误写入尚未显示的 model，随后直接关闭流程并恢复启动器。

用户看到的结果接近“点击后闪了一下，什么也没发生”。

**推荐方案：**

1. 区分用户主动取消和真实失败；
2. 主动取消只恢复启动器，不显示错误；
3. 真实失败显示统一主题化恢复面板；
4. 提供重新框选、重试和前往统一权限中心；
5. 空文本、语言包不可用和服务通信失败使用不同提示；
6. 保留错误原因供日志和诊断页面使用。

**验收条件：**

- 所有非取消失败都有用户可见说明；
- 用户无需重新打开功能即可重试；
- 权限问题只跳转统一权限中心。

## 4. P2 问题与建议

### 4.1 批量移动部分成功后丢失逐项结果

**证据：**

- `Packages/TouchKit/Sources/FileActionServiceCore/FileActionServiceCore.swift:41-72`
- `Extensions/FinderExtension/FinderSync.swift:289`
- `Packages/TouchKit/Sources/SuperRightFeature/MoveClipboard.swift:92`

**问题：**

前几个项目成功、后续项目失败时，执行器返回纯 failure，已经积累的成功结果丢失。Finder 无法准确更新剪贴板，用户也不知道哪些项目已经移动。

**推荐方案：**

- 响应改为逐项结果：moved、skipped、failed、pending；
- 即使部分失败也返回已完成列表；
- Finder 只从移动剪贴板移除成功项，保留失败和未执行项；
- 结果窗口明确展示成功数、失败数和可重试项。

### 4.2 资源标识只在 Finder 侧检查，存在路径替换竞态

**证据：**

- `Packages/TouchKit/Sources/SuperRightFeature/MoveClipboard.swift:83`
- `Extensions/FinderExtension/FinderSync.swift:252`
- `Packages/TouchKit/Sources/FileActionServiceProtocol/FileActionServiceModels.swift`
- `Packages/TouchKit/Sources/FileActionServiceCore/FileActionServiceCore.swift:21`

**问题：**

Finder 校验文件资源标识后，只把 URL 传给服务。真正执行前如果路径被另一个同名文件替换，服务可能移动替换后的对象。

**推荐方案：**

- 请求中携带卷标识、文件资源标识和预期文件类型；
- 服务端在每一项移动前重新校验；
- 条件允许时使用文件协调或文件描述符绑定对象。

### 4.3 Finder 菜单构建可能同步访问大量慢速来源

**证据：**

- `Extensions/FinderExtension/FinderSync.swift:25`
- `Packages/TouchKit/Sources/SuperRightFeature/MoveClipboard.swift:83`

**问题：**

打开右键菜单时同步加载移动剪贴板，并遍历来源执行文件存在和资源值查询。大量网络卷、外置卷或离线卷可能拖慢 Finder 菜单。

**推荐方案：**

- 菜单构建只读取轻量缓存状态；
- 完整身份检查移动到后台预检或粘贴动作阶段；
- 对慢速卷设置数量上限和有界超时；
- 增加 Finder 菜单 P95 性能测试。

### 4.4 Finder 动作失败只有提示音和日志

**证据：**

- `Extensions/FinderExtension/FinderSync.swift:113-293`

**问题：**

新建文件、打开终端、剪切和粘贴失败时，多数路径只调用 `NSSound.beep()` 并写日志。用户不知道失败原因，也不知道如何恢复。

**推荐方案：**

- 可直接恢复的问题通过主应用中继展示轻量结果面板；
- 权限问题引导到统一权限中心；
- 部分成功展示逐项结果；
- Finder 内保持不抢焦点，只有用户主动要求处理或查看详情时再激活主应用。

### 4.5 通知权限状态不会从系统刷新

**复核更新（2026-11-07）：现已补齐真实状态读取与独立行为测试；真人系统设置切换验收仍待完成。此前记录与空实现不符，不能作为旧版本已修复的证据。**

`NotificationPermissionState.refresh()` 通过 nonisolated 包装读取系统真实状态，再在 MainActor 更新界面；旧刷新结果不能覆盖新刷新。权限页出现、应用重新活跃、重新检测及授权结束都会刷新。`NotificationPermissionStateTests` 注入状态提供器验证授权、拒绝与乱序完成，不再用源码字符串代替行为验证。主应用测试宿主因开发描述文件缺失未运行，这些行为测试通过独立 Swift Package 执行。

**证据：**

- `TouchApp/Settings/GeneralSettingsView.swift` 中 `NotificationPermissionState` 与 `refreshPermissions()`
- `TouchTests/ThemeRegistryTests.swift` 中 `NotificationPermissionStateTests`
- `docs/verification/2026-11-07-review-fixes.md`

**原问题（本轮修复前）：**

通知状态初始为 `.notDetermined`，`refresh()` 是空实现。用户已允许或拒绝通知后，重启应用仍可能看到“未请求”。

**推荐方案：**

- 使用隔离安全的异步包装读取 `UNUserNotificationCenter` 设置；
- 回到 MainActor 更新状态；
- 区分未请求、已授权、临时授权、被拒绝和通信异常；
- 页面激活、授权完成和应用重新进入前台时重新检测。

### 4.6 日历权限被拒绝后没有正确恢复路径

**修复进度（2026-07-28）：代码与签名构建已完成，真人系统设置切换验收待完成。**

权限中心现在区分 `notDetermined`、`fullAccess`、`writeOnly`、`denied` 与 `restricted`：只有未请求时显示“授权”；被拒绝或仅写入时显示“系统设置”并跳转日历隐私页；受限制时不再提供无效授权按钮。请求异常会显示可见错误，避免被 `try?` 静默吞掉。

**证据：**

- `TouchApp/Settings/GeneralSettingsView.swift:493-520`
- `TouchApp/Settings/GeneralSettingsView.swift:670-675`

**问题：**

所有非 fullAccess 状态都显示成“未授权”，并继续提供“授权”按钮。用户已经拒绝后，再次请求通常不会弹出系统授权框。

**推荐方案：**

- 完整映射 notDetermined、restricted、denied、fullAccess 和 writeOnly；
- 未请求时申请；
- 被拒绝时打开系统设置；
- 受限制时解释限制原因；
- 请求失败不能使用 `try?` 静默吞掉。

### 4.7 截图服务临时目录回退与主应用路径解析不一致

**证据：**

- `Services/ScreenshotService/ScreenshotServiceEndpoint.swift:22`
- `Packages/TouchKit/Sources/ScreenshotServiceCore/ScreenshotFileStore.swift:48`
- `TouchApp/Screenshot/FloatingThumbnailController.swift:195`
- `TouchApp/Screenshot/ScreenshotPasteboardWriter.swift:20`

**问题：**

ScreenshotService 无法获取 Application Support 时回退到临时目录，但产物只携带相对路径。主应用仍固定从 Application Support 解析，可能得到服务端“成功”、主应用却无法读取的产物。

**推荐方案：**

- 响应明确携带受控存储根类型或临时产物令牌；
- 或让服务提供读取、导出和确认接口；
- 如果双方无法共享根目录，应返回结构化失败而不是伪成功；
- 临时产物必须有 TTL 和清理策略。

### 4.8 截图导出取消后文件仍可能落盘

**证据：**

- `Services/ScreenshotService/ScreenshotServiceEndpoint.swift:238`
- `Packages/TouchKit/Sources/ScreenshotServiceCore/ScreenshotArtifactFileController.swift:44`
- `Packages/TouchKit/Sources/ScreenshotFeature/ScreenshotClient.swift:557`

**问题：**

导出使用同步 `copyItem`，只在开始前检查取消。客户端超时或取消后，服务端仍可能继续在目标目录生成文件。

**推荐方案：**

- 复制到目标目录内临时文件；
- 使用可取消的分块读写；
- 完成后再次检查取消并原子发布；
- 取消时删除临时文件；
- 返回可查询终态。

### 4.9 截图历史默认启用，但用户缺少完整管理入口

**证据：**

- `Packages/TouchKit/Sources/ScreenshotFeature/ScreenshotConfiguration.swift:38`
- `TouchApp/Settings/FeatureDetailSettingsView.swift:126-164`

**问题：**

历史默认按 30 天和 500 张保留，但当前设置只暴露快捷键、延时、保存目录和少量开关。用户无法完整查看、搜索、删除、恢复或清空历史，也无法查看占用空间。

**推荐方案：**

- 完成截图历史页面；
- 支持时间、尺寸和 OCR 文本检索；
- 支持删除、恢复、清空和回收区 TTL；
- 设置页增加历史开关、天数、数量和空间占用；
- 专用 OCR/翻译临时截图不能进入普通历史。

### 4.10 钉图清晰度、配置与恢复能力未完整闭环

**证据：**

- `TouchApp/Screenshot/ScreenshotPinWindowManager.swift:69-133`
- `TouchApp/Screenshot/ScreenshotPinWindowManager.swift:136-338`
- `Packages/TouchKit/Sources/ScreenshotFeature/ScreenshotConfiguration.swift:160`

**问题：**

此前钉图窗口无条件使用截图元数据中的逻辑尺寸，并以线性/三线性方式重采样原图。截图发生在不同 backing scale 的显示器、元数据与原始文件不一致，或窗口落在非整数物理像素时，会把完整原图再次缩放，造成用户所见“截图清晰、钉图发糊”。高分辨率图片还会被 2400 point 上限过早压缩。

配置方面，默认透明度与跨 Space 选项此前没有进入运行时；重启恢复、折叠、鼠标穿透和统一的钉图管理入口仍未实现。

**本轮修复（2026-07-26）：**

- 钉图以实际 `CGImage` 作为渲染源，但当前截图流程传入的选区是初始位置和大小的真值；即使历史元数据或跨显示器 scale 与原图不匹配，也必须严格使用选区矩形；
- 取消人为的最小钉图尺寸，避免较小选区在钉住时被无故放大；
- 1:1 物理像素显示关闭插值，缩放后才启用平滑采样，避免原生尺寸被柔化；
- 最大可见尺寸提高至 8192 point，缩放范围提高至 0.25–8 倍；
- 无选区来源（例如从历史记录单独钉住）时才在来源显示器右上角给出默认位置；当前截图流程绝不因尺寸元数据不匹配而退到右上角或改写选区大小；
- 缩放在钉图窗口层统一捕获；即使鼠标位于图片、透明度控件或其他子视图上，滚轮也会以鼠标所在位置为锚点进行 0.25–8 倍缩放；
- 默认透明度与“跨所有 Space 显示”配置已注入钉图运行时。

`SelectionToolbarTests` 已更新以覆盖原图传递、选区初始几何、1:1 采样和缩放行为；本机本轮重跑在编译前被 Xcode 开发账号/描述文件配置拦截，尚未取得新的 XCTest 结果。无论结果如何，仍需在 Retina、非 Retina、不同缩放比例与多显示器之间进行真实视觉验收。

**推荐方案：**

- 建立持久化 PinState；
- 实现折叠、鼠标穿透、菜单栏恢复和重启恢复；
- 显示器变化后重新映射窗口位置；
- 历史产物被钉住时增加引用保护。

### 4.11 截图工具栏保留了不可执行工具的兜底状态

**证据：**

- `TouchApp/Screenshot/SelectionOverlayController.swift:143-147`
- `TouchApp/Screenshot/SelectionOverlayController.swift:654-657`

**问题：**

截图选区在工具尚未接入时会显示“该工具暂未完成”或“正在接入”，但工具入口仍可能保持可选状态。这种“可以点、却没有结果”的状态会中断截图工作流；用户无法判断是操作失败、权限不足还是功能尚未提供。

当前内置工具大多已分别接入标注、马赛克、水印、美化或扩展捕获流程，因此这更像是未来新增工具或路由异常时会触发的潜在死路，而非已确认的每次必现问题。

**推荐方案：**

- 未实现功能不进入正式工具栏；若必须展示，使用明确的禁用状态和“即将推出”说明；
- 路由找不到实现时回退到可恢复错误提示，并保留当前选区与键盘焦点；
- 为工具栏的每个可见项增加“可执行”行为测试，避免仅以标题或枚举存在作为验收。

### 4.12 GIF 文件没有明确生命周期

**证据：**

- `TouchApp/Screenshot/ScreenshotEnvironment.swift:621`
- `TouchApp/Screenshot/ScreenshotEnvironment.swift:700`
- `TouchApp/Screenshot/ScreenshotEnvironment.swift:744-755`

**问题：**

GIF 成功后写入 Captures 并复制到剪贴板，但没有明确登记历史或删除。连续录制可能持续占用磁盘，用户也没有入口管理。

**推荐方案：**

- 如果 GIF 属于历史，注册为受保留策略管理的 artifact；
- 如果只用于剪贴板，使用受控临时文件和 TTL；
- 处理剪贴板仍引用文件时的生命周期；
- 设置页展示 GIF 占用空间和清理入口。

### 4.13 滚动截图和 GIF 绕过现有截图 XPC 隔离

**证据：**

- `TouchApp/Screenshot/ScreenshotEnvironment.swift:49`
- `TouchApp/Screenshot/ScreenshotEnvironment.swift:78`
- `TouchApp/Screenshot/ScreenshotEnvironment.swift:244`

**问题：**

连续采样直接在主应用调用 ScreenCaptureKit，绕过现有截图 XPC 的超时、重连和故障隔离。长时间采样或系统 API 故障可能直接影响主应用响应。

**推荐方案：**

- 为 ScreenshotService 增加版本化连续采样会话；
- 主应用只负责 HUD、取消和消费状态；
- 服务处理采样、编码和受控产物；
- 复用现有超时、熔断和连接恢复策略。

### 4.14 滚动截图缺少固定顶栏和底栏检测

**证据：**

- `Packages/TouchKit/Sources/ScreenshotFeature/ScrollingCapture.swift:177`
- `Packages/TouchKit/Tests/ScreenshotFeatureTests/ScrollingCaptureTests.swift`

**问题：**

算法主要依赖固定比例边缘和匹配带，没有识别跨帧稳定的顶部导航、表头或底部输入栏。固定区域可能造成重复内容或错误接缝。

**推荐方案：**

- 建立跨帧稳定行 mask；
- 匹配时排除稳定顶部和底部区域；
- 增加固定顶栏、固定底栏及二者同时存在的像素级测试。

### 4.15 剪贴板清空没有确认或撤销

**证据：**

- `TouchApp/FeatureArea/ClipboardPanelController.swift:353-367`
- `TouchApp/FeatureArea/ClipboardPanelController.swift:509-515`

**问题：**

“清空非收藏历史”点击后立即删除。用户可能误删尚未保存的重要文本。

**推荐方案：**

- 使用项目主题化确认层；
- 明确清空范围和数量；
- 默认焦点放在取消；
- 清空按钮使用破坏性语义；
- 完成后提供视觉和 VoiceOver 反馈。

### 4.16 每日任务新建表单默认添加当天 18:00 截止时间

**证据：**

- `TouchApp/FeatureArea/DailyTaskPanelController.swift:1067-1068`
- `TouchApp/FeatureArea/DailyTaskPanelController.swift:1337`

**问题：**

用户没有主动选择截止时间时，新任务仍默认当天 18:00 到期，可能产生意外逾期。空状态中还存在多个等价添加入口，主操作略显分散。

**推荐方案：**

- 默认使用“不设截止”；
- 如果产品坚持默认时间，必须在提交前明显展示；
- 保留一个主添加入口，各列只提供上下文添加；
- 增加默认截止行为和跨天行为测试。

### 4.17 日历选择会改变滚动位置

**证据：**

- `TouchApp/FeatureArea/HolidayCalendarPanelController.swift:138-145`
- `TouchApp/FeatureArea/HolidayCalendarPanelController.swift:240-250`

**问题：**

任何 selectedDate 变化都会触发 `scrollTo`。用户点击当前月份普通日期时，也可能被重新拉回月份锚点，破坏当前位置。

**推荐方案：**

- 普通日期选择只更新详情；
- 只有“今天”、月份导航和跨月补位日期显式滚动；
- 移除 selectedDate 全局监听中的无条件滚动。

### 4.18 日历星期顺序和数据覆盖说明需要校正

**证据：**

- `TouchApp/FeatureArea/HolidayCalendarPanelController.swift:223-231`
- `TouchApp/FeatureArea/HolidayCalendarPanelController.swift:320-323`
- `Packages/TouchKit/Sources/HolidayCalendarFeature/HolidayCalendarFeaturePlugin.swift:46`

**问题：**

界面按周日至周六排列，与项目规格的周一至周日不一致。部分年份只有基础节日数据，但界面说明容易让用户认为已包含完整官方调休。

**推荐方案：**

- 星期顺序改为周一至周日并同步调整偏移算法；
- 每年数据增加 official、provisional、basic 覆盖级别；
- 基础数据明确显示“不含完整假期和调休”；
- 官方数据未发布前不生成看似正式的调休安排。

### 4.19 更新页和关于页版本号硬编码

**证据：**

- `TouchApp/Settings/GeneralSettingsView.swift:681`
- `TouchApp/Settings/GeneralSettingsView.swift:738`
- `project.yml:62`

**问题：**

界面显示 `0.1.0`，工程 MARKETING_VERSION 是 `1.0`。即使仍在开发阶段，也会影响测试反馈和问题定位。

**推荐方案：**

- 从 Bundle 读取 `CFBundleShortVersionString` 和 `CFBundleVersion`；
- 更新页、关于页和诊断信息共用同一个版本模型；
- 测试验证显示版本与当前 bundle 一致。

### 4.20 功能窗口因应用失焦隐藏时，协调器状态可能不同步

**证据：**

- `TouchApp/FeatureArea/PomodoroPanelController.swift:16-45`
- `TouchApp/App/AppDelegate.swift:220-271`

**问题：**

应用切换到 Finder 时，功能窗口直接 `orderOut`，但该路径不通知 onHidden。这样可以避免抢回 Finder 焦点，但协调器可能不知道功能窗口已经不可见，后续从 Dock 或其他入口返回时存在“应用激活但没有可见窗口”的风险。

**推荐方案：**

- 所有隐藏路径都向窗口协调器发送带原因的状态事件；
- 外部应用切换时只记录状态，不立即重新显示启动器；
- 用户显式唤起一念或应用重新激活时，根据状态恢复启动器；
- 增加 Finder 切换、Dock 激活和快捷键重新唤起测试。

### 4.21 截图界面仍混用硬编码颜色和系统默认控件

**证据：**

- `TouchApp/Screenshot/ScreenshotEnvironment.swift:394-438`
- `TouchApp/Screenshot/SelectionToolbarView.swift:49-57`
- `TouchApp/Screenshot/ScreenshotRecognitionResultPanel.swift:282-338`
- `TouchApp/Screenshot/AnnotationInspectorView.swift`

**问题：**

部分 HUD 和工具栏硬编码白、黑、系统青色，仍使用默认 `NSButton`、`NSSlider`、`Form`、`DisclosureGroup` 或 `NSAlert`。白天、黑夜和玻璃主题之间可能产生明显割裂。

**推荐方案：**

- 为 AppKit 截图浮层注入主题快照；
- 使用项目语义令牌替代硬编码颜色；
- 为按钮、滑块、检查器、加载状态和确认框提供统一组件；
- 保留 macOS 标准键盘、焦点、Escape 和 responder chain 行为。

### 4.22 减少动态效果没有被完整遵守

**证据：**

- `TouchApp/Settings/SettingsThemeComponents.swift:179`
- `TouchApp/Settings/SettingsThemeComponents.swift:336`
- `TouchApp/Settings/GeneralSettingsView.swift:246`
- `TouchApp/Settings/ShortcutRecorderView.swift:70`
- `TouchApp/FeatureArea/HolidayCalendarPanelController.swift:109-137`

**问题：**

部分组件无条件执行动画，部分调用显式传入 `reduceMotion: false`。系统已开启减少动态效果时，移动、缩放和弹簧动画仍可能出现。

**推荐方案：**

- 统一传递 `accessibilityReduceMotion`；
- 开启时取消位移、缩放和弹簧动画；
- 只保留必要的即时变化或轻微透明度过渡；
- 增加减少动态效果 UI fixture。

### 4.23 键盘和 VoiceOver 语义不完整

**证据：**

- `TouchApp/Launcher/SearchQueryField.swift:42-43`
- `TouchApp/Launcher/FeatureGridView.swift:910-1007`
- `TouchApp/Settings/SettingsThemeComponents.swift:107-180`
- `TouchApp/Settings/SettingsRootView.swift:203`
- `TouchApp/Settings/FeatureDetailSettingsView.swift:243-255`

**问题：**

- 搜索框缺少稳定的可访问名称和模式提示；
- 空快捷键槽只能右键操作；
- 自定义开关缺少“已开启/已关闭”状态；
- 自定义单选项只通过颜色表达选择；
- 设置侧栏的 selected trait 在切换后存在残留风险。

**推荐方案：**

- 搜索框提供 label、placeholder 和当前搜索模式；
- 空槽改为可聚焦按钮，支持 Return 和 Space；
- 开关使用主题化 Toggle，或补充 accessibilityValue；
- 单选项提供 selected trait 和键盘方向键导航；
- 对设置导航执行真实 VoiceOver 状态切换测试；
- Toast 和异步结果使用无障碍 announcement，不抢夺焦点。

## 5. 测试与诊断问题

### 5.1 部分安全和视觉测试只检查源码字符串

**证据：**

- `TouchTests/ThemeRegistryTests.swift:36-178`

**问题：**

日志隐私、终端白名单、XPC 调用方验证、权限中心和自定义控件主要通过 `source.contains(...)` 判断。注释、死代码或未实际调用的实现也可能让测试通过。

**推荐方案：**

- 将签名验证器、权限状态映射和白名单提取为可注入 API；
- 使用真实输入输出测试；
- 增加未授权 XPC 客户端、权限拒绝恢复和无障碍状态测试；
- 源码规则测试只作为辅助 lint，不作为主要验收证据。

### 5.2 文件移动缺少故障注入集成测试

现有测试主要覆盖同卷移动、冲突、保留两者和子目录拒绝，仍缺少：

- 跨卷复制中断；
- 磁盘空间不足；
- 目标盘断开；
- 删除源文件前进程崩溃；
- Host 重启和响应丢失；
- 同一 request ID 重放；
- 批量移动部分成功；
- 来源路径被替换；
- 伪造中继请求和响应。

建议使用临时 APFS/exFAT 磁盘映像和可注入文件系统执行器建立独立集成测试。

### 5.3 真实界面与系统能力验收尚未闭环

开发阶段仍需补充：

- 真实 Finder 菜单和文件结果；
- 屏幕录制权限拒绝后恢复；
- 多显示器、缩放和 Space；
- 滚动截图固定顶栏和底栏；
- GIF 长时间录制及磁盘清理；
- VoiceOver、键盘-only、减少动态和降低透明度；
- macOS 14 与 Intel 验证；
- 功能窗口切换 Finder 和重新唤起。

## 6. 建议实施顺序

### 第一批：文件安全与幂等

1. ActionRelay 请求和响应认证；
2. 跨卷临时复制、完整性校验和原子发布；
3. request ID 持久幂等、状态查询和取消；
4. 批量移动逐项结果和移动剪贴板恢复；
5. 跨卷和中继故障注入测试。

### 第二批：错误恢复与权限中心

1. OCR/翻译失败反馈；
2. 通知权限真实刷新；
3. 日历拒绝后的系统设置恢复；
4. Finder 动作失败的可见结果；
5. 功能窗口隐藏状态同步。

### 第三批：截图功能闭环

1. 截图临时产物根目录协议；
2. 截图导出事务与取消；
3. 截图历史管理；
4. 钉图持久化和恢复；
5. GIF 生命周期；
6. 滚动截图/GIF 迁入 XPC 会话；
7. 固定顶栏和底栏拼接测试。

### 第四批：用户体验与可访问性

1. 剪贴板清空确认；
2. 每日任务默认截止时间；
3. 日历滚动、星期顺序和数据覆盖说明；
4. 截图主题组件统一；
5. 键盘、VoiceOver 和减少动态效果；
6. 动态版本信息。

### 第五批：开发质量门槛

1. 用行为测试替换关键源码字符串测试；
2. 建立 Finder、权限、截图和窗口流程的稳定 UI fixture；
3. 区分单元测试通过、真实 XPC/Finder 通过和人工 UI 通过；
4. 在每次阶段验收中保留命令、系统版本、硬件和结果证据。

## 7. 本次已有验证结果

- `swift test --package-path Packages/TouchKit`：24 个 XCTest 与 237 个 Swift Testing 测试通过，共 261 项，0 失败；
- 使用稳定 Apple Development 身份执行 TouchTests：234 项通过，0 失败；
- `Scripts/test-super-right.sh build`：Debug 构建成功，主应用、Finder Extension 和两个 XPC 通过开发签名检查；
- `Scripts/check-deployment-targets.sh`：macOS 14.0 部署目标一致；
- `git diff --check`：通过；
- 已完成启动器、应用搜索、文件搜索、设置权限页、更新页、每日任务和日历的当前运行截图走查。

### 7.1 第一批 P1 修复后的增量验证（2026-07-26）

- `swift test --package-path Packages/TouchKit --filter 'FileActionService(CoreTests|ClientTests)'`：14 项相关回归测试通过，0 失败；
- `swift test --package-path Packages/TouchKit`：命令退出码为 0，Swift Testing 汇总 243 项通过、0 失败，XCTest 套件未报告失败；6K 连续导出内存压力测试按自身运行条件跳过；
- `Scripts/test-super-right.sh build`：Debug 工程构建成功，主应用、Finder Extension、ScreenshotService 和 FileActionService 均通过 Apple Development 开发签名验证；
- 本轮未执行 `Scripts/test-super-right.sh reload` 和真实 Finder 操作，因此没有把 Finder 菜单、实际文件结果或 ActionRelay 进程间行为标记为人工验收通过；
- 本轮未执行临时 APFS/exFAT 磁盘映像故障注入，因此跨卷移动仍保持“自动化通过、真实系统验收待完成”状态。

尚未宣称通过：

- 真实跨卷破坏性故障测试；
- 完整 Finder 剪切移动与失败恢复；
- 真实多屏截图、滚动截图和 GIF 长时间运行；
- VoiceOver 与全键盘完整验收；
- macOS 14 和 Intel 机器矩阵。

### 7.2 钉图真实视觉验收增量记录（2026-07-26）

**已完成的真实 macOS 验证：**

- 已启动当前 Debug 构建的“一念”，实际检查启动器主界面。默认高级玻璃主题下，标题、搜索区、功能卡片、主题与设置入口的层级、间距和对比度均可辨识；未发现默认系统控件外观泄漏。
- 从启动器实际进入“截取屏幕”，ScreenCaptureKit 的全屏选区覆盖层能够正常出现，且本机没有出现屏幕录制授权拦截或空白失败状态；随后已用 Escape 取消，未写入真实截图历史。
- 钉图修复相关的 `TouchTests/SelectionToolbarTests` 已覆盖原图读取、选区初始几何、透明度和跨 Space 配置、缩放行为。修改后的实现需重新执行该组验证后再更新通过数量。

**本轮不能标记为“人工视觉通过”的项目：**

- 自动化桌面框架无法向透明、全屏、`screenSaver` 层级的选区面板注入拖拽，实际调用返回 `noWindowsAvailable`。因此未能通过自动化手势完成“真实选区截图 → 浮动缩略图 → 钉住截图”的最后链路。
- 为规避上述限制而启动的缩略图夹具确实生成了捕获文件和缩略图，但其内置样本是纯白占位 PNG，且已有同 bundle 的运行实例使夹具浮窗不能独立前置；它不能证明高频细节、文字边缘和高 DPI 图片的视觉保真，不能替代真实截图验收。
- 因此，钉图是否严格等于选区、放大后的采样观感、不同 backing scale、跨显示器定位和跨 Space 留驻仍是**待真人操作确认**，不能以单元测试或占位夹具替代。

**建议的人工验收样本与通过条件：**

1. 在 Retina 屏幕上截取同时包含 8–10pt 文字、1px 细线、渐变、图片纹理的区域；点击“钉住截图”后，确认钉图左上角、宽度和高度与选区严格一致，并在 100% 观察文字边缘与原截图一致，不出现缩略图放大造成的软化。
2. 将鼠标置于钉图的图片或透明度控件上滚动，确认都能以鼠标位置为锚点缩小和放大；在 100% 时重新回到原生采样，且窗口拖动、缩放、关闭不会卡顿或产生闪烁。
3. 在非主显示器截图，确认钉图优先留在源显示器的可见区域；分别验证标准分辨率与 Retina backing scale。
4. 开启“跨 Space 显示”后切换 Space，确认钉图仍在；关闭该选项后确认行为与设置一致。
5. 验收时保留原始截图和钉图的并排录屏或截图，作为后续发布前的视觉基线。

## 8. 完成标准

本审查记录中的问题只有在同时满足以下条件时才可标记为完成：

1. 生产代码修复；
2. 最小相关单元测试通过；
3. 对高风险路径增加故障或安全回归测试；
4. `git diff --check` 通过；
5. 涉及 Finder、XPC、权限或 UI 时完成对应真实系统验证；
6. 验证记录明确区分自动化与人工结果；
7. 不以删除权限检查、错误提示、日志、测试或可访问性标识换取通过。
