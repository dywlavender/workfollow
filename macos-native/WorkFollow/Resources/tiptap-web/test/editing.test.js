import test from 'node:test';
import assert from 'node:assert/strict';
import { Schema } from '@tiptap/pm/model';
import { EditorState, TextSelection } from '@tiptap/pm/state';
import { history, undo } from '@tiptap/pm/history';
import { adjustBlockIndent, clearFormatting, convertBlock, currentBlock, currentParagraphStyle, editorIndent, findMatches, indentableBackspaceOrEnter, indentCode, listItemMarkerAttrs, moveParagraph, noteRuleEnter, pasteMatchingStyle, serializeClipboardText, setParagraphStyle, tsvToMarkdownTable } from '../src/editing.js';
import { tones } from '../src/colors.js';
import { applyBlockBatch, moveSelectedBlocks, multiBlockPlugin, selectBlocks } from '../src/multi-select.js';
import { reattachSourceMetadata } from '../src/source-mode.js';

const attrs = { id: { default: null }, bg: { default: null } };
const listAttrs = { ...attrs, nativeIndent: { default: null } };
const textBlockAttrs = { ...attrs, nativeIndent: { default: null }, align: { default: null } };
const schema = new Schema({
  nodes: {
    doc: { content: 'noteTitle block+' }, noteTitle: { content: 'inline*', attrs },
    paragraph: { content: 'inline*', group: 'block', attrs: textBlockAttrs }, heading: { content: 'inline*', group: 'block', attrs: { ...textBlockAttrs, level: { default: 1 } } },
    bulletList: { content: 'listItem+', group: 'block', attrs: listAttrs }, listItem: { content: 'paragraph block*' },
    orderedList: { content: 'listItem+', group: 'block', attrs: listAttrs },
    taskList: { content: 'taskItem+', group: 'block', attrs: listAttrs },
    taskItem: { content: 'paragraph block*', attrs: { checked: { default: false } } },
    codeBlock: { content: 'text*', group: 'block', code: true, marks: '', attrs },
    callout: { content: 'block+', group: 'block', attrs: { ...attrs, kind: { default: 'note' } } },
    toggle: { content: 'block+', group: 'block', attrs },
    columns: { content: 'column column', group: 'block', attrs },
    column: { content: 'block+' },
    wikiLink: { inline: true, group: 'inline', atom: true, attrs: { href: { default: '' } } },
    text: { group: 'inline' },
  },
  marks: {
    bold: {},
    textStyle: { attrs: { tone: { default: null }, color: { default: null } } },
  },
});
function block(type, text, id) {
  return schema.node(type, { id }, text ? schema.text(text) : null);
}
const paragraph = (text, id) => block('paragraph', text, id);
const title = block('noteTitle', '笔记');
const body = (...nodes) => schema.node('doc', null, [title, ...nodes]);

function viewOf(doc, from, to = from, plugins = []) {
  return {
    editable: true,
    state: EditorState.create({ schema, doc, selection: TextSelection.create(doc, from, to), plugins: [history(), ...plugins] }),
    dispatch(tr) { this.state = this.state.apply(tr); },
    focus() {},
  };
}
const children = node => Array.from({ length: node.childCount }, (_, index) => node.child(index));

test('block and list moves preserve the title, ids, and selected characters', () => {
  const first = paragraph('第一块', 'first'), second = paragraph('第二块内容', 'second');
  const view = viewOf(body(first, second), title.nodeSize + first.nodeSize + 2, title.nodeSize + first.nodeSize + 4);
  assert.equal(moveParagraph(view, -1), true);
  assert.deepEqual(children(view.state.doc).map(node => node.attrs.id), [null, 'second', 'first']);
  assert.equal(view.state.doc.textBetween(view.state.selection.from, view.state.selection.to), '二块');
  assert.equal(moveParagraph(view, -1), false);
  const list = schema.node('bulletList', null, [first, second].map(node => schema.node('listItem', null, node)));
  const listView = viewOf(body(list), title.nodeSize + 3);
  assert.equal(moveParagraph(listView, 1), true);
  assert.deepEqual(children(listView.state.doc.lastChild).map(item => item.firstChild.attrs.id), ['second', 'first']);
});

test('moving nonadjacent blocks keeps their relative order and undoes them together', () => {
  const first = paragraph('甲', 'first'), second = paragraph('乙', 'second'), third = paragraph('丙', 'third');
  const doc = body(first, second, third);
  const view = viewOf(doc, title.nodeSize + 1, title.nodeSize + 1, [multiBlockPlugin]);
  const positions = [title.nodeSize, title.nodeSize + first.nodeSize, title.nodeSize + first.nodeSize + second.nodeSize];
  selectBlocks(view, new Set([positions[0], positions[2]]));
  assert.equal(moveSelectedBlocks(view, doc.content.size, doc), true);
  assert.deepEqual(children(view.state.doc).slice(1).map(node => node.attrs.id), ['second', 'first', 'third']);
  assert.equal(undo(view.state, tr => view.dispatch(tr)), true);
  assert.ok(view.state.doc.eq(doc));
  selectBlocks(view, new Set(positions));
  assert.equal(applyBlockBatch(view, 'delete'), true);
  assert.equal(view.state.doc.childCount, 2);
  assert.equal(view.state.doc.lastChild.textContent, '');
  assert.equal(undo(view.state, tr => view.dispatch(tr)), true);
  assert.ok(view.state.doc.eq(doc));
});

test('plain paste keeps marks and does not interpret Markdown', () => {
  const p = schema.node('paragraph', null, schema.text('原文', [schema.marks.bold.create()]));
  const view = viewOf(body(p), title.nodeSize + 2);
  pasteMatchingStyle(view, '**内容**\r\n下一行');
  assert.equal(view.state.doc.child(1).textContent, '原**内容**');
  assert.equal(view.state.doc.child(2).textContent, '下一行文');
  assert.equal(view.state.doc.child(1).firstChild.marks[0].type.name, 'bold');
  assert.equal(undo(view.state, tr => view.dispatch(tr)), true);
  assert.equal(view.state.doc.lastChild.textContent, '原文');
});

test('search respects punctuation, case and atom offsets', () => {
  const p = schema.node('paragraph', null, [schema.text('Alpha. '), schema.node('wikiLink'), schema.text(' alpha.')]);
  const doc = body(p);
  const matches = findMatches(doc, 'alpha.', false);
  assert.equal(matches.length, 2);
  assert.deepEqual(matches.map(({ from, to }) => doc.textBetween(from, to)), ['Alpha.', 'alpha.']);
  assert.equal(findMatches(doc, 'alpha.', true).length, 1);
  assert.equal(findMatches(doc, 'Alpha?', false).length, 0);
});

test('block conversion keeps nested text and survives undo', () => {
  const nested = schema.node('callout', { id: 'box', bg: 'blue' }, [paragraph('甲'), paragraph('乙')]);
  const view = viewOf(body(nested), title.nodeSize + 2);
  assert.equal(convertBlock(view, currentBlock(view), 'taskList'), true);
  assert.equal(view.state.doc.lastChild.attrs.bg, 'blue');
  assert.deepEqual(children(view.state.doc.lastChild).map(item => item.textContent), ['甲', '乙']);
  undo(view.state, tr => view.dispatch(tr));
  assert.ok(view.state.doc.lastChild.eq(nested));
});

test('paragraph styles keep the enclosing column, card and adjacent list item', () => {
  const list = schema.node('bulletList', null, ['甲', '乙'].map(text => schema.node('listItem', null, paragraph(text))));
  const card = schema.node('callout', { id: 'card' }, [list, paragraph('丙', 'third')]);
  const column = child => schema.node('column', null, child);
  const columns = schema.node('columns', { id: 'cols' }, [column(card), column(paragraph('右栏'))]);
  const doc = body(columns);
  let start;
  doc.descendants((node, pos) => { if (node.isTextblock && node.textContent === '乙') start = pos + 1; });
  const view = viewOf(doc, start);
  assert.equal(currentParagraphStyle(view.state.selection).format, 'bulletList');
  assert.equal(setParagraphStyle(view, 'h2'), true);
  const result = view.state.doc.lastChild.firstChild.firstChild;
  assert.equal(result.attrs.id, 'card');
  assert.equal(result.child(0).firstChild.textContent, '甲');
  assert.equal(result.child(1).type.name, 'heading');
  assert.equal(result.child(1).attrs.level, 2);
  assert.equal(result.child(1).textContent, '乙');
  assert.equal(result.child(2).textContent, '丙');
  assert.equal(view.state.doc.lastChild.lastChild.textContent, '右栏');
  assert.equal(undo(view.state, tr => view.dispatch(tr)), true);
  assert.ok(view.state.doc.eq(doc));
});

test('clear formatting resets selected text and block styles in a single undo', () => {
  const heading = schema.node('heading', { id: 'head', bg: 'teal', align: 'center', nativeIndent: 2, level: 2 },
    schema.text('标题', [schema.marks.bold.create()]));
  const unselected = schema.node('paragraph', { bg: 'red' }, schema.text('其他'));
  const doc = body(schema.node('toggle', { id: 'toggle' }, [heading, unselected]));
  const start = title.nodeSize + 2;
  const view = viewOf(doc, start, start + heading.content.size);
  assert.equal(clearFormatting(view), true);
  const container = view.state.doc.lastChild;
  assert.equal(container.attrs.id, 'toggle');
  assert.equal(container.firstChild.type.name, 'paragraph');
  assert.deepEqual({ ...container.firstChild.attrs }, { id: 'head', bg: null, nativeIndent: null, align: null });
  assert.equal(container.firstChild.firstChild.marks.length, 0);
  assert.ok(container.lastChild.eq(unselected));
  assert.equal(undo(view.state, tr => view.dispatch(tr)), true);
  assert.ok(view.state.doc.eq(doc));
});

test('converting to a list removes paragraph indentation and code Tab keeps multiline indentation local', () => {
  const indented = schema.node('paragraph', { nativeIndent: 3 }, schema.text('甲'));
  const view = viewOf(body(indented), title.nodeSize + 1);
  assert.equal(setParagraphStyle(view, 'taskList'), true);
  assert.equal(view.state.doc.lastChild.firstChild.firstChild.attrs.nativeIndent, null);
  const code = block('codeBlock', '甲\n乙\n丙');
  const codeView = viewOf(body(code), title.nodeSize + 1, title.nodeSize + 4);
  assert.equal(indentCode(codeView, 1), true);
  assert.equal(codeView.state.doc.lastChild.textContent, '  甲\n  乙\n丙');
  assert.equal(indentCode(codeView, -1), true);
  assert.equal(codeView.state.doc.lastChild.textContent, code.textContent);
});

test('edited source keeps matched block identities after insertion', () => {
  const old = body(paragraph('甲', 'a'), paragraph('乙', 'b'));
  const next = body(paragraph('新'), paragraph('甲'), paragraph('乙'));
  assert.deepEqual(children(reattachSourceMetadata(old, next)).map(node => node.attrs.id), [null, null, 'a', 'b']);
});

test('each list conversion keeps the block link target and background through serialization', () => {
  for (const format of ['bulletList', 'orderedList', 'taskList']) {
    const source = schema.node('paragraph', { id: 'block', bg: 'blue' }, schema.text('验收记录'));
    const view = viewOf(body(source), title.nodeSize + 2);
    assert.equal(convertBlock(view, currentBlock(view), format), true);
    const restored = schema.nodeFromJSON(view.state.doc.toJSON());
    restored.check();
    assert.equal(restored.lastChild.type.name, format);
    assert.deepEqual({ ...restored.lastChild.attrs }, { id: 'block', bg: 'blue', nativeIndent: null });
  }
});

test('Return converts bare and quoted alert markers into editable cards', () => {
  for (const [marker, kind] of [['[!NOTE]', 'note'], ['> [!tip]', 'tip']]) {
    const doc = body(paragraph(marker));
    const view = viewOf(doc, title.nodeSize + 1 + marker.length);
    assert.equal(noteRuleEnter(view), true);
    const card = view.state.doc.lastChild;
    assert.equal(card.type.name, 'callout');
    assert.equal(card.attrs.kind, kind);
    assert.equal(card.textContent, '');
    assert.equal(view.state.selection.$from.parent, card.firstChild);
    assert.equal(undo(view.state, tr => view.dispatch(tr)), true);
    assert.ok(view.state.doc.eq(doc));
  }
  const marker = '[!WARNING]';
  const code = viewOf(body(block('codeBlock', marker)), title.nodeSize + 1 + marker.length);
  assert.equal(noteRuleEnter(code), false);
  const list = schema.node('bulletList', null, schema.node('listItem', null, paragraph(marker)));
  const listView = viewOf(body(list), title.nodeSize + 3 + marker.length);
  assert.equal(noteRuleEnter(listView), false);
});

test('block indent adjusts paragraphs across selection, clamps range, and outdents on Backspace/Enter', () => {
  const first = paragraph('第一段', 'p1'), second = paragraph('第二段', 'p2');
  const view = viewOf(body(first, second), title.nodeSize + 2, title.nodeSize + first.nodeSize + 3);
  assert.equal(adjustBlockIndent(view, 1), true);
  assert.deepEqual([view.state.doc.child(1).attrs.nativeIndent, view.state.doc.child(2).attrs.nativeIndent], [1, 1]);
  assert.equal(adjustBlockIndent(view, -1), true);
  assert.deepEqual([view.state.doc.child(1).attrs.nativeIndent, view.state.doc.child(2).attrs.nativeIndent], [null, null]);

  const indented = schema.node('paragraph', { id: 'p3', nativeIndent: 2 }, schema.text('缩进段落'));
  const atStart = viewOf(body(indented), title.nodeSize + 1);
  let prevented = false;
  assert.equal(indentableBackspaceOrEnter(atStart, { key: 'Backspace', preventDefault() { prevented = true; } }), true);
  assert.equal(prevented, true);
  assert.equal(atStart.state.doc.child(1).attrs.nativeIndent, 1);

  const emptyIndented = schema.node('paragraph', { id: 'p4', nativeIndent: 1 });
  const onEmpty = viewOf(body(emptyIndented), title.nodeSize + 1);
  prevented = false;
  assert.equal(indentableBackspaceOrEnter(onEmpty, { key: 'Enter', preventDefault() { prevented = true; } }), true);
  assert.equal(prevented, true);
  assert.equal(onEmpty.state.doc.child(1).attrs.nativeIndent, null);
});

test('list indent shifts whole list on first item, nests second item, and outdents cleanly', () => {
  for (const listType of ['orderedList', 'bulletList']) {
    const first = schema.node('listItem', null, paragraph('第一条'));
    const second = schema.node('listItem', null, paragraph('第二条'));
    const list = schema.node(listType, null, [first, second]);
    const view = viewOf(body(list), title.nodeSize + 3);
    assert.equal(editorIndent(view, 1), true);
    assert.equal(view.state.doc.child(1).type.name, listType);
    assert.equal(view.state.doc.child(1).attrs.nativeIndent, 1);

    // Second item still nests into a sub-list via sinkListItem.
    const secondPos = title.nodeSize + 1 + first.nodeSize + 2;
    view.state = view.state.apply(view.state.tr.setSelection(TextSelection.create(view.state.doc, secondPos)));
    assert.equal(editorIndent(view, 1), true);
    assert.equal(view.state.doc.child(1).childCount, 1);
    assert.equal(view.state.doc.child(1).child(0).lastChild.type.name, listType);

    // Outdenting nested item un-nests it first without losing outer list indent.
    assert.equal(editorIndent(view, -1), true);
    assert.equal(view.state.doc.child(1).childCount, 2);
    assert.equal(view.state.doc.child(1).attrs.nativeIndent, 1);

    // Outdenting top-level item reduces outer list indent before lifting out of the list.
    assert.equal(editorIndent(view, -1), true);
    assert.equal(view.state.doc.child(1).type.name, listType);
    assert.equal(view.state.doc.child(1).attrs.nativeIndent, null);

    // Backspace at start of indented first item outdents the list first.
    view.state = view.state.apply(view.state.tr.setSelection(TextSelection.create(view.state.doc, title.nodeSize + 3)));
    assert.equal(editorIndent(view, 1), true);
    let prevented = false;
    assert.equal(indentableBackspaceOrEnter(view, { key: 'Backspace', preventDefault() { prevented = true; } }), true);
    assert.equal(prevented, true);
    assert.equal(view.state.doc.child(1).type.name, listType);
    assert.equal(view.state.doc.child(1).attrs.nativeIndent, null);
  }
});

test('clipboard text serializer avoids extra blank lines and formats list prefixes cleanly', () => {
  const intro = paragraph('背景说明');
  const subList = schema.node('bulletList', null, [
    schema.node('listItem', null, paragraph('子项一')),
    schema.node('listItem', null, paragraph('子项二')),
  ]);
  const ordered = schema.node('orderedList', null, [
    schema.node('listItem', null, [paragraph('第一项'), subList]),
    schema.node('listItem', null, paragraph('第二项')),
    schema.node('listItem', null, paragraph('第三项')),
  ]);
  const tasks = schema.node('taskList', null, [
    schema.node('taskItem', { checked: false }, paragraph('待处理')),
    schema.node('taskItem', { checked: true }, paragraph('已完成')),
  ]);
  const empty = paragraph('');
  const outro = paragraph('收尾总结');
  const doc = body(intro, ordered, tasks, empty, outro);

  // 1. Multi-block selection spanning paragraph, nested lists, tasks, intentional blank line, and trailing paragraph.
  const fullView = viewOf(doc, title.nodeSize + 1, doc.content.size - 1);
  assert.equal(
    serializeClipboardText(fullView.state.selection.content(), fullView),
    [
      '背景说明',
      '1. 第一项',
      '  - 子项一',
      '  - 子项二',
      '2. 第二项',
      '3. 第三项',
      '- [ ] 待处理',
      '- [x] 已完成',
      '',
      '收尾总结',
    ].join('\n'),
  );

  // 2. Partial ordered list selection (items 2..3) keeps real numbering 2. / 3.
  let pos2, pos3End;
  doc.descendants((node, pos) => {
    if (node.isTextblock && node.textContent === '第二项') pos2 = pos + 1;
    if (node.isTextblock && node.textContent === '第三项') pos3End = pos + 1 + node.content.size;
  });
  const partialListView = viewOf(doc, pos2, pos3End);
  assert.equal(
    serializeClipboardText(partialListView.state.selection.content(), partialListView),
    '2. 第二项\n3. 第三项',
  );

  // 3. Single-item inline selection does not prepend a list marker.
  const inlineView = viewOf(doc, pos2, pos2 + 2);
  assert.equal(
    serializeClipboardText(inlineView.state.selection.content(), inlineView),
    '第二',
  );
});

test('list item markers match uniform line color and bold without affecting partial styles or nested items', () => {
  const bold = schema.marks.bold.create();
  const redTone = schema.marks.textStyle.create({ tone: 'red' });
  const customHex = schema.marks.textStyle.create({ color: '#0b7bff' });

  const item = (...nodes) => schema.node('listItem', null, schema.node('paragraph', null, nodes));

  // Full line theme color + bold (trailing unstyled space ignored).
  const toneBold = item(schema.text('整行红字加粗', [redTone, bold]), schema.text('  '));
  assert.deepEqual(listItemMarkerAttrs(toneBold, tones), {
    'data-marker-tone': 'red',
    'data-marker-bold': 'true',
  });

  // Full line custom hex color without bold.
  const hexOnly = item(schema.text('整行自定义蓝', [customHex]));
  assert.deepEqual(listItemMarkerAttrs(hexOnly, tones), {
    'data-marker-color': 'true',
    style: '--marker-color:#0b7bff',
  });

  // Full line bold only.
  const boldOnly = item(schema.text('整行加粗', [bold]));
  assert.deepEqual(listItemMarkerAttrs(boldOnly, tones), {
    'data-marker-bold': 'true',
  });

  // Partial color keeps default marker color, but full bold still bolds the marker.
  const partialColorFullBold = item(
    schema.text('前半段', [bold]),
    schema.text('重点', [bold, redTone]),
  );
  assert.deepEqual(listItemMarkerAttrs(partialColorFullBold, tones), {
    'data-marker-bold': 'true',
  });

  // Partial color and partial bold leave marker completely default.
  const mixed = item(schema.text('普通'), schema.text('红色重点', [redTone, bold]));
  assert.equal(listItemMarkerAttrs(mixed, tones), null);

  // Task items are excluded.
  const task = schema.node('taskItem', { checked: false }, schema.node('paragraph', null, [schema.text('红字任务', [redTone, bold])]));
  assert.equal(listItemMarkerAttrs(task, tones), null);
});

test('tsvToMarkdownTable converts spreadsheet TSV cleanly and ignores non-tabular text', () => {
  assert.equal(
    tsvToMarkdownTable('模块\t负责人\t进度\n缓存\t张三\t100%\n双链 | 预览\t李四\t进行中'),
    '| 模块 | 负责人 | 进度 |\n| --- | --- | --- |\n| 缓存 | 张三 | 100% |\n| 双链 \\| 预览 | 李四 | 进行中 |',
  );
  // Pads shorter trailing rows cleanly.
  assert.equal(
    tsvToMarkdownTable('A\tB\tC\n1\t2'),
    '| A | B | C |\n| --- | --- | --- |\n| 1 | 2 |  |',
  );
  // Single line or non-tabular prose returns null.
  assert.equal(tsvToMarkdownTable('只有一行\t带制表符'), null);
  assert.equal(tsvToMarkdownTable('普通段落第一行\n\t缩进的第二行'), null);
  assert.equal(tsvToMarkdownTable('\t\n\t'), null);
});
