import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { JSDOM } from 'jsdom';

const bundle = await readFile(new URL('../../Packages/TouchKit/Sources/MarkdownPreviewFeature/Resources/Reader/reader.js', import.meta.url), 'utf8');
function reader() {
  const dom = new JSDOM('<!doctype html><article></article><dialog id="image-viewer"><figure><img><figcaption></figcaption></figure><button>关闭</button></dialog>', {
    url: 'https://reader.invalid/', runScripts: 'outside-only', pretendToBeVisual: true,
  });
  const { window } = dom;
  window.ResizeObserver = class { observe() {} disconnect() {} };
  window.scrollTo = () => {};
  window.matchMedia = () => ({ matches: false, addEventListener() {}, removeEventListener() {} });
  const messages = [];
  window.webkit = { messageHandlers: {
    touchMarkdownAction: { postMessage: value => messages.push(value) },
    touchMarkdownOutline: { postMessage: value => messages.push({ headings: value }) },
  } };
  window.eval(bundle);
  return { window, messages, document: window.document,
    async render(source) {
      await window.touchMarkdown.render({ source, document: 'fixture.md', baseURL: 'touch-markdown://document/tmp/文档/',
        fontSize: 16, dark: false, reduceMotion: true,
        palette: { primaryText: '#1d2330', secondaryText: '#697184', weakText: '#a2a9b8', accent: '#536f9a', surface: '#f4f6fa', background: '#fff', border: '#e6e9f0' } });
    },
    close: () => window.close(),
  };
}

test('CommonMark 和 GFM 保留嵌套、引用、任务、对齐表格、代码字面量', async () => {
  const r = reader();
  try {
    await r.render('# 标题\n\n- 外层\n  - **内层**\n\n> 引用\n>\n> - 引用列表\n\n- [x] 已完成\n\n| 左 | 右 |\n| :--- | ---: |\n| a | b |\n\n`![literal](x)`\n\n```swift\nlet name = "一念"\n```');
    assert.ok(r.document.querySelector('ul ul strong'));
    assert.ok(r.document.querySelector('blockquote ul li'));
    assert.equal(r.document.querySelector('input[type=checkbox]').checked, true);
    assert.equal(r.document.querySelectorAll('table').length, 1);
    assert.equal(r.document.querySelector('th:last-child').style.textAlign, 'right');
    assert.equal(r.document.querySelector('p code').textContent, '![literal](x)');
    assert.equal(r.document.querySelectorAll('article img').length, 0);
    assert.ok(r.document.querySelector('.hljs-keyword'));
    assert.equal(r.document.querySelector('.code-toolbar button').textContent, '复制');
  } finally { r.close(); }
});

test('引用式外链图、带括号和空格的本地图可解析，失败可以重试', async () => {
  const r = reader();
  try {
    await r.render('![网络图][remote]\n\n[remote]: https://example.com/a(b).png "图片"\n\n![本地图](<images/测试 图.png>)\n\n![绝对图](file:///tmp/demo.png)');
    const images = [...r.document.querySelectorAll('article img')];
    assert.equal(images.length, 3);
    assert.equal(images[0].src, 'https://example.com/a(b).png');
    assert.equal(decodeURI(images[1].src), 'touch-markdown://document/tmp/文档/images/测试 图.png');
    assert.equal(images[2].src, 'touch-markdown://document/tmp/demo.png');
    images[0].dispatchEvent(new r.window.Event('error'));
    assert.ok(images[0].parentElement.classList.contains('failed'));
    images[0].parentElement.querySelector('button').click();
    assert.ok(images[0].parentElement.classList.contains('loading'));
  } finally { r.close(); }
});

test('脚注、公式和安全 HTML 可呈现，脚本与事件不进入文档', async () => {
  const r = reader();
  try {
    await r.render('---\ntitle: hidden\n---\n# 文档\n\n公式 $E=mc^2$，脚注[^1]。\n\n[^1]: 注释内容\n\n<details><summary>展开</summary>说明<br>下一行</details>\n\n<script>window.pwned=true</script><img src="https://example.com/a.png" onerror="window.pwned=true"><iframe src="https://example.com"></iframe>\n\n[危险](javascript:alert(1))');
    assert.ok(r.document.querySelector('.katex'));
    assert.ok(r.document.querySelector('.katex-html [style]'));
    assert.ok(r.document.querySelector('.footnotes'));
    assert.equal(r.document.querySelector('summary').textContent, '展开');
    assert.equal(r.document.querySelectorAll('article script,article iframe,article [onerror]').length, 0);
    assert.equal(r.window.pwned, undefined);
    assert.ok(!r.document.querySelector('article').textContent.includes('title: hidden'));
    assert.ok(![...r.document.querySelectorAll('a')].some(a => a.href.startsWith('javascript:')));
  } finally { r.close(); }
});

test('重复标题的真实 DOM 锚点唯一，代码复制不改动原文', async () => {
  const r = reader();
  try {
    await r.render('# 重复\n\n## 重复\n\n```text\n**literal**\n```');
    const ids = [...r.document.querySelectorAll('h1,h2')].map(h => h.id);
    assert.equal(new Set(ids).size, 2);
    const headings = r.messages.find(message => message.headings)?.headings;
    assert.deepEqual(Array.from(headings, h => h.anchor), ids);
    r.document.querySelector('.code-toolbar button').click();
    assert.ok(r.messages.some(message => message.action === 'copy' && message.text === '**literal**\n'));
  } finally { r.close(); }
});

test('切换文件后，相对文档链接和图像使用新文档目录', async () => {
  const r = reader();
  try {
    await r.render('[下一篇](other.md)\n\n![图片](../assets/a.png)\n\n![网络图](//example.com/image.png)');
    assert.equal(decodeURI(r.document.querySelector('article a').href), 'touch-markdown://document/tmp/文档/other.md');
    assert.equal(r.document.querySelectorAll('article img')[1].src, 'https://example.com/image.png');
    await r.window.touchMarkdown.render({ source: '[下一篇](other.md)', document: 'second.md',
      baseURL: 'touch-markdown://document/tmp/second/', fontSize: 18, dark: false, reduceMotion: true,
      palette: { primaryText: '#111', secondaryText: '#555', accent: '#536f9a', surface: '#eee', background: '#fff', border: '#ddd' } });
    assert.equal(r.document.querySelector('article a').href, 'touch-markdown://document/tmp/second/other.md');
    assert.equal(r.document.documentElement.style.getPropertyValue('--font-size'), '18px');
  } finally { r.close(); }
});

test('开头的分隔线不是 YAML 元数据时必须完整保留正文', async () => {
  const r = reader();
  try {
    await r.render('---\n# 第一章\n\n重要正文\n\n---\n\n第二章');
    assert.equal(r.document.querySelector('h1').textContent, '第一章');
    assert.ok(r.document.querySelector('article').textContent.includes('重要正文'));
    assert.equal(r.document.querySelectorAll('hr').length, 2);
  } finally { r.close(); }
});
