import test from 'node:test';
import assert from 'node:assert/strict';
import { EditorState, NodeSelection } from '@milkdown/prose/state';
import { history, undo } from '@milkdown/prose/history';
import { createSchema, documentRows, fromNative, toNative, uuid } from '../src/schema.js';
import { blockDrop, moveBlock } from '../src/drag.js';

const schema = createSchema();
const block = (text, attrs = {}) => ({ id: uuid(), kind: 'paragraph', indentLevel: 0, runs: [{ text, marks: [] }], ...attrs });
const doc = blocks => fromNative(schema, { blocks });
const ids = state => toNative(state.doc).blocks.map(part => part.id);
function fixture(blocks) {
  let state = EditorState.create({ doc: doc(blocks), plugins: [history()] });
  return { get state() { return state; }, dispatch(tr) { state = state.apply(tr); } };
}

const item = (text, indentLevel, attrs = {}) => block(text, { kind: 'checklist', checked: false, indentLevel, ...attrs });
const selectRow = (doc, index) => {
  const { pos } = documentRows(doc)[index], resolved = doc.resolve(pos);
  return NodeSelection.create(doc, resolved.parent.type.name === 'list_item' ? resolved.before() : pos);
};

test('moving a nested checklist item retains its reminder and siblings, and is undoable', () => {
  const before = [block('标题', { kind: 'heading', level: 2 }), item('父项', 0),
    item('子项甲', 2), item('子项乙', 2, { checked: true, checklist: { reminderAt: 123, reminderTaskID: 'TASK' } }),
    item('后续列表项', 0), block('后文')];
  const f = fixture(before);
  const source = selectRow(f.state.doc, 3), target = selectRow(f.state.doc, 2);
  f.dispatch(moveBlock(f.state, source, target.from + 2, source.content()));
  f.state.doc.check();
  assert.deepEqual(toNative(f.state.doc).blocks, [before[0], before[1], before[3], before[2], ...before.slice(4)]);
  assert.equal(f.state.selection.$from.parent.attrs.id, before[3].id);
  assert(undo(f.state, f.dispatch));
  assert.deepEqual(toNative(f.state.doc).blocks, before);
});

test('moving a list item with children keeps the subtree and explicit numbering', () => {
  const parent = block('父项', { kind: 'ordered', listStart: 7 });
  const child = item('子项', 1);
  const sibling = block('下一项', { kind: 'ordered' });
  const f = fixture([parent, child, sibling]);
  const source = selectRow(f.state.doc, 0), target = selectRow(f.state.doc, 2);
  f.dispatch(moveBlock(f.state, source, target.to - 2, source.content()));
  assert.deepEqual(toNative(f.state.doc).blocks, [sibling, parent, child]);
  assert.equal(f.state.doc.lastChild.firstChild.lastChild.firstChild.firstChild.attrs.id, child.id);
  assert.equal(f.state.doc.lastChild.attrs.order, 7);
});

test('dropping a heading keeps it a heading and never inserts into another block’s text', () => {
  const heading = block('标题', { kind: 'heading', level: 1 }), paragraph = block('尾段');
  const f = fixture([heading, paragraph]);
  const source = selectRow(f.state.doc, 0);
  assert.equal(moveBlock(f.state, source, source.from + 2, source.content()), null);
  f.dispatch(moveBlock(f.state, source, f.state.doc.content.size, source.content()));
  assert.deepEqual(ids(f.state), [paragraph.id, heading.id]);
  assert.equal(f.state.doc.lastChild.type.name, 'heading');
});

test('a drag that started in another document cannot insert old rows after switching notes', () => {
  const old = doc([block('旧笔记'), block('下一段')]);
  const source = selectRow(old, 0);
  const f = fixture([block('新笔记')]);
  const view = { state: f.state, dragging: { node: source }, dispatch: f.dispatch };
  assert(blockDrop(view, {}, source.content(), true));
  assert.equal(f.state.doc.textContent, '新笔记');
});
