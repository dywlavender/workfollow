import test from 'node:test';
import assert from 'node:assert/strict';
import { renderRawMarkdown, slugify } from '../pipeline.js';

test('renders GFM tables, strikethrough, and task lists', () => {
  const html = renderRawMarkdown(`
| 列 A | 列 B |
| --- | --- |
| ~~删除~~ | 正常 |

- [x] 已完成
- [ ] 待完成
`);
  assert.match(html, /<div class="md-table-wrap"><table>/);
  assert.match(html, /<s>删除<\/s>/);
  assert.match(html, /class="task-list-item-checkbox"/);
  assert.match(html, /checked/);
});

test('renders all five GitHub Alert variants with nested markdown', () => {
  const md = [
    '> [!NOTE]',
    '> 说明内容 `code`',
    '',
    '> [!TIP]',
    '> 提示内容',
    '',
    '> [!IMPORTANT]',
    '> 重要内容',
    '',
    '> [!WARNING]',
    '> 警告内容',
    '',
    '> [!CAUTION]',
    '> 危险内容',
  ].join('\n');
  const html = renderRawMarkdown(md);
  for (const kind of ['note', 'tip', 'important', 'warning', 'caution']) {
    assert.match(html, new RegExp(`markdown-alert-${kind}`));
  }
  assert.match(html, /<code>code<\/code>/);
});

test('renders KaTeX inline and block math while preserving currency amounts', () => {
  const html = renderRawMarkdown(`
价格是 $100 到 $200，不是公式。行内公式：$E = mc^2$ 与 \\(a^2 + b^2 = c^2\\)。

$$
\\int_0^1 x^2 \\, dx = \\frac{1}{3}
$$
`);
  assert.match(html, /价格是 \$100 到 \$200/);
  assert.match(html, /class="md-math-inline"/);
  assert.match(html, /class="md-math-block"/);
  assert.match(html, /class="katex"/);
});

test('highlights code with Shiki dual themes and wraps Mermaid fences', () => {
  const html = renderRawMarkdown(`
\`\`\`swift
let greeting = "Hello"
\`\`\`

\`\`\`mermaid
sequenceDiagram
  Alice->>Bob: Hi
\`\`\`
`);
  assert.match(html, /class="md-code-card"/);
  assert.match(html, />Swift</);
  assert.match(html, /--shiki-dark:/);
  assert.match(html, /class="md-mermaid-card"/);
  assert.match(html, /data-mermaid-source="/);
});

test('renders carousel blocks with nested code fences and file links', () => {
  const html = renderRawMarkdown(`
查看 [viewer.js](file:///tmp/viewer.js#L10-L20)

\`\`\`\`carousel
第一页说明
<!-- slide -->
\`\`\`ts
export const ok = true;
\`\`\`
\`\`\`\`
`);
  assert.match(html, /class="md-file-link"/);
  assert.match(html, /data-file-url="file:\/\/\/tmp\/viewer\.js#L10-L20"/);
  assert.match(html, /data-carousel-total="2"/);
  assert.match(html, /1 \/ 2/);
  assert.match(html, />TypeScript</);
});

test('slugify handles CJK and deduplicates repeated headings', () => {
  const seen = new Map();
  assert.equal(slugify('系统架构 Overview', seen), '系统架构-overview');
  assert.equal(slugify('系统架构 Overview', seen), '系统架构-overview-1');
});

test('blocks javascript: links while allowing file:// links', () => {
  const html = renderRawMarkdown('[bad](javascript:alert(1)) [ok](file:///tmp/a.md)');
  assert.doesNotMatch(html, /href="javascript:/i);
  assert.match(html, /href="file:\/\/\/tmp\/a\.md"/);
});
