import MarkdownIt from 'markdown-it';
import DOMPurify from 'dompurify';
import markdownItTaskLists from 'markdown-it-task-lists';
import { DOMSerializer } from '@tiptap/pm/model';
import { MarkdownSerializer, MarkdownSerializerState, defaultMarkdownSerializer } from '@tiptap/pm/markdown';
import { mathPlugin } from '../../markdown-viewer/math-plugin.js';
import { escapeHtml, highlightCode } from '../../markdown-viewer/highlighter.js';

export const alertLabels = { note: '提示', tip: '技巧', important: '重要', warning: '警告', caution: '注意' };
const marker = /^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\](?:[ \t]+([^\n\r]*))?[ \t]*(?:\r?\n|$)/i;
const fenceMeta = /(?:^|\s)filename=("(?:\\.|[^"\\])*")/;

const parser = new MarkdownIt({ html: true, linkify: true });
parser.validateLink = url => /^(?:workfollow-note-asset:\/\/file\/|workfollow:\/\/|file:\/\/\/|data:image\/(?:png|jpeg|gif|webp);base64,)/i.test(url) ||
  MarkdownIt.prototype.validateLink.call(parser, url);
parser.core.ruler.after('block', 'workfollow_alerts', ({ tokens }) => {
  for (let index = 0; index < tokens.length - 2; index++) {
    const open = tokens[index], first = tokens[index + 2];
    if (open.type !== 'blockquote_open' || tokens[index + 1].type !== 'paragraph_open' || first.type !== 'inline') continue;
    const match = first.content.match(marker);
    if (!match) continue;
    open.attrSet('data-callout', match[1].toLowerCase());
    const customTitle = match[2]?.trim() || '';
    const body = first.content.slice(match[0].length);
    const hasFollowingBlock = tokens[index + 4]?.type !== 'blockquote_close';
    if (customTitle && !body.trim() && !hasFollowingBlock) {
      // Single-line alert (`> [!TIP] 正文内容`): treat trailing text as rich body, not plain title.
      first.content = customTitle;
    } else {
      if (customTitle) open.attrSet('data-callout-title', customTitle);
      // Discard the marker paragraph only when the card already has a body.
      if (!body.trim() && hasFollowingBlock) {
        tokens.splice(index + 1, 3);
      } else {
        first.content = body;
      }
    }
  }
});
parser.use(markdownItTaskLists).use(mathPlugin);
for (const type of ['math_inline', 'math_inline_display', 'math_block']) {
  const tag = type === 'math_block' ? 'div' : 'span';
  parser.renderer.rules[type] = (tokens, index) =>
    `<${tag} data-latex="${escapeHtml(tokens[index].content)}"${type === 'math_inline_display' ? ' data-display="true"' : ''}></${tag}>`;
}

const renderFence = parser.renderer.rules.fence;
parser.renderer.rules.fence = (tokens, index, options, env, renderer) => {
  const token = tokens[index], info = token.info.trim();
  const language = info.split(/\s+/)[0];
  const flags = info.slice(language.length);
  const filename = flags.match(fenceMeta);
  const optionsWithoutFilename = (filename ? flags.replace(filename[0], '') : flags).trim().split(/\s+/);
  const numbered = optionsWithoutFilename.includes('linenumbers');
  const wrap = optionsWithoutFilename.includes('wrap');
  if (!filename && !numbered && !wrap) return renderFence(tokens, index, options, env, renderer);
  let name = '';
  if (filename) {
    try { name = JSON.parse(filename[1]); } catch { name = ''; }
  }
  const lang = language === 'text' ? '' : language;
  return '<pre data-language="' + escapeHtml(lang) + '" data-filename="' + escapeHtml(name)
    + '" data-line-numbers="' + numbered + '" data-wrap="' + wrap + '"><code>' + escapeHtml(token.content) + '</code></pre>\n';
};

const sanitizer = { USE_PROFILES: { html: true }, ADD_ATTR: ['data-callout', 'data-latex', 'data-display',
  'data-toggle-body', 'data-type', 'data-checked', 'data-caption', 'data-legacy-style',
  'data-indent', 'data-align', 'data-note-columns', 'data-note-column', 'data-ratios', 'data-ink-tone', 'data-highlight-tone'],
  ALLOWED_URI_REGEXP: /^(?:(?:https?|mailto|tel|file|workfollow|workfollow-note-asset):|[^a-z]|[a-z+.\-]+(?:[^a-z+.\-:]|$))/i };

export function markdownDOM(source) {
  const container = document.createElement('div');
  container.innerHTML = DOMPurify.sanitize(parser.render(source), sanitizer);
  for (const list of container.querySelectorAll('ul.contains-task-list, ol.contains-task-list')) {
    let current;
    for (const item of [...list.children]) {
      const checkbox = item.classList.contains('task-list-item') && item.querySelector('input.task-list-item-checkbox');
      const isTask = Boolean(checkbox);
      if (!current || Boolean(current.dataset.type) !== isTask) {
        current = document.createElement(isTask ? 'ul' : list.tagName);
        if (isTask) current.dataset.type = 'taskList';
        if (current.tagName === 'OL') current.start = list.start + [...list.children].indexOf(item);
        list.before(current);
      }
      if (isTask) {
        item.dataset.type = 'taskItem';
        item.dataset.checked = String(checkbox.checked);
        checkbox.remove();
      }
      current.append(item);
    }
    list.remove();
  }
  for (const code of container.querySelectorAll('pre > code')) {
    const language = [...code.classList].find(name => name.startsWith('language-'));
    if (language) code.parentElement.dataset.language = language.slice(9);
    if (code.textContent.endsWith('\n')) code.textContent = code.textContent.slice(0, -1);
  }
  for (const block of [...container.querySelectorAll('p > :is(a[data-note-file],a[data-note-bookmark])')]) {
    const parent = block.parentElement;
    if (parent.children.length === 1 && parent.textContent.trim() === block.textContent.trim()) parent.replaceWith(block);
  }
  for (const image of [...container.querySelectorAll('p > img[src]')]) {
    const parent = image.parentElement;
    if (parent.textContent.trim() || parent.children.length !== 1) continue;
    const figure = document.createElement('figure');
    figure.dataset.type = 'noteImage';
    const caption = document.createElement('figcaption');
    caption.textContent = image.dataset.caption ?? '';
    parent.replaceWith(figure);
    figure.append(image, caption);
  }
  return container;
}

export function looksLikeMarkdown(text) {
  if (/<(?:p|h[1-6]|div|table|span|mark)\b[^>]*\bdata-(?:indent|align|note-columns|block-bg|body-size|note-date|note-tag|ink-tone|highlight-tone)\s*=/.test(text)) return true;
  return /^(?: {0,3}(?:#{1,6}\s|[-+*]\s|\d+[.)]\s|>\s?|\x60{3,}|~{3,}|\$\$|---\s*$|<details\b)|\s*\||\s*\[[ xX]\]\s)/m.test(text)
    || /(?:!?)\[[^\]\n]+\]\([^)\n]+\)|\*\*[^*\n]+\*\*|~~[^~\n]+~~|\x60[^\x60\n]+\x60|\$[^\s$\n][^$\n]*\$(?![\w$])/.test(text);
}

const base = defaultMarkdownSerializer.nodes;
const defaultMarks = defaultMarkdownSerializer.marks;
const color = value => /^#[\da-f]{3}(?:[\da-f]{3})?$/i.test(value ?? '') ? value : '';
const toneData = (name, tone) => tone && /^[a-z]+$/.test(tone) ? ' data-' + name + '-tone="' + tone + '"' : '';
const colorAttr = (property, value) => color(value) ? ' style="' + property + ':' + value + '"' : '';
const marks = {
  bold: defaultMarks.strong,
  italic: defaultMarks.em,
  code: defaultMarks.code,
  link: defaultMarks.link,
  strike: { open: '~~', close: '~~', mixable: true, expelEnclosingWhitespace: true },
  underline: { open: '<u>', close: '</u>', mixable: true },
  highlight: { open: (_, mark) => '<mark' + colorAttr('background-color', mark.attrs.color) +
    toneData('highlight', mark.attrs.tone) + '>', close: '</mark>' },
  textStyle: { open: (_, mark) => '<span' + colorAttr('color', mark.attrs.color) +
    toneData('ink', mark.attrs.tone) + '>', close: '</span>' },
  legacyStyle: { open: (_, mark) => '<span data-legacy-style="' + escapeHtml(JSON.stringify(mark.attrs.values || {})) + '">', close: '</span>' },
};

function imageMarkdown(state, node, assets, caption) {
  const src = assets[node.attrs.src] ?? node.attrs.src;
  if (!src) return;
  const safe = src.replace(/\s/g, value => encodeURIComponent(value)).replace(/[<>]/g, value => encodeURIComponent(value));
  const alternate = state.esc(node.attrs.alt || '');
  if (caption) {
    state.write(`<img src="${escapeHtml(safe)}" alt="${escapeHtml(node.attrs.alt || '')}" data-caption="${escapeHtml(caption)}">`);
  } else state.write(`![${alternate}](<${safe}>)`);
}

function serializeNodeHTML(node, assets) {
  const element = DOMSerializer.fromSchema(node.type.schema).serializeNode(node);
  for (const image of element.querySelectorAll?.('img[src]') ?? []) {
    const src = image.getAttribute('src');
    if (assets[src]) image.setAttribute('src', assets[src]);
  }
  return element.outerHTML;
}

export function toMarkdown(doc, assets = {}, { sourceMode = false } = {}) {
  const nodes = {
    text: base.text, heading: base.heading, blockquote: base.blockquote,
    paragraph(state, node) {
      if (sourceMode && !node.content.size) { state.write('<p></p>'); state.closeBlock(node); }
      else base.paragraph(state, node);
    },
    horizontalRule: base.horizontal_rule, hardBreak: base.hard_break, listItem: base.list_item, taskItem: base.list_item,
    bulletList: (state, node) => state.renderList(node, '  ', () => '- '),
    orderedList(state, node) {
      const number = node.attrs.start ?? 1;
      const width = String(number + node.childCount - 1).length;
      state.renderList(node, ' '.repeat(width + 2), index => `${String(number + index).padStart(width, ' ')}. `);
    },
    taskList: (state, node) => state.renderList(node, '  ', index => node.child(index).attrs.checked ? '- [x] ' : '- [ ] '),
    noteTitle(state, node) {
      const visibleTitle = node.textBetween(0, node.content.size, '', part => part.attrs.title ?? '').trim();
      if (node.attrs.align) {
        state.write(serializeNodeHTML(node, assets));
        state.closeBlock(node);
      } else if (visibleTitle || sourceMode) {
        state.write(visibleTitle ? '# ' : '#');
        if (visibleTitle) state.renderInline(node);
        state.closeBlock(node);
      }
    },
    codeBlock(state, node) {
      const length = (node.textContent.match(/`+/g) ?? []).reduce((max, run) => Math.max(max, run.length + 1), 3);
      const fence = '`'.repeat(length);
      const language = String(node.attrs.language || '').replace(/[`\r\n]/g, '');
      const flags = [
        node.attrs.lineNumbers && 'linenumbers', node.attrs.wrap && 'wrap',
        node.attrs.filename && 'filename=' + JSON.stringify(node.attrs.filename.replace(/[\r\n]/g, '')),
      ].filter(Boolean).join(' ');
      state.write(fence + (flags ? (language || 'text') + ' ' + flags : language) + '\n');
      state.text(node.textContent, false);
      state.write('\n' + fence);
      state.closeBlock(node);
    },
    callout(state, node) {
      state.wrapBlock('> ', null, node, () => {
        const title = String(node.attrs.title || '').replace(/[\r\n]+/g, ' ').trim();
        state.write('[!' + String(node.attrs.kind || 'note').toUpperCase() + ']' + (title ? ' ' + title : '') + '\n');
        state.renderContent(node);
      });
    },
    toggle(state, node) {
      state.write(`<details${node.attrs.collapsed ? '' : ' open'}><summary>${escapeHtml(node.attrs.label || '折叠内容')}</summary>\n<div data-toggle-body="true">\n\n`);
      state.renderContent(node);
      state.write('\n\n</div>\n</details>');
      state.closeBlock(node);
    },
    mathInline(state, node) { const delim = node.attrs.display ? '$$' : '$'; state.write(delim + node.attrs.latex + delim); },
    mathBlock(state, node) { state.write(`$$\n${node.attrs.latex}\n$$`); state.closeBlock(node); },
    imageBlock(state, node) {
      if (node.attrs.align !== 'center' || node.attrs.width || node.textContent) state.write(serializeNodeHTML(node, assets));
      else imageMarkdown(state, node, assets);
      state.closeBlock(node);
    },
    inlineImage(state, node) { imageMarkdown(state, node, assets); },
    legacyAsset(state, node) { state.write(serializeNodeHTML(node, assets)); },
    wikiLink(state, node) { state.write(serializeNodeHTML(node, assets)); },
    columns(state, node) { state.write(serializeNodeHTML(node, assets)); state.closeBlock(node); },
    column(state, node) { state.renderContent(node); },
    dateChip(state, node) {
      state.write(sourceMode ? serializeNodeHTML(node, assets) : node.attrs.date);
    },
    inlineTag(state, node) {
      if (sourceMode) state.write(serializeNodeHTML(node, assets));
      else state.text('#' + node.attrs.name);
    },
    fileCard(state, node) { state.write(serializeNodeHTML(node, assets)); state.closeBlock(node); },
    bookmark(state, node) { state.write(serializeNodeHTML(node, assets)); state.closeBlock(node); },
    table(state, node) {
      let rich = false;
      node.firstChild.forEach(cell => { if (cell.type.name !== 'tableHeader') rich = true; });
      node.descendants(cell => {
        if (cell.attrs.backgroundColor || cell.attrs.colspan > 1 || cell.attrs.rowspan > 1 || cell.attrs.colwidth) rich = true;
      });
      if (rich) { state.write(serializeNodeHTML(node, assets)); state.closeBlock(node); return; }
      const rows = [];
      node.forEach(row => {
        const cells = [];
        row.forEach(cell => {
          const serial = new MarkdownSerializerState(nodes, marks, { tightLists: true });
          serial.renderContent(cell);
          cells.push(serial.out.replace(/(?<!\\)\|/g, '\\|').replace(/\n+/g, '<br>'));
        });
        rows.push(cells);
      });
      if (!rows.length) return;
      const alignment = [];
      node.firstChild.forEach(cell => alignment.push({ left: ':---', center: ':---:', right: '---:' }[cell.attrs.align] || '---'));
      rows.splice(1, 0, alignment);
      for (const row of rows) state.write(`| ${row.join(' | ')} |\n`);
      state.closeBlock(node);
    },
  };
  for (const [name, render] of Object.entries(nodes)) {
    nodes[name] = (state, node, parent, index) => {
      if (node.isBlock && name !== 'noteTitle' && (node.attrs.bg ||
          ((name === 'paragraph' || name === 'heading') && (node.attrs.align || node.attrs.bodySize || node.attrs.nativeIndent)) ||
          ((name === 'bulletList' || name === 'orderedList' || name === 'taskList') && node.attrs.nativeIndent))) {
        state.write(serializeNodeHTML(node, assets)); state.closeBlock(node);
      } else render(state, node, parent, index);
    };
  }
  return new MarkdownSerializer(nodes, marks, { tightLists: true, hardBreakNodeName: 'hardBreak' }).serialize(doc).trimEnd() + '\n';
}

const slideParser = new MarkdownIt({ html: false, linkify: true, highlight: highlightCode });
slideParser.use(markdownItTaskLists).use(mathPlugin);
export function slideHTML(source) {
  return DOMPurify.sanitize(slideParser.render(source), { USE_PROFILES: { html: true, mathMl: true } });
}
