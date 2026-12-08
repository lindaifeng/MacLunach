# 安装版质量修复实施计划

> **For agentic workers:** 使用 executing-plans 在当前会话顺序执行；保留既有工作树，不提交用户未提交改动。

**Goal:** 落实已确认的 24 项修复方案，先交付输出正确性与索引稳定性。

**Architecture:** 在现有模块内增量修复，复用 npm/esbuild、JavaScriptCore、SQLite actor、截图服务和统一主题。新增离线资源不增加 App 运行时安装依赖。

**Tech Stack:** Swift 6、SwiftUI/AppKit、SQLite、ScreenCaptureKit、ImageIO、JavaScriptCore、Terser、yaml、XCTest/Swift Testing。

设计依据：`docs/superpowers/specs/2026-12-04-app-quality-remediation-design.md`，用户已确认。

## 首批实施与验收

- [x] 保存相关源码快照，确认当前处于 codex 分支，保留所有既有修改。
- [x] 在既有 ParserTransformerTests 中加入 ASI、运算符边界和无效语法回归，先确认当前实现失败。
- [x] 给既有 ScrollingCaptureTests 加入不均匀帧间隔的文件延迟回读，先确认当前实现失败。
- [x] 在 Scripts/markdown-renderer 增加独立 parser 资源构建，固定 Terser 版本；通过 JavaScriptCore 固定函数调用，用户输入只作参数。删除旧 JS 字符扫描器。
- [x] GIFRecordingEncoder 暂存尾帧，使用时间戳差写入量化后的延迟；结束时写尾帧，报告与实际编码时长一致；调整生产采样为绝对时间调度。
- [x] 在 FileIndexStoreTests 加入 staging 可见性与取消回滚回归；范围发布事务替换旧索引，保留 FTS 更新与原有 schema。
- [x] FileIndexScanner 改为拉取式批次，限制每批记录数，枚举错误不能伪装为空目录成功。
- [x] SearchEnvironment 单一调度任务合并文件事件；范围扫描成功再发布，诊断分别显示已发布数量和当前处理数量。
- [x] 受影响测试通过后执行完整 TouchKit 与主应用构建/测试，记录权限或硬件限制。

## 后续批次

- [x] 搜索：目录自动刷新、有界持久化使用权重、单次评分、异步图标与模式文案；对应设计第 4 节。
- [ ] 快捷键与截图：过期事件/失败反馈、只读目标屏冻结帧、连续捕获会话超时与 XPC；对应设计第 5 节。
- [ ] 工具：单 worker 与最新待处理输入、输入边界、Markdown 可见行/异步资源、YAML 成熟解析、JWT 状态；对应设计第 6 节。
- [ ] 布局：visibleFrame 适配、可操作滚动条、信息密度及辅助功能；对应设计第 7 节。
- [ ] 构建身份、Release 测量与双架构内测包检查；对应设计第 2、8 节。

## 验证命令

```sh
swift test --package-path Packages/TouchKit --filter 'javascript|GIFRecording|FileIndex'
swift test --package-path Packages/TouchKit
xcodebuild -project Touch.xcodeproj -scheme Touch -configuration Debug -destination 'platform=macOS' -only-testing:TouchTests test
git diff --check
```

正确性测试必须观察实际语义、文件时长和数据库可见性；不能用源码字符串断言替代。生产性能是否达标另以 Release 实测记录为准。没有新增编译源文件时不重新生成 Xcode 工程。

## 首批增量记录

- 已复用同一离线解析资源完成 YAML 成熟解析与 JWT 名称/验签状态，清理旧 YAML/JS 手写实现。
- 已实现解析工具单 worker、最新待处理输入与 5 MiB 输入边界；Markdown 行号和资源异步读取仍属于后续批次。
- 已完成构建版本传递；完整 Release 性能 P95 和其余布局/快捷键/截图 XPC 项不记为已完成。
- 独立只读复核指出并已修正：应用刷新吞事件、GIF 晚帧、重建期间事件积压、路径别名删除。新增回归覆盖上述风险，其中 JS/GIF 和别名删除问题已实际观察到失败后修复。
