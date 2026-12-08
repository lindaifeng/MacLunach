---
title: Markdown 阅读验收
---

# 让阅读，回到内容本身。

一份 Markdown，可以是项目说明、工作笔记，也可以是突然出现的想法。一念把它打开，让你把注意力留在内容上。

> **阅读优先，随时编辑。** 从 Finder 打开，或把文件拖进来，即可开始。

## 有条理，也有呼吸感

- 支持 **粗体**、*斜体*、~~删除线~~ 与 `行内代码`。
  - 嵌套列表保留层级。
  - [跳到图表](#用图表表达思路)，也可以[打开另一份文档](../../superpowers/specs/2026-10-30-markdown-reader-design.md)。
- [x] 阅读、分栏和编辑随时切换
- [x] 目录导航与文内搜索
- [ ] 留一点空间，记录下一个想法

| 内容 | 阅读体验 | 说明 |
| :--- | :---: | ---: |
| 正文 | 舒适行距 | 16 px |
| 代码 | 语法高亮 | 一键复制 |
| 图片 | 等比显示 | 点击放大 |

## 给代码一个清晰的位置

```swift
struct Thought {
    let title: String
    let isWorthKeeping = true
}

let today = Thought(title: "所想即现")
print(today.title)
```

## 用图表表达思路

```mermaid
graph LR
    A[打开文档] --> B[专注阅读]
    B --> C[记录想法]
    C --> D[保存修改]
```

行内公式 $E=mc^2$，以及独立公式：

$$
\int_0^1 x^2\,dx = \frac{1}{3}
$$

## 图片，也属于文档

下面使用与文档同目录的 SVG 图像：

![阅读与记录](markdown-reader.svg)

引用式外链图片：

![Swift 图标][swift-image]

[swift-image]: https://raw.githubusercontent.com/github/explore/main/topics/swift/swift.png "外链图片验收"

下面故意引用不存在的图片，应该显示可重试的错误状态：

![用于验收失败占位](missing-reader-image.png)

## 细节不应被遗漏

脚注帮助正文保持简洁[^note]。

[^note]: 预览不会改写源文件；修改只有在保存后才写回。

<details>
<summary>展开补充说明</summary>

支持安全 HTML 折叠内容。外部链接在浏览器打开，文档内链接交给一念阅读器。

</details>
