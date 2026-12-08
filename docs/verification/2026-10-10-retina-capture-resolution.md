# 2026-10-10 Retina 截图分辨率修复

## 用户反馈与根因

用户提供的对比图显示，同等大小的钉图文字明显模糊。已安装 App 的 CDHash 与首次 2026-10-10 内测包一致，确认问题发生于新包。

真实截图记录 `6a43f22f-56ba-4cb4-b60e-066d207cb2c3` 的 pointSize、pixelSize 均为 583×130，显示器元数据误记 scaleFactor=1、pixelSize=1440×900。

本机真实检测：Retina 屏幕逻辑尺寸 1440×900，backingScaleFactor=2，CGDisplayPixelsWide=1440，SCDisplay.width=1440，而 SCContentFilter.pointPixelScale=2、CGDisplayMode.pixelWidth=2880。原来的 CGDisplayPixelsWide / SCDisplay.width 公式错误地产生 1 倍倍率，导致原帧已经损失像素。单纯保留 PNG、调整图层采样或增加原始比例按钮无法补回这些细节。

## 修正

LiveScreenCaptureBackend 的显示器元数据直接使用 ScreenCaptureKit 的 SCContentFilter.pointPixelScale；pixelSize 根据显示器 point frame × 该倍率计算。冻结帧、裁剪、标注和钉图沿用已有链路，移除旧倍率推断。没有修改工程或运行 XcodeGen。

## 验证

新增两个真实系统测试，在已授权的本机先运行旧代码，分别因 1 倍元数据和 583×130 像素裁剪失败；修正后两项实际执行通过：

- Retina 显示器 583×130 point 区域得到 1166×260 像素，冻结原帧得到 2880×1800 像素。
- 普通外接屏同尺寸区域得到 583×130 像素，保持 1 倍。
- 全量 TouchKit 回归成功；配置禁用的一项 6K 内存压力测试跳过。此轮真实屏幕测试没有跳过。
- Release arm64 + x86_64 构建成功，App、FinderExtension、两个 XPC 的双架构、bundle identifier 与 ad-hoc 签名校验通过。
- DMG 完整性校验和 git diff --check 通过。

日志：`.build/verification/touch-build-20261010/retina-red.log`、`retina-freeze-red.log`、`retina-package-tests.log`、`retina-adhoc-release.log`。

## 新产物

- DMG：`Artifacts/一念-1.0.0-beta.4-20261010-Retina修复-AdHoc-内测版.dmg`
- 大小：18,786,213 字节。
- SHA-256：`c2988f8c83a51c47abcbcc45fc9081d7eed1fe750f557404780288d8fdd2c293`
- App：`.build/adhoc-staging.dKMRvy/一念.app`

此包替代当天第一次构建的内测包。尚未安装替换用户 App，实际钉图文字与原屏幕的视觉对照仍待新版安装后验收；旧的低分辨率截图需要重新截取。

## 原生画质补充校验

用户明确要求截图与钉图保留原生画质后，补充冻结原帧裁剪与最终 PNG 的逐像素对照；在相同 sRGB RGBA 表示下，Retina 与普通显示器两组实际捕获内容均完全相等，测试没有跳过。证据：`.build/verification/touch-build-20261010/native-pixels.log`。

新增默认钉图一像素黑白细线实屏测试：通过 ScreenCaptureKit 捕获真正的钉图窗口，检查原比例区域没有灰色插值或像素混合。测试编译成功，但因测试宿主无屏幕录制权限跳过，不能算钉图实屏验收通过。证据：`.build/verification/touch-build-20261010/native-pin-test.log`。

本轮只补充测试与验收规格，没有再改产品实现；上述 Retina 修复 DMG 仍为当前生产代码构建产物。默认 PNG 与不透明钉图已核对；有损格式和用户主动缩放不属于原生像素一致的验收场景。

## 后续快捷键修复

用户确认 Retina 修正版清晰后，进一步优化 Option+A 响应并移除截图期间的启动器误弹。后续交付和回归证据见 `2026-10-10-screenshot-shortcut-response.md`；其中继续执行原生像素比对。
