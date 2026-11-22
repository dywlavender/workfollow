// Markdown 输入规则表（纯数据 + 纯谓词，可单测）。
//
// 规则顺序有意义：** 在 * 之前（否则 **x** 会先命中 italic）。
//
// suppression 上下文（editor.js 组装 view 相关部分后传入）：
//   parentKind    选区所在块的 kind
//   atLineEnd     end === $from.end()（divider 只在行尾触发）
//   precedingChar start 前一个字符（start === $from.start() 时为 null）
export const inputRuleSpecs = [
  { name: 'divider', type: 'divider', pattern: /^(?:-{3,}|\*{3,}|_{3,})$/ },
  { name: 'heading', type: 'block', pattern: /^(#{1,6})\s$/, attrs: match => ({ kind: 'heading', level: match[1].length }) },
  { name: 'bullet', type: 'block', pattern: /^[-*+]\s$/, attrs: () => ({ kind: 'bullet' }) },
  { name: 'ordered', type: 'block', pattern: /^(\d+)\.\s$/, attrs: match => ({ kind: 'ordered', listStart: Number(match[1]) }) },
  { name: 'checklist', type: 'block', pattern: /^\[([ xX])\]\s$/, attrs: match => ({ kind: 'checklist', checked: match[1].toLowerCase() === 'x' }) },
  { name: 'quote', type: 'block', pattern: /^>\s$/, attrs: () => ({ kind: 'quote' }) },
  { name: 'code', type: 'block', pattern: /^`{3,}$/, attrs: () => ({ kind: 'code' }) },
  { name: 'bold', type: 'inline', mark: 'bold', pattern: /\*\*([^*]+)\*\*$/ },
  { name: 'bold-underscore', type: 'inline', mark: 'bold', pattern: /__([^_]+)__$/ },
  { name: 'strikethrough', type: 'inline', mark: 'strikethrough', pattern: /~~([^~]+)~~$/ },
  { name: 'inline-code', type: 'inline', mark: 'code', pattern: /`([^`]+)`$/ },
  { name: 'highlight', type: 'inline', mark: 'highlight', pattern: /==([^=]+)==$/ },
  { name: 'highlight-colon', type: 'inline', mark: 'highlight', pattern: /::([^:]+)::$/ },
  { name: 'italic', type: 'inline', mark: 'italic', pattern: /\*([^*]+)\*$/, repeatGuard: true },
  { name: 'italic-underscore', type: 'inline', mark: 'italic', pattern: /_([^_]+)_$/, repeatGuard: true },
  { name: 'underline', type: 'inline', mark: 'underline', pattern: /~([^~]+)~$/, repeatGuard: true },
  { name: 'link', type: 'link', pattern: /\[([^\]]+)\]\(([^\s()]+)\)$/ },
];

// 规则是否被当前上下文抑制（抑制时 handler 返回 null，ProseMirror 会继续
// 尝试下一条规则）。语义与历史实现逐条一致：
//   - 代码块内抑制一切 markdown 触发（divider 还要求行尾）；
//   - italic/underline 在「触发字符与前一个字符相同」时抑制（snake_case
//     里的下划线、a*b*c 中途补星号都不该触发）。
export function suppressed(spec, { parentKind, atLineEnd = true, precedingChar = null, match } = {}) {
  if (parentKind === 'code') return true;
  if (spec.type === 'divider') return !atLineEnd;
  // 连字保护：触发字符（match[0][0]，如 * / _ / ~）与前一个字符相同——
  // snake_case 里补第二个 _、a*b*c 中途补 * 都不该触发。
  return spec.repeatGuard === true && precedingChar !== null && match != null
    && precedingChar === match[0][0];
}
