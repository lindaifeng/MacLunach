# 安装版 24 项问题修复方案

状态：用户已确认，按批次实施。完成情况以实施计划和验收记录为准。

**目标：** 解决安装版审查中的正确性问题，稳定搜索和截图响应，并完成布局及使用体验优化；每批均可单独验证和交付。

**架构：** 保留现有启动器、插件、SQLite、主题和 XPC 边界，针对具体瓶颈增量修改。解析器复用成熟依赖；索引采用单一写入调度、按需生产批次和原子发布；截图保留全分辨率及多屏冻结语义。

**技术栈：** Swift 6、SwiftUI、AppKit、SQLite、ScreenCaptureKit、ImageIO、JavaScriptCore、已有 npm/esbuild 构建工具及 XCTest。

问题编号对应 `docs/verification/2026-12-04-installed-app-audit.md`。审查中的“风险待测”仍保留证据等级，不能因排入计划就当成已复现故障。

## 1. 路径选择与边界

推荐 **分批修复、逐批验收**：先改会产生错误结果的功能，再处理索引并发和响应链路，最后收敛布局。相比一次修改 24 项，问题定位与回退范围更小；相比只修 P1，也覆盖了用户要求的性能、布局和体验。

另两个可选方案：

- 一次性合并全部修复：交付次数少，但涉及数据库、XPC、解析资源和 UI，回归及定位成本最高。
- 只修 P1：最快消除已知高优先级问题，剩余 21 项仍需后续计划，不符合本次全面优化目标。

约束：

- 不覆盖、回退现有未提交改动；执行前保存变更清单，按修改块检查归属。
- 保留现有功能、搜索焦点与 Tab 规则；不改变三套主题整体风格，不降低截图原图质量。
- 不增加通用任务框架、配置层或新后台进程。连续截图优先复用已有 ScreenshotService。
- 不安装系统 Node 作为 App 运行依赖；解析资源在开发时构建、随 App 离线分发。
- 普通修改使用现有 Xcode 工程。确需新增编译文件/Target/工程配置时集中处理，执行前提醒关闭 Xcode，并按仓库规则决定是否重新生成工程。
- 用户确认方案后，按批次细化实现步骤；默认在当前会话顺序执行，不派子代理。

## 2. 第 0 批：可比较的性能基线与构建身份

覆盖：23；并为全部性能风险提供基线。

### 方案

- 构建时统一传入产品版本和递增 build number，主 App、两项 XPC、扩展保持一致；DMG 文件名从同一份输入生成。关于/更新页显示真实 bundle 版本，诊断附构建时间与源码状态摘要，避免把未提交工作树伪装成某个纯净提交。
- 优先通过打包脚本传递 Xcode build settings，避免仅为版本号改写 `project.yml` 或重新生成工程。Info.plist 继续使用现有变量。
- 复用 `Scripts/measure-launcher.sh`、`measure-search.sh`、`measure-screenshot.sh`，明确各自统计边界：查询 benchmark 不代表按键到屏幕首结果；缩略图脚本不代表按下快捷键到选区出现。
- 补充事件时间、进入回调、开始捕获、冻结完成、选区可交互、结果显示等分段计时。只记录耗时、计数与构建身份，不记录剪贴板正文、截图内容或用户文件名。
- 固定 Release 构建、样本规模、屏幕配置、索引状态与是否预热；空闲测试覆盖至少 10 分钟，分别报告主进程、服务及合计，不把 RSS 当作 physical footprint。
- 性能脚本启动隔离测试实例及临时数据目录，不能用正在运行的用户实例执行破坏性重建或批量捕获。

### 验收

- 两个交付包在 App 内可区分，DMG 与 App/Extension/XPC 版本对应。
- 保留修改前原始样本和 P50/P95、CPU、内存峰值；缺少权限或硬件的项目列为未执行。
- 无需等待全部压力测试完成才修复 JS/GIF；基线采集不能阻塞确定性正确性修复。

涉及文件：`Scripts/package-adhoc-release.sh`、上述三项测量脚本、`TouchApp/App/AppDelegate.swift`、现有性能记录器及关于/更新界面。

## 3. 第 1 批：修复错误输出

覆盖：01、02。这是首个修复交付批次。

### 3.1 JS 压缩与格式化

- 用 Terser 的 AST 解析与输出替换手写字符扫描器；格式化使用 `compress: false, mangle: false, format: { beautify: true }`，压缩使用 `compress: false, mangle: false, format: { beautify: false }`。第一版仅安全收紧空白/排版，不新增变量改名与激进优化选项。
- 复用已有 `Scripts/markdown-renderer` 的 npm 锁文件和 esbuild 工具，新增独立解析工具入口及资源输出，不将整个 Markdown/mermaid 包载入解析工具。
- JS 引擎仅调用固定转换函数，用户源码作为字符串参数传入；不把用户源码拼接进 evaluateScript，不执行用户程序。
- 先验证离线 bundle 在 macOS 14 的 JavaScriptCore 和双架构 Release 中运行，固定验证过的依赖版本、许可证和资源摘要。资源无法载入时返回可见错误，不能回退到旧的不安全扫描器。
- 语法错误显示行列及原因；运行时不请求 CDN 或网络。
- 删除被替换的 JavaScriptTransformer 实现和仅为旧逻辑服务的代码。

验收样本包括 ASI 的 return 换行、`a + ++b`、正则里的空白和斜杠、模板插值、注释、Unicode、ES module 和无效语法。用受控 fixture 比较原始/输出的运行结果；不对用户输入做这种执行验证。

### 3.2 GIF 时间轴

- 编码器暂存最后一帧，收到下一帧时间戳后才以真实间隔写入上一帧；只增加一帧待编码内存。
- 完成时由调用方传入停止时间；兼容现有调用方的默认尾帧时长为目标帧间隔。30 秒上限与首帧时间一致计算，丢帧不改变实际时间跨度。
- GIF 百分之一秒精度采用余差累计分配，报告时长由实际写入延迟汇总生成。
- 采样调度改成基于绝对时间的下一目标帧，避免“捕获/编码耗时 + 再等一帧”的累计漂移；追不上时跳过采样目标，不突发补帧。
- 取消和失败继续清理临时输出，保持现有尺寸、时长和内存限制。

验收：`0, 0.2, 0.4` 秒三帧的默认尾帧输出约 0.47 秒，文件回读与报告相差不超过一个百分之一秒；补充不均匀帧、连续跳帧、停止、取消及 30 秒边界测试。实机慢速采样视频的播放时长应与捕获区间一致，允许 GIF 时间量化误差。

涉及文件：`Packages/TouchKit/Sources/ParserToolsFeature/ParserTransformer.swift`、`Packages/TouchKit/Package.swift`、`Scripts/markdown-renderer/package.json` 及锁文件/构建脚本、解析资源、`Packages/TouchKit/Sources/ScreenshotFeature/GIFRecording.swift`、`TouchApp/Screenshot/ScreenshotEnvironment.swift`；回归放入既有 ParserTransformer 与截图相关测试。

## 4. 第 2 批：搜索与索引稳定性

覆盖：03、04、05、11、12、13、14、19、20。

### 4.1 合并事件与限制生产速度

- 在 SearchEnvironment 维护一个待处理目录集合和一个工作任务；约 200 ms 合并窗口内按规范化路径去重，祖先目录覆盖子目录，持续变更最长等待 1 秒即开始处理。
- 所有范围扫描串行执行；扫描期间到来的事件留在下一轮集合中，当前轮完成后继续处理，不创建互相穿插的扫描任务。
- 保留单个普通文件的直接 upsert/delete；目录变更或系统丢事件才安排范围扫描。重建与增量扫描使用同一调度入口，避免两条写入链路交叉。
- 扫描改为拉取式批次：消费者写完最多 500 条再请求下一批，枚举不在 MainActor 执行。最多保持当前写入批次及下一请求所需数据，不用会丢记录的 bufferingNewest/Oldest 顶替背压。
- 取消必须结束枚举、释放迭代器；过期扫描结果不得覆盖新一代扫描状态。

### 4.2 原子发布索引

- 范围重扫先写 staging，搜索始终查询上次有效 files 表；只有枚举和写入全部成功才用短 SQLite 事务替换该范围。
- 扫描时不持有跨整个目录遍历的写事务。staging 使用同一数据库连接的临时表与现有字段，避免先引入长期 schema 迁移；FTS 更新沿用现有触发器。
- 新旧范围的 root_path、规范化路径与目录本身记录保持一致。失败或取消丢弃 staging，旧索引不变；初次建库失败明确显示未完成，不伪造可用状态。
- 完整重建复用同一连接的临时表，完成后通过短事务原子替换全部记录；验证成功前不关闭当前可查询实例，不提前清理旧库。该做法避免额外数据库文件搬移和连接切换，旧结果在提交前持续可查。
- 权限错误、数据库写满、枚举失败给出可诊断状态。不能把“无法读取的目录”当作“空目录成功”发布，否则仍会误删旧索引。

### 4.3 搜索目录、排序和图标

- 应用目录初次准备后继续监听既有搜索根的应用安装/卸载/移动，事件合并后后台刷新；唤起时对过期目录发起后台校验，不阻塞输入。失效应用的打开失败提示可恢复。
- 应用匹配分层排序：精确、前缀、包含、模糊依次优先；使用频次与最近使用只在匹配层级内调整。仅持久化成功从一念启动的应用使用记录，并设有界容量和频次衰减。
- 每次查询只做一次归一化和评分；不为这个修改增加通用缓存框架。
- 图标先给类型占位图，再在受控后台队列读取，通过 MainActor 发布结果；过期行不回填。保留 NSCache，设置明确容量并在路径/应用目录更新时失效。

### 4.4 状态与文案

- “可搜索项目”始终取已发布库数量；“本轮处理”单独计数，展示当前目录、已完成目录/总目录。只在已知总量时显示百分比，不能用当前处理数猜总进度。
- 应用、动作、文件分别显示“搜索应用”“搜索动作”“搜索文件”；无结果时给对应范围提示，不自动改变模式或执行动作。

验收：构建/解压的重复目录事件只触发合并后的扫描；重扫过程中旧结果可查；取消、权限失效、写入失败不损坏旧索引；百万记录下队列不会无限堆积；安装/卸载后无需重启即可刷新；重启后使用习惯保留，弱匹配不会超过精确匹配。

涉及文件：`TouchApp/Search/SearchEnvironment.swift`、`FileIndexSettingsView.swift`、`SearchResultRow.swift`、`SearchDiagnostics.swift`、`TouchApp/Launcher/SearchBarView.swift`、`Packages/TouchKit/Sources/TouchCore/{FileEventMonitor,FileIndexScanner,FileIndexStore,ApplicationCatalog,SearchRanking}.swift`。测试复用 FileIndexScannerTests、FileIndexStoreTests、ApplicationCatalogTests、SearchRankingTests、SearchEnvironmentRecoveryTests。

## 5. 第 3 批：快捷键与截图链路

覆盖：09、10、15、16。

- 快捷键保留事件原始时间与回调/派发时间；初始过期阈值定为 500 ms，仅对迟到动作丢弃并给轻量提示。阈值通过实测校准，不暴露新设置项；应用正常即时触发、长按和重复按键分别验证。
- 注册失败沿用现有回退旧绑定逻辑，新增一次性主题化提示和“前往快捷键设置”；后台不抢焦点、不自动弹出启动器、不依赖通知权限。只报告系统注册 API 能确认的失败，不承诺识别其他软件所有监听冲突。
- 保留“冻结所有屏幕后展示选区”的既有能力。优先修复选区结束阶段：根据目标屏/窗口相交范围决定读取哪些冻结原帧，其他屏只清理引用，不解码。
- 准备阶段先量化枚举、捕获、写文件和解码耗时；只在证据支持时减少串行等待或重复校验。受控文件引用、内容完整性校验和画质保持不变。
- 连续捕获移入现有 ScreenshotService 的会话式接口：开始、单帧、结束/取消；服务端有限帧缓存，主应用只保留当前 HUD 预览。复用已有文件引用，不通过 XPC 传大位图。
- XPC 增加消息时同步升级版本、请求/响应模型、客户端、服务端及测试；旧版本请求给明确协议错误。
- 单帧默认 2 秒超时，无限等待改成会话失败并允许重试。超时需失效连接/会话、限制服务端在途请求，禁止用等待所有子任务结束的 TaskGroup 伪造硬超时。若系统捕获无法立即取消，迟到回调只能清理数据，不能恢复 UI 或产生新帧。
- 已取消会话不能复活，连接中断不能影响应用搜索；重复会话不得累积服务端任务。

验收：注入延迟事件不补弹截图；真实注册冲突出现可见反馈且旧绑定可用；双屏/6K 保持原图尺寸与像素；只读目标帧；模拟无响应、XPC 失效、取消和重试均能恢复。物理按键到选区可交互单独记录 P95，当前方案建议目标为普通双屏场景 ≤300 ms，属于新增待确认目标，不冒充既有项目验收值。

涉及文件：`TouchApp/Launcher/GlobalHotKeyController.swift`、`TouchApp/App/AppDelegate.swift`、`TouchApp/Screenshot/{ScreenshotCoordinator,ScreenshotEnvironment,SelectionOverlayController}.swift`、`Packages/TouchKit/Sources/ScreenshotServiceCore/ScreenCaptureEngine.swift`、ScreenshotServiceProtocol 模型/信封/XPC 协议、ScreenshotFeature 客户端、`Services/ScreenshotService`。

## 6. 第 4 批：大文本、Markdown 与工具边界

覆盖：06、07、08、21、22。

- 解析工具只允许一个运行任务和一个最新待处理输入，丢弃更旧的排队输入；原生循环转换加入取消检查，计算结果按请求代号回填。
- JavaScriptCore 同步调用不能被普通 Swift Task.cancel 强制终止：通过单一 worker、输入上限和有限别名展开约束资源，不宣称立即停止正在执行的第三方同步代码。超过 64 KiB 的输入改为显式“运行”，初版硬上限 5 MiB，超限给明确说明并保留原输入；这两个值为拟定产品边界，实测后可在确认范围内调整。
- 字符/行数随输入变更计算并缓存，正文渲染不再遍历全文；关闭窗口丢弃待处理任务并清理结果。
- Markdown 行号仅处理可见文本范围，行起始索引增量维护；避免每次滚动 ensureLayout 全文，长文本编辑只更新变化部分。
- Markdown 本地图片在后台受控读取，最多 2 个并发资源请求；保留原有单文件 32 MiB 限制及路径校验。WKURLSchemeTask 生命周期统一到规定线程管理，stop 后禁止继续回调，关闭页面取消读取。
- YAML 首选复用仓库已有 `yaml` npm 依赖，使用独立资源 bundle 与 JS worker；不再叠加 Yams。YAML 1.2 单文档作为初版范围，支持常见块文本/锚点/别名；重复键报错，别名展开受限，循环或不能无损表示为 JSON 的值明确拒绝。大整数禁止静默转成不精确浮点数，转换失败保留原文并说明原因。
- 移除旧 YAMLCodec；保留 JSON 的数字精度与重复键相关既有行为，不顺带更换 JSON 转换逻辑。
- 标题改为“JWT 解析与签名”；分别显示“未验签”“HS256 验签通过/失败/不支持的算法”。说明签名不隐藏 payload，不把解析成功画成安全验证成功。

验收：连续输入大文本时同时计算数有界、过期结果不显示；5 MiB 边界反馈清楚；YAML 常见配置回归通过且大整数无静默变化；Markdown 10 万行滚动及多图慢盘场景有前后数据，关闭文档后没有迟到资源回调；JWT 状态与实际校验一致。

涉及文件：`TouchApp/FeatureArea/{ParserToolsPanelController,MarkdownPreviewPanelController}.swift`、ParserTransformer.swift、解析资源构建；测试复用 ParserTransformerTests 及 Markdown 现有测试，补充真实工具交互验证。

## 7. 第 5 批：布局、键盘与可访问性

覆盖：17、18、24。

- 所有窗口以目标显示器 visibleFrame 限制初始尺寸，保留正常屏幕上的当前尺寸；最小尺寸也受工作区约束，不能出现“窗口被限制但内容 minWidth 仍超出”的假适配。
- 工作区足够时保留三列卡片，变窄时按可用宽度减列；解析工具可压缩侧栏与编辑区，较低窗口让内容滚动，顶部主要操作持续可达。
- 设置窗口使用 visibleFrame，顶部保留原生窗口按钮和专用标题拖动区；不扩大内容区拖动范围。
- 自定义滚动条补充拖拽、轨道点击和可访问值，保留主题样式；键盘可到最后一项，不能与应用/文件输入、动作单键或标准 Command 编辑快捷键冲突。
- 卡片底部显示“还有更多”线索或条目数量；通用设置页采用合理内容密度，增加与呼出/模式相关的必要说明，不为了填满窗口添加无关设置。
- 默认玻璃、白天、黑夜都检查文字对比、焦点、禁用/错误状态、VoiceOver 名称、减少动态效果及降低透明度。

验收工作区：1280×720、1440×900、1920×1080，结合 Dock/菜单栏占用和外接屏；边界判断以实际 visibleFrame 为准。窗口操作及内容可达、无截断/遮挡；恢复启动器时仍默认应用输入框；拖动仅从标题区域开始。

涉及文件：`TouchApp/Appearance/GlassBackground.swift`、`TouchApp/Launcher/{LauncherPanelController,LauncherView,FeatureGridView}.swift`、`TouchApp/Settings/{SettingsWindowController,SettingsRootView}.swift`、ParserToolsPanelController.swift 及现有主题/窗口布局测试。

## 8. 验收与交付门槛

- 每批先为实际故障加入能失败的行为回归，再做最小修复；文案/间距等低风险调整通过界面验收，不新增只复述实现的测试。
- 每批执行受影响测试；候选交付包执行完整 TouchKit 测试、受影响 TouchTests/UI 测试及 `git diff --check`。真实权限、XPC、Finder、屏幕操作结果独立记录。
- 必要命令：`swift test --package-path Packages/TouchKit`；`xcodebuild -project Touch.xcodeproj -scheme Touch -configuration Debug -destination 'platform=macOS' -only-testing:TouchTests test`；`git diff --check`。签名按仓库稳定 Apple Development 流程，不写死本机身份；命令成功不能替代真实 UI 验收。
- Release 已有指标：常驻唤起 P95 <120 ms；按键到首结果 P95 <50 ms；空闲 CPU 平均 <1%、空闲内存目标 <150 MB；截图产物到缩略图 <300 ms。需要同时报告测量边界与内存口径，不能用不同进程或不同时间段的数字混算。
- 压力测试前后保留环境和原始样本；优化后正常场景不能出现有意义的回归。某风险在充分代表性测试中未形成问题时，保留监测及证据，不为了关闭编号强行重构。
- 最终交付仅 macOS 双架构 ad-hoc DMG，使用已有打包脚本，校验主程序、Extension、XPC、版本、架构和签名；不自动替换用户安装。
- 清理本次被替代的实现和资源，保留既有日志、权限检查、故障隔离、用户数据及其他未提交功能。

## 9. 覆盖核对

| 批次 | 审查编号 |
|---|---|
| 0：基线和版本 | 23 |
| 1：输出正确性 | 01、02 |
| 2：搜索与索引 | 03、04、05、11、12、13、14、19、20 |
| 3：截图与快捷键 | 09、10、15、16 |
| 4：大文本与工具 | 06、07、08、21、22 |
| 5：布局与操作 | 17、18、24 |

24 个编号各有归属。各批均应产出变更说明、测试结果、真实验收限制和独立可评估的变更范围。数据库发布与连续截图 XPC 是相对较大改动，实施时各自拆为单独详细计划，不能藏在界面优化中一并改完。

## 10. 依赖依据与待确认决策

- 本地已有依赖依据：`Scripts/markdown-renderer/package.json`、锁文件及 `Packages/TouchKit/Package.swift`。yaml 与 esbuild 已在 Markdown 开发构建链，尚未证明可直接在解析工具运行；第 1 批先做 JavaScriptCore 离线资源兼容验证，第 4 批复用相同桥接。
- Terser 官方支持浏览器分发、同步 minify API 及关闭 compress/mangle；不等于已经验证了本项目所有 macOS 14 输入场景：[官方接口](https://terser.org/docs/api-reference/)。
- yaml 的解析、stringify、错误及别名选项见 [官方文档](https://eemeli.org/yaml/)。锁定具体版本以项目兼容验证为准，不在设计阶段编造“最新版本”。
- 当前需要用户审阅的是分批顺序、成熟解析依赖、明确的大输入边界、500 ms 过期事件策略及新增截图响应目标。确认设计后再形成各批可执行实现计划并开始修改。
