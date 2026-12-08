# 截图与工作台体验修复计划

用户已确认修复审查中的三个截图问题及八项体验问题。保留工作区既有修改，在当前 codex 分支实施，不重新生成工程。

- [x] 截图冻结：服务捕获显示器原图，以受控文件引用传递；选区预览与最终裁剪复用原帧，取消及结束清理临时文件。覆盖 Retina、负坐标与窗口选区；实时录制保持原链路。
- [x] 选区取色：工具栏增加取色，限定当前选区，显示并复制标准 sRGB 的 RGB/HEX。
- [x] 钉图：无损原图、原始比例恢复、适合屏幕，修正美化后的宽高比。
- [x] 截图设置：标注工具、自动复制、钉图按钮的开关生效。
- [x] Markdown：新建、打开、拖放替换及关闭前保护未保存内容，保存失败或取消不继续。
- [x] 剪贴板：TIFF 转 PNG，只有写入成功才显示复制成功。
- [x] 搜索：真实文件不存在才移除索引；键盘选择自动滚动。
- [x] 每日任务：读取及保存失败可见、可重试，不覆盖读取失败的数据。
- [x] 截图找回：最近截图入口，复用历史与产物动作。
- [x] 缩略图：悬停/操作暂停消失，失败保持可见并可重试。
- [x] 验证：先运行关键回归测试观察失败，再实现；运行 TouchKit 测试、稳定开发签名的 TouchTests/构建、git diff --check。真实权限、XPC、UI 验证与代码测试分开报告。

主要文件：Packages/TouchKit/Sources/ScreenshotFeature、ScreenshotServiceCore、ScreenshotServiceProtocol；Services/ScreenshotService/ScreenshotServiceEndpoint.swift；TouchApp/Screenshot、FeatureArea、Search、Settings 的已有文件及对应已有测试文件。只新增本文档，避免新增编译源文件。

执行结果：TouchKit 259 通过；主应用 94 通过、2 权限测试跳过；git diff --check 通过。正常运行包和真实屏幕视觉验收受 Xcode 开发账号/描述文件及测试宿主屏幕录制权限限制。详见 docs/verification/2026-10-09-screenshot-workspace-ux.md。
