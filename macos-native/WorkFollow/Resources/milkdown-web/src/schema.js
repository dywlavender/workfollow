import { Editor } from '@milkdown/core';
import { headingAttr, headingIdGenerator, headingSchema } from '@milkdown/preset-commonmark';
import { Schema } from '@milkdown/prose/model';
import { bulletList, orderedList, listItem } from '@milkdown/prose/schema-list';
import { $node, $mark } from '@milkdown/utils';

export const uuid = () => crypto.randomUUID().toUpperCase();
export const markNames = ['bold', 'italic', 'underline', 'highlight', 'strikethrough', 'code', 'link',
  'muted', 'caption', 'symbol', 'ink', 'textColor', 'highlightColor'];
const defaults = { id: null, kind: 'paragraph', level: null, checked: null, indentLevel: 0,
  listStart: null, align: null, bodySize: null, checklist: null, emptyRuns: false };
const attrs = Object.fromEntries(Object.entries(defaults).map(([key, value]) => [key, { default: value }]));
const leafMarkdown = {
  parseMarkdown: { match: () => false, runner: () => {} },
  toMarkdown: { match: node => node.isLeaf, runner: (state, node) => state.addNode('text', undefined, node.attrs.text || '') },
};

// DOM 是块属性的无损表示：WebKit 原生编辑触发重解析时，parseDOM 必须能
// 读回全部 attrs（尤其 id/checked/kind），否则列表块会被降维成普通段落。
export const blockDOMAttrNames = ['data-block-id', 'data-kind', 'data-level', 'data-checked',
  'data-indent-level', 'data-list-start', 'data-align', 'data-body-size', 'data-checklist'];

export function blockDOMAttrs(attrs) {
  const data = {};
  const put = (name, value) => { if (value != null) data[name] = String(value); };
  put('data-block-id', attrs.id);
  put('data-kind', attrs.kind);
  put('data-level', attrs.level);
  put('data-checked', attrs.checked);
  put('data-indent-level', attrs.indentLevel);
  put('data-list-start', attrs.listStart);
  put('data-align', attrs.align);
  put('data-body-size', attrs.bodySize);
  if (attrs.checklist != null) data['data-checklist'] = JSON.stringify(attrs.checklist);
  return data;
}

export function applyBlockDOMAttrs(dom, attrs) {
  const data = blockDOMAttrs(attrs);
  for (const name of blockDOMAttrNames) {
    if (data[name] == null) dom.removeAttribute(name); else dom.setAttribute(name, data[name]);
  }
}

export function blockAttrsFromDOM(dom) {
  const d = dom.dataset || {}, attrs = { ...defaults };
  const number = value => value != null && value !== '' ? Number(value) : null;
  if (d.blockId) attrs.id = d.blockId;
  if (d.kind) attrs.kind = d.kind;
  attrs.level = number(d.level);
  attrs.checked = d.checked != null && d.checked !== '' ? d.checked === 'true' : null;
  attrs.indentLevel = number(d.indentLevel) ?? 0;
  attrs.listStart = number(d.listStart);
  if (d.align) attrs.align = d.align;
  if (d.bodySize) attrs.bodySize = d.bodySize;
  if (d.checklist) { try { attrs.checklist = JSON.parse(d.checklist); } catch (_) {} }
  return attrs;
}

const blockContent = dom => dom.querySelector(':scope > .wf-block-content') || dom;
const rowRule = { tag: '[data-wf-block]', getAttrs: blockAttrsFromDOM, contentElement: blockContent };
const heading = headingSchema.extendSchema(original => ctx => {
  const spec = original(ctx);
  return {
    ...spec,
    attrs: { ...attrs, ...spec.attrs, id: attrs.id, kind: { default: 'heading' } },
    parseDOM: [
      { ...rowRule, tag: '[data-wf-block][data-kind=heading]', priority: 60 },
      ...spec.parseDOM.map(rule => ({
        ...rule,
        getAttrs: dom => ({ ...blockAttrsFromDOM(dom), kind: 'heading', level: rule.getAttrs(dom).level }),
      })),
    ],
    toDOM: node => {
      const [tag, properties] = spec.toDOM(node);
      return [tag, { ...properties, ...blockDOMAttrs(node.attrs) }, 0];
    },
  };
});
const blockMarkdown = {
  parseMarkdown: {
    match: node => ['paragraph', 'blockquote', 'thematicBreak'].includes(node.type),
    runner: (state, node, type) => {
      state.openNode(type, { id: uuid(), kind: ({ blockquote: 'quote', thematicBreak: 'divider' })[node.type] || 'paragraph' });
      if (node.children) state.next(node.children);
      else if (node.value) state.addText(node.value);
      state.closeNode();
    },
  },
  toMarkdown: { match: node => node.type.name === 'wf_block', runner: (state, node) => { state.openNode('paragraph'); state.next(node.content); state.closeNode(); } },
};
const listMarkdown = (name, ordered) => ({
  parseMarkdown: {
    match: node => node.type === 'list' && !!node.ordered === ordered,
    runner: (state, node, type) => {
      state.openNode(type, ordered ? { order: node.start || 1 } : undefined);
      state.next(node.children);
      state.closeNode();
    },
  },
  toMarkdown: {
    match: node => node.type.name === name,
    runner: (state, node) => {
      state.openNode('list', undefined, { ordered, ...(ordered ? { start: node.attrs.order } : {}) });
      state.next(node.content);
      state.closeNode();
    },
  },
});

export const nodeSpecs = {
  doc: {
    content: 'block+',
    parseMarkdown: { match: node => node.type === 'root', runner: (state, node, type) => state.injectRoot(node, type) },
    toMarkdown: { match: node => node.type.name === 'doc', runner: (state, node) => { state.openNode('root'); state.next(node.content); } },
  },
  text: {
    group: 'inline',
    parseMarkdown: { match: node => node.type === 'text', runner: (state, node) => state.addText(node.value || '') },
    toMarkdown: { match: node => node.isText, runner: (state, node) => state.addNode('text', undefined, node.text) },
  },
  wf_block: {
    content: 'inline*', group: 'block', attrs, defining: true,
    parseDOM: [rowRule, { tag: 'p' }],
    toDOM: node => ['div', { 'data-wf-block': '', ...blockDOMAttrs(node.attrs) }, 0],
    ...blockMarkdown,
  },
  code_block: {
    // The persisted document still gives each line its own ID. Keep its
    // inline runs intact while the editor treats the line as a code node.
    content: 'inline*', group: 'block', attrs, code: true, defining: true,
    parseDOM: [
      { ...rowRule, tag: '[data-wf-block][data-kind=code]', priority: 60, preserveWhitespace: 'full' },
      { tag: 'pre', getAttrs: () => ({ kind: 'code' }), preserveWhitespace: 'full' },
    ],
    toDOM: node => ['pre', { 'data-wf-block': '', ...blockDOMAttrs(node.attrs) }, ['code', 0]],
    parseMarkdown: {
      match: node => node.type === 'code',
      runner: (state, node, type) => {
        for (const line of (node.value || '').split('\n')) {
          state.openNode(type, { id: uuid(), kind: 'code' });
          if (line) state.addText(line);
          state.closeNode();
        }
      },
    },
    toMarkdown: {
      match: node => node.type.name === 'code_block',
      runner: (state, node) => state.addNode('code', undefined, node.textContent),
    },
  },
  bullet_list: {
    ...bulletList, group: 'block', content: 'list_item+',
    toDOM: () => ['ul', { class: 'wf-list' }, 0],
    ...listMarkdown('bullet_list', false),
  },
  ordered_list: {
    ...orderedList, group: 'block', content: 'list_item+',
    toDOM: node => ['ol', { class: 'wf-list', start: node.attrs.order }, 0],
    ...listMarkdown('ordered_list', true),
  },
  list_item: {
    ...listItem, content: 'wf_block (bullet_list | ordered_list)*',
    parseMarkdown: {
      match: node => node.type === 'listItem',
      runner: (state, node, type) => {
        state.openNode(type);
        state.next(node.children);
        state.closeNode();
      },
    },
    toMarkdown: {
      match: node => node.type.name === 'list_item',
      runner: (state, node) => {
        const { kind, checked } = node.firstChild.attrs;
        state.openNode('listItem', undefined, kind === 'checklist' ? { checked: !!checked } : undefined);
        state.next(node.content);
        state.closeNode();
      },
    },
  },
  wf_embed: {
    inline: true, group: 'inline', atom: true, draggable: true,
    attrs: { embed: {}, text: { default: '\uFFFC' } },
    leafText: node => node.attrs.text,
    toDOM: node => ['span', { 'data-wf-embed': node.attrs.embed.type }, node.attrs.embed.name || node.attrs.embed.latex || '附件'],
    ...leafMarkdown,
  },
  wf_empty: {
    inline: true, group: 'inline', atom: true, selectable: false,
    attrs: { run: {} }, leafText: () => '',
    toDOM: () => ['span', { class: 'wf-empty-run', 'aria-hidden': 'true' }, '\u200b'],
    ...leafMarkdown,
  },
};

function markDOM(type, value) {
  const tags = { bold: 'strong', italic: 'em', underline: 'u', highlight: 'mark', strikethrough: 's', code: 'code', link: 'a' };
  const properties = { 'data-wf-mark': type };
  if (value != null) properties['data-wf-value'] = value;
  if (type === 'link') properties.href = value || '';
  if (type === 'textColor') properties.style = `color:${value}`;
  if (type === 'highlightColor') properties.style = `background-color:${value}`;
  if (type === 'muted' || type === 'caption') properties.class = `wf-${type}`;
  if (type === 'ink') {
    properties.class = `wf-ink-${value?.split(':')[0]}`;
    if (value?.startsWith('argb:')) {
      const number = Number(value.slice(5)) >>> 0;
      properties.style = `color:rgba(${(number >>> 16) & 255},${(number >>> 8) & 255},${number & 255},${(number >>> 24) / 255})`;
    }
  }
  return [tags[type] || 'span', properties, 0];
}

export const markSpecs = Object.fromEntries(markNames.map(type => [type, {
  attrs: { value: { default: null } }, inclusive: type !== 'link',
  toDOM: mark => markDOM(type, mark.attrs.value),
  parseDOM: [{
    tag: `[data-wf-mark="${type}"]`,
    getAttrs: dom => ({ value: dom.dataset.wfValue ?? (type === 'link' ? dom.getAttribute('href') : null) }),
  }],
  parseMarkdown: { match: () => false, runner: () => {} },
  toMarkdown: { match: mark => mark.type.name === type, runner: (state, mark, node) => state.next(node) },
}]));
// Native run boundaries survive a no-op round trip even when adjacent runs have identical styles.
markSpecs.wf_run = { attrs: { key: {} }, inclusive: true, toDOM: () => ['span', 0],
  parseMarkdown: { match: () => false, runner: () => {} },
  toMarkdown: { match: mark => mark.type.name === 'wf_run', runner: (state, mark, node) => state.next(node) } };

export const schemaPlugins = () => [
  ...Object.entries(nodeSpecs).map(([name, spec]) => $node(name, () => spec)),
  headingAttr, headingIdGenerator, ...heading,
  ...Object.entries(markSpecs).map(([name, spec]) => $mark(name, () => spec)),
];
export function createSchema() {
  const { ctx } = Editor.make();
  ctx.inject(headingAttr.key).inject(headingIdGenerator.key).inject(heading.key);
  return new Schema({ nodes: { ...nodeSpecs, heading: ctx.get(heading.key)(ctx) }, marks: markSpecs });
}

export const isList = attrs => ['bullet', 'ordered', 'checklist'].includes(attrs.kind);
export function blockType(schema, kind) {
  if (kind === 'heading') return schema.nodes.heading;
  if (kind === 'code') return schema.nodes.code_block;
  return schema.nodes.wf_block;
}

// Project the flat stored rows into standard lists. Keep their original
// indentation on the text blocks so older standalone/skipped levels round-trip.
export function documentFromRows(schema, rows) {
  const output = [], stack = [];
  for (const row of rows) {
    if (!isList(row.attrs)) {
      output.push(row);
      stack.length = 0;
      continue;
    }
    const { kind, indentLevel, listStart } = row.attrs;
    while (stack.length && stack.at(-1).level > indentLevel) stack.pop();
    if (stack.at(-1)?.level !== indentLevel) {
      const target = stack.at(-1)?.item || output;
      stack.push({ level: indentLevel, target, list: null, item: null });
    }
    const frame = stack.at(-1), ordered = kind === 'ordered';
    if (!frame.list || frame.list.ordered !== ordered || (ordered && listStart != null)) {
      frame.list = { ordered, start: listStart ?? 1, items: [] };
      frame.target.push(frame.list);
    }
    frame.item = [row];
    frame.list.items.push(frame.item);
  }
  const build = node => {
    if (!node.items) return node;
    const type = node.ordered ? schema.nodes.ordered_list : schema.nodes.bullet_list;
    const items = node.items.map(children => schema.nodes.list_item.create(null, children.map(build)));
    return type.create(node.ordered ? { order: node.start } : null, items);
  };
  return schema.nodes.doc.create(null, output.length ? output.map(build) : [schema.nodes.wf_block.create({ id: uuid() })]);
}

const rowsCache = new WeakMap();
export function documentRows(doc) {
  let rows = rowsCache.get(doc);
  if (rows) return rows;
  rows = [];
  doc.descendants((node, pos) => {
    if (!node.isTextblock) return true;
    rows.push({ node, pos });
    return false;
  });
  rowsCache.set(doc, rows);
  return rows;
}

export function shiftedBlocks(blocks, selected, delta) {
  const affected = new Set(selected);
  for (const index of selected) {
    if (!isList(blocks[index])) continue;
    for (let child = index + 1; child < blocks.length && isList(blocks[child]) && blocks[child].indentLevel > blocks[index].indentLevel; child++) affected.add(child);
  }
  if (!affected.size) return blocks;
  const levels = [...affected].map(index => blocks[index].indentLevel || 0);
  const change = delta > 0 ? Math.min(delta, 8 - Math.max(...levels)) : Math.max(delta, -Math.min(...levels));
  return blocks.map((block, index) => affected.has(index) ? { ...block, indentLevel: (block.indentLevel || 0) + change } : block);
}

export function listNumbers(blocks) {
  const levels = [];
  return blocks.map(attrs => {
    if (!isList(attrs)) { levels.length = 0; return null; }
    const depth = attrs.indentLevel || 0, previous = levels[depth];
    levels.length = depth + 1;
    const number = attrs.kind === 'ordered' ? attrs.listStart ?? (previous?.kind === 'ordered' ? previous.number + 1 : 1) : null;
    levels[depth] = { kind: attrs.kind, number }; return number;
  });
}

export function fromNative(schema, wire, { newIDs = false } = {}) {
  const blocks = wire.blocks?.length ? wire.blocks : [{ id: uuid(), kind: 'paragraph', runs: [] }];
  return documentFromRows(schema, blocks.map(block => {
    const id = newIDs ? uuid() : block.id || uuid();
    const content = [];
    for (const [index, run] of (block.runs || []).entries()) {
      const marks = (run.marks || []).filter(mark => schema.marks[mark.type]).map(mark => schema.marks[mark.type].create({ value: mark.value ?? null }));
      marks.push(schema.marks.wf_run.create({ key: `${id}:${index}` }));
      if (run.embed) content.push(schema.nodes.wf_embed.create({ embed: run.embed, text: run.text }, null, marks));
      else if (run.text) content.push(schema.text(run.text, marks));
      else content.push(schema.nodes.wf_empty.create({ run }, null, marks));
    }
    const blockAttrs = Object.fromEntries(Object.keys(defaults).map(key => [key, block[key] ?? defaults[key]]));
    blockAttrs.id = id; blockAttrs.emptyRuns = (block.runs || []).length === 0;
    return blockType(schema, blockAttrs.kind).create(blockAttrs, content);
  }));
}

/// 按块序列化：`id` 是块的稳定身份（appendTransaction 过滤器保证提交时唯一），
/// 增量提交靠它对比变化块、原生靠它按 order 重组。
/// ProseMirror 节点不可变、事务后结构共享，未改动的块仍是同一个节点对象；
/// 按节点缓存序列化结果，typing 时只有受影响块重新序列化与 stringify。
const blockCache = new WeakMap();
const plainCache = new WeakMap();
const wireCache = new WeakMap();
// 测试探针：统计实际发生的块序列化次数，断言增量路径只触碰变化块。
let serializeCount = 0;
export function getSerializeCount() { return serializeCount; }

function serializeBlock(block) {
  serializeCount += 1;
  const runs = []; let previousKey;
  block.forEach(node => {
    if (node.type.name === 'wf_empty') { runs.push(structuredClone(node.attrs.run)); previousKey = undefined; return; }
    const marks = node.marks.filter(mark => mark.type.name !== 'wf_run').map(mark => ({ type: mark.type.name, ...(mark.attrs.value == null ? {} : { value: mark.attrs.value }) }))
      .sort((a, b) => (a.type + (a.value || '')).localeCompare(b.type + (b.value || ''), 'en'));
    const key = node.marks.find(mark => mark.type.name === 'wf_run')?.attrs.key;
    const run = { text: node.isText ? node.text : node.attrs.text, marks };
    if (node.type.name === 'wf_embed') run.embed = structuredClone(node.attrs.embed);
    const last = runs.at(-1);
    if (last && !last.embed && !run.embed && previousKey === key && JSON.stringify(last.marks) === JSON.stringify(marks)) last.text += run.text;
    else runs.push(run);
    previousKey = key;
  });
  const attrs = Object.fromEntries(Object.entries(block.attrs).filter(([key, value]) => key !== 'emptyRuns' && value != null));
  return { id: block.attrs.id, wire: { ...attrs, runs } };
}

function cachedBlock(block) {
  let part = blockCache.get(block);
  if (!part) { part = serializeBlock(block); blockCache.set(block, part); }
  return part;
}

export function toNativeBlocks(doc) {
  return documentRows(doc).map(({ node }) => cachedBlock(node));
}

export function wireKey(wire) {
  let key = wireCache.get(wire);
  if (key === undefined) { key = JSON.stringify(wire); wireCache.set(wire, key); }
  return key;
}

export function blockPlainText(block) {
  let text = plainCache.get(block);
  if (text === undefined) {
    text = cachedBlock(block).wire.runs.map(run => run.text ?? '').join('');
    plainCache.set(block, text);
  }
  return text;
}

export function toNative(doc) {
  return { blocks: toNativeBlocks(doc).map(part => part.wire) };
}

export function plainText(doc) {
  return documentRows(doc).map(({ node }) => blockPlainText(node)).join('\n');
}

export function selectionDocument(state) {
  const { from, to } = state.selection;
  const content = state.doc.cut(from, to);
  return toNative(content);
}

export function plainOffset(doc, position) {
  let offset = 0;
  for (const { node: block, pos: start } of documentRows(doc)) {
    const end = start + block.nodeSize;
    if (position <= end - 1) return offset + block.textBetween(0, Math.max(0, Math.min(block.content.size, position - start - 1)), '', leaf => leaf.type.name === 'wf_embed' ? leaf.attrs.text : '').length;
    offset += blockPlainText(block).length + 1;
  }
  return Math.max(0, offset - 1);
}

export function positionForPlainOffset(doc, offset) {
  let remaining = Math.max(0, offset);
  const rows = documentRows(doc);
  for (const [index, { node: block, pos: start }] of rows.entries()) {
    let position = start + 1;
    for (const child of block.content.content) {
      const length = child.isText ? child.text.length : child.type.name === 'wf_embed' ? child.attrs.text.length : 0;
      if (length && remaining <= length) return position + (child.isText ? remaining : remaining > 0 ? 1 : 0);
      remaining -= length; position += child.nodeSize;
    }
    if (remaining === 0 || index === rows.length - 1) return start + 1 + block.content.size;
    remaining -= 1;
  }
  return 1;
}
