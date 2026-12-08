import { build } from 'esbuild';
import { mkdir, readFile, writeFile, cp } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const root = path.dirname(fileURLToPath(import.meta.url));
const output = path.resolve(root, '../../Packages/TouchKit/Sources/MarkdownPreviewFeature/Resources/Reader');
await mkdir(output, { recursive: true });
await build({
  entryPoints: [path.join(root, 'src/reader.js')], outfile: path.join(output, 'reader.js'),
  bundle: true, minify: true, format: 'iife', target: 'safari17', legalComments: 'eof',
});
const katexCSS = await readFile(path.join(root, 'node_modules/katex/dist/katex.min.css'), 'utf8');
const readerCSS = await readFile(path.join(root, 'src/reader.css'), 'utf8');
await writeFile(path.join(output, 'reader.css'), `${katexCSS}\n${readerCSS}`);
await cp(path.join(root, 'node_modules/katex/dist/fonts'), path.join(output, 'fonts'), { recursive: true });
const packages = ['markdown-it', 'markdown-it-anchor', 'markdown-it-deflist', 'markdown-it-footnote',
  'markdown-it-task-lists', '@mdit/plugin-katex', 'highlight.js', 'katex', 'mermaid', 'dompurify', 'yaml'];
const licenses = [];
for (const name of packages) {
  const directory = path.join(root, 'node_modules', name);
  const metadata = JSON.parse(await readFile(path.join(directory, 'package.json'), 'utf8'));
  let license = metadata.license || '';
  for (const filename of ['LICENSE', 'LICENSE.md', 'LICENSE.txt', 'license.txt']) {
    try { license = await readFile(path.join(directory, filename), 'utf8'); break; } catch {}
  }
  licenses.push(`${name} ${metadata.version}\n${license}`);
}
await writeFile(path.join(output, 'LICENSES.txt'), licenses.join('\n\n---\n\n'));
console.log(`Markdown 阅读资源已生成：${output}`);
