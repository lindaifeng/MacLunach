# 2026-10-10 Release 内测包构建

此为当天首次打包的历史记录。用户随后反馈 Retina 截图模糊，已定位捕获倍率错误并生成替代包；请使用 `2026-10-10-retina-capture-resolution.md` 中的新产物。

用户明确授权取消 ad-hoc 内测包交付禁令，采用现有 Release 双架构、ad-hoc 签名、DMG 打包流程。AGENTS.md 已同步规则，Debug 开发构建继续使用稳定 Apple Development 签名。

## 产物

- DMG：`Artifacts/一念-1.0.0-beta.4-20261010-AdHoc-内测版.dmg`
- 大小：18,786,515 字节。
- SHA-256：`eaeb3734eb0cf271534b38df0b4ece0231cf2fe171bbfab53e82ba2954065e1a`
- 签名 App：`.build/adhoc-staging.Uhwn9X/一念.app`
- 构建目录：`.build/adhoc-release.tpp0Rb`
- 日志：`.build/verification/touch-build-20261010/adhoc-release.log`

## 构建与验证

```bash
TOUCH_ADHOC_OUTPUT_PATH='<仓库绝对路径>/Artifacts/一念-1.0.0-beta.4-20261010-AdHoc-内测版.dmg' Scripts/package-adhoc-release.sh
hdiutil verify 'Artifacts/一念-1.0.0-beta.4-20261010-AdHoc-内测版.dmg'
git diff --check
```

- 现有 Touch.xcodeproj Release 构建成功，包含当前工作区修复；没有运行 XcodeGen。
- 主应用、FinderExtension、ScreenshotService、FileActionService 四个产物均包含 arm64 和 x86_64，bundle identifier 与项目一致，各自 ad-hoc 签名校验通过；App 深度严格校验通过。
- 没有 embedded.provisionprofile 或 App Group entitlement；FinderExtension 保留 App Sandbox entitlement。
- DMG 校验和检查通过，git diff --check 通过。
- 构建有现有 String.init(cString:) 弃用警告与 AppIntents 元数据提示，没有构建错误。

本轮只修改构建协作说明并打包，未修改产品代码，未重复前一轮测试。此前截图与工作台测试证据见 `2026-10-09-screenshot-workspace-ux.md`。此包尚未替换 /Applications 中的旧版本，真实动态截图、多屏、取色、钉图与 Finder 使用体验仍需安装后验收；不能将打包和签名校验等同于真实功能验收。
