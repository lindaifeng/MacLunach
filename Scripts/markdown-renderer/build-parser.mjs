import { build } from 'esbuild';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
const root = path.dirname(fileURLToPath(import.meta.url));
const output = path.resolve(root, '../../Packages/TouchKit/Sources/ParserToolsFeature/Resources');
await mkdir(output, { recursive: true });
await build({ entryPoints: [path.join(root, 'parser-entry.js')],
  outfile: path.join(output, 'parser.js'), bundle: true, minify: true,
  format: 'iife', globalName: 'TouchParser', platform: 'browser',
  target: 'safari17', legalComments: 'eof' });
const licenses = [];
for (const name of ['yaml', 'terser', '@jridgewell/source-map', '@jridgewell/gen-mapping', '@jridgewell/trace-mapping', '@jridgewell/sourcemap-codec', '@jridgewell/resolve-uri']) {
  const directory = path.join(root, 'node_modules', name);
  const metadata = JSON.parse(await readFile(path.join(directory, 'package.json'), 'utf8'));
  const license = await readFile(path.join(directory, 'LICENSE'), 'utf8');
  licenses.push(`${name} ${metadata.version}\n${license}`);
}
await writeFile(path.join(output, 'LICENSES.txt'), licenses.join('\n\n---\n\n'));
console.log('解析资源已生成：' + output);
