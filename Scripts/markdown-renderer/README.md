# 一念 Markdown 预览资源

应用直接加载 `Packages/TouchKit/Sources/MarkdownPreviewFeature/Resources/Reader` 中已打包的资源，用户电脑不需要 Node，也不依赖 CDN。

修改渲染器时，在当前目录运行：

```sh
npm ci
npm run build
npm test
```

`src/reader.js` 负责 Markdown、图片与预览内交互；`src/reader.css` 消费主应用传入的主题语义颜色；`build.mjs` 将锁定的依赖、样式、字体和许可证复制到 SwiftPM 资源。提交源文件、锁文件及生成资源，不提交 node_modules。

支持 CommonMark、常用 GFM（表格、任务、删除线、自动链接）、脚注、定义列表、KaTeX 公式、Mermaid、常用语言高亮，以及清理后的 HTML。禁止文档脚本、iframe 和表单；不执行 MDX、站点插件或 Obsidian 专有语法。

图片支持 HTTP/HTTPS、文件相对路径、绝对路径与 file:// 引用；本地资源处理器只提供图像。网络图片使用独立的非持久 WebKit 会话；失效和防盗链图片显示失败状态并可重试。

回归验证还包括 TouchTests 的真实 WebKit 测试，覆盖离线脚本、字体、图表和本地图片。
