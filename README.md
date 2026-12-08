# 一念

macOS 上的启动器与截图工具：一个快捷键唤起搜索，一次拖拽完成截图、标注、识别与钉图。

## 功能

- **搜索**：应用、文件与动作统一检索，支持拼音与模糊匹配。
- **截图**：区域、窗口、整屏与多屏组合截图，滚动长截图与 GIF 录制，标注编辑器、钉图、颜色取样。
- **识别与文本**：截图 OCR、翻译、Markdown 预览，JSON / YAML / JWT / 时间戳等解析工具。
- **超级右键**：在 Finder 中新建文件、复制路径、在终端打开、剪切移动文件。
- **专注**：每日任务与番茄钟联动。
- **其他**：剪贴板历史、节假日日历、多主题外观。

## 系统要求

- macOS 14.0 或更高版本
- Apple Silicon 或 Intel 芯片（Universal 二进制）

## 安装

1. 从 [Releases](https://github.com/lindaifeng/MacLunach/releases) 下载最新的 `Yinian-x.y.z-macOS.dmg`。
2. 打开 DMG，把「一念」拖入「应用程序」文件夹。
3. 首次打开时，macOS 会提示「无法验证开发者」，这是未使用 Apple 开发者证书签名的正常结果：
   - 打开「系统设置」→「隐私与安全性」；
   - 在页面下方找到「一念」的提示，点击「仍要打开」；
   - 再次确认后即可启动。
4. 按应用内提示授予屏幕录制、辅助功能等权限。截图与全局快捷键分别依赖这两项权限。
5. 如需使用 Finder 右键菜单，在「系统设置」→「通用」→「登录项与扩展」中启用「一念」的 Finder 扩展。

> 受 MDM 管理的设备可能禁止打开未公证的应用，这种情况下需要设备管理员放行。

### 校验下载文件

每个 Release 都会附上 DMG 的 SHA256。下载后可在终端核对：

```sh
shasum -a 256 ~/Downloads/Yinian-1.0.0-macOS.dmg
```

结果应与 Release 页面公布的值一致。不一致时请重新下载，不要安装。

## 签名说明

本项目没有使用 Apple Developer ID 证书签名，安装包为 ad-hoc 签名。代码完整性可以校验，但未经过 Apple 公证，因此首次打开需要手动放行。每次发布都会在 Release 说明中注明这一点。

## 从源码构建

仓库不包含 `Touch.xcodeproj`，需要用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 生成工程：

```sh
brew install xcodegen
xcodegen generate
xcodebuild -project Touch.xcodeproj -scheme Touch -configuration Release build
```

包级单元测试：

```sh
swift test --package-path Packages/TouchKit
```

生成可直接分发的 DMG（ad-hoc 签名、Universal 架构、含 SHA256）：

```sh
TOUCH_ADHOC_VERSION=1.0.0 TOUCH_ADHOC_BUILD_NUMBER=1 Scripts/package-adhoc-release.sh
```

## 项目结构

```text
TouchApp/            主应用：启动器、搜索、截图、设置与功能界面
Packages/TouchKit/   本地 Swift Package：核心、协议、插件与各功能模块
Extensions/          Finder 扩展
Services/            XPC 服务（截图、文件动作）
TouchTests/          单元测试
TouchUITests/        UI 测试（需要签名与真实运行环境）
Website/             官网静态站点
Scripts/             构建与打包脚本
docs/                设计规格、实施计划与验收记录
project.yml          XcodeGen 工程定义
```

## 贡献

开发环境、测试命令与提交规范见 [CONTRIBUTING.md](CONTRIBUTING.md)。安全问题请按 [SECURITY.md](SECURITY.md) 的私密渠道报告。

参与本项目即表示同意遵守 [行为准则](CODE_OF_CONDUCT.md)。

## 反馈

问题与建议请提交到 [Issues](https://github.com/lindaifeng/MacLunach/issues)。提交问题时请附上 macOS 版本、芯片类型与复现步骤。

## 许可证

本项目采用 [MIT 许可证](LICENSE)。