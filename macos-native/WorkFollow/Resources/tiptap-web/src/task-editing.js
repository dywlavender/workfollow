import { Plugin, PluginKey } from '@tiptap/pm/state';
import { Decoration, DecorationSet } from '@tiptap/pm/view';
import { Step, StepResult } from '@tiptap/pm/transform';

export const taskCommands = [
  ['子任务', 'subtask child zirenwu', 'checkList', 'task.child', null, '任务'],
  ['标签', 'tag biaoqian', 'tag', 'task.tags', null, '任务'],
  ['关联任务/笔记', 'relation link guanlian', 'link', 'task.relation', null, '任务'],
  ['流程图', 'drawio diagram liuchengtu', 'diagram', 'task.diagram', null, '任务'],
];

const commonFormats = ['paragraph', 'h1', 'h2', 'h3', 'bulletList', 'orderedList', 'taskList', 'blockquote', 'codeBlock'];
export function taskSlashFormats(formats) {
  const common = commonFormats.map(id => formats.find(format => format[3] === id));
  return [...common, ...taskCommands, ...formats.filter(format => !commonFormats.includes(format[3]))];
}

export function taskCompletion(prefix) {
  const match = prefix.match(/(?:^|\s)([#~])([\p{L}\p{M}\p{N}_/\-]{0,36})$/u);
  if (!match) return null;
  const [, marker, query] = match;
  return { marker: marker + query, query, kind: marker === '#' ? 'taskTag' : 'taskList' };
}

// The editor history inverts this step along with the referenced text.
// Ordinary editing and deletion never replay a business-field change.
class ReferenceStep extends Step {
  constructor(id, present) { super(); this.id = id; this.present = present; }
  apply(doc) { return StepResult.ok(doc); }
  invert() { return new ReferenceStep(this.id, !this.present); }
  map() { return this; }
  toJSON() { return { stepType: 'workfollowTaskReference', id: this.id, present: this.present }; }
  static fromJSON(_, json) { return new ReferenceStep(json.id, json.present); }
}
Step.jsonID('workfollowTaskReference', ReferenceStep);

export function recordTaskReference(tr, id) {
  return tr.step(new ReferenceStep(id, true));
}

export function taskReferenceChanges(tr) {
  return tr.steps.filter(step => step instanceof ReferenceStep).map(({ id, present }) => ({ id, present }));
}

const checklistKey = new PluginKey('taskChecklistReminders');
const reminderEpoch = 978307200;
const reminderDate = new Intl.DateTimeFormat('zh-CN', { month: 'numeric', day: 'numeric' });
const reminderTime = new Intl.DateTimeFormat('zh-CN', { hour: '2-digit', minute: '2-digit', hourCycle: 'h23' });

function formatChecklistDate(date, allDay) {
  const now = new Date();
  const startToday = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  const startTarget = new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime();
  const dayDiff = Math.round((startTarget - startToday) / 86400000);
  let dayLabel;
  if (dayDiff === 0) dayLabel = '今天';
  else if (dayDiff === 1) dayLabel = '明天';
  else if (dayDiff === -1) dayLabel = '昨天';
  else dayLabel = reminderDate.format(date);
  return allDay ? dayLabel : dayLabel + ' ' + reminderTime.format(date);
}

function checklistUrgency(date, checked) {
  if (checked) return 'done';
  const now = new Date();
  if (date.getTime() < now.getTime()) return 'overdue';
  const startToday = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  const startTarget = new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime();
  const dayDiff = Math.round((startTarget - startToday) / 86400000);
  return dayDiff <= 1 ? 'soon' : 'upcoming';
}

function checklistDecorations(doc, open, calendarIcon) {
  const decorations = [];
  doc.descendants((node, pos) => {
    if (node.type.name !== 'taskItem' || !node.firstChild?.attrs.id) return;
    const { id, legacyChecklist } = node.firstChild.attrs;
    const seconds = legacyChecklist?.reminderAt;
    const date = typeof seconds === 'number' ? new Date((seconds + reminderEpoch) * 1000) : null;
    const valid = date && Number.isFinite(date.getTime());
    const display = valid ? formatChecklistDate(date, !!legacyChecklist?.allDay) : '';
    const urgency = valid ? checklistUrgency(date, !!node.attrs.checked) : '';
    decorations.push(Decoration.node(pos, pos + node.nodeSize, { class: 'task-reminder-row' }));
    decorations.push(Decoration.widget(pos + 2 + node.firstChild.content.size, view => {
      const button = document.createElement('button');
      button.type = 'button'; button.tabIndex = -1; button.contentEditable = 'false';
      button.className = 'task-item-reminder'; button.dataset.blockId = id;
      button.dataset.reminded = String(!!display);
      if (urgency) button.dataset.urgency = urgency;
      button.setAttribute('aria-label', display || '设置到期时间');
      button.title = display ? '到期时间 ' + display : '设置到期时间';
      button.innerHTML = calendarIcon;
      if (display) button.append(document.createTextNode(display));
      button.onmousedown = event => event.preventDefault();
      button.onclick = event => { event.preventDefault(); if (view.editable) open(id, button.getBoundingClientRect()); };
      return button;
    }, { side: 1, key: id + ':' + display + ':' + urgency, stopEvent: () => true, ignoreSelection: true }));
  });
  return DecorationSet.create(doc, decorations);
}

export function taskChecklistPlugin(enabled, open, bellIcon) {
  const decorations = state => enabled() ? checklistDecorations(state.doc, open, bellIcon) : DecorationSet.empty;
  return new Plugin({
    key: checklistKey,
    state: {
      init: (_, state) => decorations(state),
      apply: (tr, previous, _, state) => tr.docChanged || tr.getMeta(checklistKey) ? decorations(state) : previous,
    },
    props: { decorations: state => checklistKey.getState(state) },
  });
}

export function refreshTaskChecklist(view) {
  view.dispatch(view.state.tr.setMeta(checklistKey, true));
}

export function patchTaskReminder(view, id, reminderAt) {
  let paragraph, position;
  view.state.doc.descendants((node, pos) => {
    if (node.type.name === 'taskItem' && node.firstChild?.attrs.id?.toLowerCase() === id.toLowerCase()) {
      paragraph = node.firstChild; position = pos + 1;
    }
  });
  if (!paragraph) return false;
  const current = paragraph.attrs.legacyChecklist ?? {};
  const next = { ...current, reminderAt };
  if (reminderAt != null) next.allDay = false;
  if ((current.reminderAt ?? null) !== reminderAt) {
    const meta = next.completedAt != null || next.reminderAt != null || next.reminderTaskID != null ? next : null;
    view.dispatch(view.state.tr.setNodeMarkup(position, undefined, { ...paragraph.attrs, legacyChecklist: meta })
      .setMeta('addToHistory', false));
  }
  return true;
}

export function syncTaskChecklist(view, rows) {
  const edits = new Map(rows.map(row => [row.id, row]));
  const tr = view.state.tr;
  view.state.doc.descendants((node, pos) => {
    if (node.type.name !== 'taskItem') return;
    const paragraph = node.firstChild;
    const row = edits.get(paragraph.attrs.id?.toLowerCase());
    if (!row) return;
    if (node.attrs.checked !== row.checked) tr.setNodeMarkup(pos, undefined, { ...node.attrs, checked: row.checked });
    tr.setNodeMarkup(pos + 1, undefined, { ...paragraph.attrs, legacyChecklist: row.metadata });
  });
  if (tr.docChanged) view.dispatch(tr.setMeta('addToHistory', false).setMeta('workspaceChecklistSync', true));
}
