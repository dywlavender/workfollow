import test from 'node:test';
import assert from 'node:assert/strict';
import { Schema } from '@tiptap/pm/model';
import { EditorState } from '@tiptap/pm/state';
import { closeHistory, history, redo, undo, undoDepth } from '@tiptap/pm/history';
import { taskCompletion, taskSlashFormats, taskChecklistPlugin, patchTaskReminder,
  recordTaskReference, taskReferenceChanges } from '../src/task-editing.js';

test('task slash puts common blocks and task actions ahead of other inserts', () => {
  const common = ['paragraph', 'h1', 'h2', 'h3', 'bulletList', 'orderedList', 'taskList', 'blockquote', 'codeBlock'];
  const rows = ['table', ...common.slice().reverse(), 'imageBlock'].map(id => [id, '', '', id]);
  assert.deepEqual(taskSlashFormats(rows).map(row => row[3]),
    [...common, 'task.child', 'task.tags', 'task.relation', 'task.diagram', 'table', 'imageBlock']);
});

test('tags and lists match a token boundary and keep the exact range to consume', () => {
  assert.deepEqual(taskCompletion('联系客户 #重点'), { marker: '#重点', query: '重点', kind: 'taskTag' });
  assert.deepEqual(taskCompletion('~工作'), { marker: '~工作', query: '工作', kind: 'taskList' });
  assert.equal(taskCompletion('C#语言'), null);
});

test('checklist reminder changes only its addressed paragraph and is not a text undo step', () => {
  const schema = new Schema({ nodes: {
    doc: { content: 'block+' }, paragraph: { group: 'block', content: 'text*', attrs: { id: { default: null }, legacyChecklist: { default: null } } },
    taskList: { group: 'block', content: 'taskItem+' }, taskItem: { content: 'paragraph block*' }, text: {},
  } });
  const row = (id, text, legacyChecklist) => schema.node('taskItem', {}, schema.node('paragraph', { id, legacyChecklist }, schema.text(text)));
  const first = row('first', '提交材料', { completedAt: 200, allDay: true });
  const second = row('second', '检查反馈');
  const list = schema.node('taskList', {}, [first, second]);
  const plugin = taskChecklistPlugin(() => true, () => {}, '');
  const view = {
    state: EditorState.create({ schema, doc: schema.node('doc', {}, list), plugins: [history(), plugin] }),
    dispatch(tr) { this.state = this.state.apply(tr); },
  };
  const before = plugin.getState(view.state).find().length;
  assert.equal(before, 4);
  assert.equal(patchTaskReminder(view, 'first', 820000000), true);
  assert.deepEqual(view.state.doc.firstChild.firstChild.firstChild.attrs.legacyChecklist,
    { completedAt: 200, allDay: false, reminderAt: 820000000 });
  assert.equal(view.state.doc.firstChild.lastChild, second);
  assert.equal(view.state.doc.textContent, '提交材料检查反馈');
  assert.equal(undoDepth(view.state), 0);
  assert.equal(plugin.getState(view.state).find().length, before);
  assert.equal(patchTaskReminder(view, 'first', null), true);
  assert.equal(view.state.doc.firstChild.firstChild.firstChild.attrs.legacyChecklist.reminderAt, null);
});

test('only the reference insertion undo group replays the task field commit', () => {
  const schema = new Schema({ nodes: { doc: { content: 'paragraph' }, paragraph: { content: 'text*' }, text: {} } });
  let state = EditorState.create({ schema, plugins: [history()] });
  let effects;
  const dispatch = tr => { effects = taskReferenceChanges(tr); state = state.apply(tr); };
  dispatch(closeHistory(recordTaskReference(state.tr.insertText('关联', 1), 'note')));
  dispatch(closeHistory(state.tr.delete(1, 3)));
  assert.ok(undo(state, dispatch));
  assert.deepEqual(effects, []);
  assert.equal(state.doc.textContent, '关联');
  assert.ok(undo(state, dispatch));
  assert.deepEqual(effects, [{ id: 'note', present: false }]);
  assert.equal(state.doc.textContent, '');
  assert.ok(redo(state, dispatch));
  assert.deepEqual(effects, [{ id: 'note', present: true }]);
  assert.equal(state.doc.textContent, '关联');
});
