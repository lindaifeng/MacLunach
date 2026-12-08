# 参与贡献

感谢你愿意改进一念。这个项目是一个原生 macOS 应用，代码以 Swift 6 和 AppKit / SwiftUI 为主。

## 开发环境

- macOS 14.0 或更高版本
- Xcode 16 或更高版本（Swift 6 语言模式）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)：仓库不包含 `Touch.xcodeproj`，需要用 `project.yml` 生成

## 本地构建

```sh
xcodegen generate
xcodebuild -project Touch.xcodeproj -scheme Touch -configuration Debug build
```

没有开发者账号时，用无签名构建做编译验证：

```sh
xcodebuild -project Touch.xcodeproj -scheme Touch -configuration Debug \
  CODE_SIGNING_ALLOWED=NO build
```

## 测试

包级单元测试覆盖搜索、索引、截图、GIF、解析工具与文件动作等核心模块：

```sh
swift test --package-path Packages/TouchKit
```

修改核心逻辑时，请为新增行为补充测试；只跑受影响的用例时，用 `--filter` 指定。

## 提交规范

提交信息使用 `类型: 简要说明` 的形式，类型取以下之一：

- `feat`：新增功能
- `fix`：缺陷修复
- `docs`：文档
- `refactor`：不改变行为的重构
- `test`：测试
- `build`：构建与依赖
- `chore`：杂项

说明用中文，写清为什么改，而不是重复改了什么。

## 不要提交的内容

以下路径已在 `.gitignore` 中忽略，请勿强行加入版本控制：

- `node_modules/`、`Artifacts/`、`output/`、`.build/`、`build/`、`DerivedData/`
- 本地临时目录、Xcode 用户数据、DMG 交付包

发布包通过 Release 提供，不进入仓库历史。

## 提交 Pull Request

1. 从 `main` 切出分支，命名如 `fix/search-index-race`。
2. 保持改动聚焦，一个 PR 解决一个问题。
3. 在 PR 描述中写明改动原因、验证方式和受影响的平台。
4. 涉及界面或截图链路的改动，请附真机验证步骤；无法验证的环境请注明。

提交前请确认：

- [ ] `swift test --package-path Packages/TouchKit` 通过
- [ ] 无签名构建通过
- [ ] 没有把本地产物或依赖目录加入提交