// Build the standalone offline WKWebView Markdown viewer runtime.
import * as esbuild from 'esbuild';
import { copyFile, mkdir, readFile, writeFile } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = dirname(fileURLToPath(import.meta.url));
const out = process.argv[2] ? resolve(process.argv[2]) : join(root, 'dist');
await mkdir(out, { recursive: true });

const result = await esbuild.build({
  entryPoints: [join(root, 'viewer.js')],
  outfile: join(out, 'viewer.js'),
  bundle: true,
  format: 'iife',
  platform: 'browser',
  target: 'safari17',
  minify: true,
  metafile: true,
  sourcemap: false,
  legalComments: 'none',
  mainFields: ['module', 'browser', 'main'],
  conditions: ['import', 'browser', 'default'],
  loader: {
    '.css': 'css',
    '.svg': 'text',
    '.woff2': 'file',
    '.woff': 'file',
    '.ttf': 'file',
  },
  assetNames: 'fonts/[name]-[hash]',
});

await copyFile(join(root, 'index.html'), join(out, 'index.html'));

const packages = new Set();
for (const input of Object.keys(result.metafile.inputs)) {
  const match = input.match(/node_modules\/((?:@[^/]+\/)?[^/]+)/);
  if (match) packages.add(match[1]);
}

const notices = [];
for (const name of [...packages].sort()) {
  const directory = join(root, 'node_modules', name);
  const manifestPath = join(directory, 'package.json');
  if (!existsSync(manifestPath)) continue;
  const { version, license, repository } = JSON.parse(await readFile(manifestPath, 'utf8'));
  let text;
  for (const file of ['LICENSE', 'LICENSE.md', 'LICENSE.txt', 'license', 'license.md', 'LICENSE-MIT']) {
    text = await readFile(join(directory, file), 'utf8').catch(() => undefined);
    if (text) break;
  }
  notices.push(`${name} ${version}\n${text ?? `License: ${license}\n${repository?.url ?? repository ?? ''}`}`);
}

await writeFile(join(out, 'THIRD_PARTY_NOTICES.txt'), notices.join('\n\n' + '='.repeat(72) + '\n\n'));
console.log(`MarkdownViewer 离线资源已构建到 ${out}`);
