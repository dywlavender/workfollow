import * as esbuild from 'esbuild';
import { copyFile, mkdir, readFile, writeFile } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = dirname(fileURLToPath(import.meta.url));
const out = resolve(process.argv[2] ?? join(root, 'dist'));
const shared = join(root, '../markdown-viewer/node_modules');
await mkdir(out, { recursive: true });
const result = await esbuild.build({
  absWorkingDir: root,
  entryPoints: { editor: 'src/editor.js', 'note-mermaid': 'src/mermaid-runtime.js' },
  outdir: out,
  bundle: true,
  minify: true,
  metafile: true,
  format: 'iife',
  platform: 'browser',
  target: 'safari17',
  nodePaths: [shared],
  loader: { '.woff2': 'file', '.woff': 'file', '.ttf': 'file', '.svg': 'text' },
  assetNames: 'fonts/[name]',
  legalComments: 'none',
});

const dependencies = new Set();
for (const filename of Object.keys(result.metafile.inputs)) {
  const match = filename.match(/^(.*node_modules\/(?:@[^/]+\/)?[^/]+)\//);
  if (match) dependencies.add(match[1]);
}
const notices = [];
for (const directory of [...dependencies].sort()) {
  const manifest = JSON.parse(await readFile(join(root, directory, 'package.json'), 'utf8'));
  let license;
  for (const filename of ['LICENSE', 'LICENSE.md', 'LICENSE.txt', 'LICENSE-MIT', 'license']) {
    license = await readFile(join(root, directory, filename), 'utf8').catch(() => undefined);
    if (license) break;
  }
  notices.push(`${manifest.name} ${manifest.version}\n${license ?? manifest.license}`);
}
await writeFile(join(out, 'THIRD_PARTY_NOTICES.txt'), notices.join('\n\n'));
await copyFile(join(root, 'index.html'), join(out, 'index.html'));
console.log('TipTap 笔记离线资源已构建。');
