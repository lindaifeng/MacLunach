import MarkdownIt from 'markdown-it';
import anchor from 'markdown-it-anchor';
import footnote from 'markdown-it-footnote';
import taskLists from 'markdown-it-task-lists';
import deflist from 'markdown-it-deflist';
import { katex } from '@mdit/plugin-katex';
import hljs from 'highlight.js/lib/core';
import swift from 'highlight.js/lib/languages/swift';
import javascript from 'highlight.js/lib/languages/javascript';
import typescript from 'highlight.js/lib/languages/typescript';
import python from 'highlight.js/lib/languages/python';
import bash from 'highlight.js/lib/languages/bash';
import json from 'highlight.js/lib/languages/json';
import xml from 'highlight.js/lib/languages/xml';
import css from 'highlight.js/lib/languages/css';
import sql from 'highlight.js/lib/languages/sql';
import yaml from 'highlight.js/lib/languages/yaml';
import java from 'highlight.js/lib/languages/java';
import cpp from 'highlight.js/lib/languages/cpp';
import rust from 'highlight.js/lib/languages/rust';
import go from 'highlight.js/lib/languages/go';
import mermaid from 'mermaid';
import DOMPurify from 'dompurify';
import { parseDocument, isMap } from 'yaml';

Object.entries({ swift, javascript, typescript, python, bash, json, xml, css, sql, yaml, java, cpp, rust, go })
  .forEach(([name, language]) => hljs.registerLanguage(name, language));

const post = (name, value) => window.webkit?.messageHandlers?.[name]?.postMessage(value);
let revision = 0;
let currentTheme = '';
let activeHeading = null;
let observer;
let previousPayload;
const article = document.querySelector('article');
DOMPurify.addHook('uponSanitizeAttribute', (_node, data) => {
  if (data.attrName === 'style' && /url\s*\(|expression\s*\(|@import|position\s*:\s*(fixed|sticky)/i.test(data.attrValue)) data.keepAttr = false;
});
const md = new MarkdownIt({
  html: true, linkify: true, typographer: false,
  highlight(source, language) {
    if (language && hljs.getLanguage(language)) {
      try { return hljs.highlight(source, { language, ignoreIllegals: true }).value; } catch {}
    }
    return '';
  },
}).use(anchor, { slugify: value => value.trim().toLowerCase().replace(/\s+/g, '-') })
  .use(footnote).use(taskLists, { enabled: false, label: false }).use(deflist)
  .use(katex, { throwOnError: false, trust: false, strict: 'ignore', delimiters: 'all', mathFence: true });

// 本地图片由原生资源处理器读取；不允许 Markdown 引入脚本或嵌入网页。
const defaultValidateLink = md.validateLink;
md.validateLink = url => /^(file:|touch-markdown:)/i.test(url) || defaultValidateLink(url);
const fence = md.renderer.rules.fence;
md.renderer.rules.fence = (tokens, index, options, env, renderer) => {
  if (tokens[index].info.trim().toLowerCase() === 'mermaid') {
    return `<div class="mermaid-source" role="img" aria-label="Mermaid 图表"><pre>${md.utils.escapeHtml(tokens[index].content)}</pre></div>`;
  }
  return fence(tokens, index, options, env, renderer);
};

function publishHeadings() {
  const headings = Array.from(article.querySelectorAll('h1,h2,h3,h4,h5,h6')).map((node, index) => {
    if (!node.id) node.id = `touch-heading-${index}`;
    return { level: Number(node.tagName.slice(1)), title: node.textContent || '', anchor: node.id };
  });
  post('touchMarkdownOutline', headings);
  publishActiveHeading();
}

function publishActiveHeading() {
  const headings = [...article.querySelectorAll('h1,h2,h3,h4,h5,h6')];
  const heading = headings.filter(node => node.getBoundingClientRect().top <= 60).at(-1) || headings[0];
  if (heading?.id !== activeHeading) {
    activeHeading = heading?.id ?? null;
    post('touchMarkdownAction', { action: 'activeHeading', anchor: activeHeading });
  }
}

function enhanceCodeBlocks() {
  article.querySelectorAll('pre > code').forEach(code => {
    const wrapper = document.createElement('div');
    wrapper.className = 'code-block';
    const toolbar = document.createElement('div');
    toolbar.className = 'code-toolbar';
    const label = document.createElement('span');
    label.textContent = [...code.classList].find(name => name.startsWith('language-'))?.slice(9) || '代码';
    const copy = document.createElement('button');
    copy.textContent = '复制';
    copy.setAttribute('aria-label', '复制代码');
    copy.addEventListener('click', () => {
      post('touchMarkdownAction', { action: 'copy', text: code.textContent });
      copy.textContent = '已复制';
      setTimeout(() => { if (copy.isConnected) copy.textContent = '复制'; }, 1500);
    });
    toolbar.append(label, copy);
    code.parentElement.replaceWith(wrapper);
    wrapper.append(toolbar, code.parentElement);
  });
}

function resolveImage(source, baseURL) {
  try {
    if (source.startsWith('//')) return `https:${source}`;
    // file:// 链接统一经过只允许图像的原生处理器。
    if (source.startsWith('file:')) {
      const local = new URL(source);
      return `touch-markdown://document${local.pathname}`;
    }
    if (source.startsWith('/') && !source.startsWith('//')) {
      return `touch-markdown://document${new URL(source, 'file:///').pathname}`;
    }
    return new URL(source, baseURL).href;
  } catch { return ''; }
}

function enhanceImages(baseURL) {
  article.querySelectorAll('img').forEach(img => {
    const original = img.getAttribute('src') || '';
    const url = resolveImage(original, baseURL);
    const frame = document.createElement('span');
    frame.className = 'image-frame loading';
    const status = document.createElement('span');
    status.className = 'image-status';
    status.textContent = '正在加载图片…';
    status.setAttribute('role', 'status');
    const retry = document.createElement('button');
    retry.className = 'image-retry';
    retry.textContent = '重新加载';
    img.replaceWith(frame);
    frame.append(img, status, retry);
    // 占位态会隐藏原图，使用 eager 避免 WebKit 将它判定为永不进入视口。
    img.loading = 'eager';
    img.decoding = 'async';
    img.referrerPolicy = 'no-referrer';
    img.tabIndex = 0;
    img.setAttribute('role', 'button');
    img.setAttribute('aria-label', `放大图片：${img.alt || '文档图片'}`);
    img.removeAttribute('srcset');
    img.addEventListener('load', () => {
      frame.className = 'image-frame loaded';
      publishActiveHeading();
    });
    img.addEventListener('error', () => {
      frame.className = 'image-frame failed';
      status.textContent = `图片无法加载${img.alt ? `：${img.alt}` : ''}。链接可能已失效、受到防盗链限制或当前网络不可用。`;
    });
    retry.addEventListener('click', () => {
      frame.className = 'image-frame loading';
      status.textContent = '正在加载图片…';
      img.removeAttribute('src');
      img.src = url;
    });
    const show = () => { if (img.naturalWidth) showImage(img); };
    img.addEventListener('click', show);
    img.addEventListener('keydown', event => { if (event.key === 'Enter' || event.key === ' ') { event.preventDefault(); show(); } });
    img.src = url;
  });
}

function showImage(image) {
  const dialog = document.querySelector('#image-viewer');
  const large = dialog.querySelector('img');
  large.src = image.src;
  large.alt = image.alt;
  dialog.querySelector('figcaption').textContent = image.alt || '文档图片';
  dialog.showModal();
}

document.querySelector('#image-viewer button').addEventListener('click', () => document.querySelector('#image-viewer').close());
document.querySelector('#image-viewer').addEventListener('click', event => {
  if (event.target.id === 'image-viewer') event.target.close();
});

async function renderDiagrams(version, palette) {
  const themeKey = JSON.stringify(palette);
  if (themeKey !== currentTheme) {
    mermaid.initialize({ startOnLoad: false, securityLevel: 'strict', theme: 'base',
      htmlLabels: false, flowchart: { htmlLabels: false }, look: 'classic',
      themeVariables: {
        fontFamily: '-apple-system, BlinkMacSystemFont, sans-serif', fontSize: '14px',
        primaryColor: palette.surface, primaryTextColor: palette.primaryText,
        primaryBorderColor: palette.accent, lineColor: palette.secondaryText,
        secondaryColor: palette.background, tertiaryColor: palette.surface,
        background: palette.background, mainBkg: palette.surface, textColor: palette.primaryText,
      },
    });
    currentTheme = themeKey;
  }
  for (const [index, container] of [...article.querySelectorAll('.mermaid-source')].entries()) {
    if (version !== revision) return;
    const source = container.textContent;
    try {
      const { svg } = await mermaid.render(`diagram-${version}-${index}`, source);
      if (version !== revision || !container.isConnected) return;
      container.innerHTML = DOMPurify.sanitize(svg, { USE_PROFILES: { svg: true, svgFilters: true }, ADD_ATTR: ['dominant-baseline'] });
    } catch {
      document.getElementById(`ddiagram-${version}-${index}`)?.remove();
      container.classList.add('diagram-error');
      const message = document.createElement('p');
      message.textContent = '图表语法无法解析，以下保留原始内容：';
      container.prepend(message);
    }
  }
}

window.touchMarkdown = {
  async render(payload) {
    const onlyTypographyChanged = previousPayload && payload.source === previousPayload.source &&
      payload.document === previousPayload.document && payload.baseURL === previousPayload.baseURL &&
      payload.dark === previousPayload.dark && payload.reduceMotion === previousPayload.reduceMotion &&
      JSON.stringify(payload.palette) === JSON.stringify(previousPayload.palette);
    previousPayload = payload;
    if (onlyTypographyChanged) {
      document.documentElement.style.setProperty('--font-size', `${payload.fontSize || 16}px`);
      return;
    }
    const version = ++revision;
    const documentChanged = article.dataset.document !== payload.document;
    const progress = documentChanged ? 0 : window.scrollY / Math.max(1, document.documentElement.scrollHeight - innerHeight);
    const root = document.documentElement;
    Object.entries(payload.palette).forEach(([key, value]) => root.style.setProperty(`--${key}`, value));
    root.style.setProperty('--font-size', `${payload.fontSize || 16}px`);
    root.dataset.dark = payload.dark ? 'true' : 'false';
    root.dataset.reduceMotion = payload.reduceMotion ? 'true' : 'false';
    let source = payload.source;
    // 只隐藏完整的文件开头 YAML 元数据区，不影响正文分隔线。
    source = source.replace(/^\uFEFF?---\r?\n([\s\S]*?)\r?\n(?:---|\.\.\.)[ \t]*(?:\r?\n|$)/, (original, metadata) => {
      try {
        const yaml = parseDocument(metadata, { schema: 'failsafe', strict: true, uniqueKeys: true });
        return yaml.errors.length === 0 && isMap(yaml.contents) && yaml.contents.items.length > 0 ? '' : original;
      } catch { return original; }
    });
    const html = md.render(source);
    article.innerHTML = DOMPurify.sanitize(html, {
      USE_PROFILES: { html: true, mathMl: true, svg: true },
      ADD_TAGS: ['annotation', 'semantics'], ADD_ATTR: ['target'],
      FORBID_TAGS: ['style', 'script', 'iframe', 'object', 'embed', 'form', 'textarea', 'video', 'audio', 'link', 'meta'],
      FORBID_ATTR: ['srcset'],
      ALLOWED_URI_REGEXP: /^(?:(?:https?|mailto|tel|file|touch-markdown):|data:image\/(?:png|gif|jpeg|webp);base64,|[^a-z]|[a-z+.-]+(?:[^a-z+.: -]|$))/i,
    });
    article.dataset.document = payload.document;
    article.querySelectorAll('table').forEach(table => {
      const wrapper = document.createElement('div');
      wrapper.className = 'table-scroll';
      table.replaceWith(wrapper);
      wrapper.append(table);
    });
    enhanceCodeBlocks();
    enhanceImages(payload.baseURL);
    article.querySelectorAll('a').forEach(link => {
      link.removeAttribute('target');
      link.rel = 'noopener noreferrer';
      if (link.getAttribute('href')?.startsWith('#')) {
        link.addEventListener('click', event => {
          event.preventDefault();
          let id;
          try { id = decodeURIComponent(link.hash.slice(1)); } catch { id = link.hash.slice(1); }
          document.getElementById(id)?.scrollIntoView({ behavior: payload.reduceMotion ? 'instant' : 'smooth', block: 'start' });
        });
      } else if (link.hasAttribute('href')) {
        try {
          const href = link.getAttribute('href');
          link.href = href.startsWith('//') ? `https:${href}` : new URL(href, payload.baseURL).href;
        } catch { link.removeAttribute('href'); }
      }
    });
    publishHeadings();
    window.scrollTo(0, progress * Math.max(0, document.documentElement.scrollHeight - innerHeight));
    observer?.disconnect();
    observer = new ResizeObserver(publishActiveHeading);
    observer.observe(article);
    post('touchMarkdownAction', { action: 'rendered', revision: version });
    await renderDiagrams(version, payload.palette);
    if (version === revision) publishHeadings();
  },
  setFontSize(size) { document.documentElement.style.setProperty('--font-size', `${size}px`); },
  scrollTo(progress) { window.scrollTo(0, progress * Math.max(0, document.documentElement.scrollHeight - innerHeight)); },
};

let scrollTimer;
window.addEventListener('scroll', () => {
  clearTimeout(scrollTimer);
  scrollTimer = setTimeout(publishActiveHeading, 80);
}, { passive: true });
post('touchMarkdownAction', { action: 'ready' });
