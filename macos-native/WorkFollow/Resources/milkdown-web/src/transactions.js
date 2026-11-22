import { Step, StepResult } from '@milkdown/prose/transform';
import { closeHistory } from '@milkdown/prose/history';
import { TextSelection } from '@milkdown/prose/state';
import { documentFromRows, plainOffset, positionForPlainOffset } from './schema.js';

// A zero-width history step carries the business transaction through undo/redo,
// independently of subsequent edits or external paragraph metadata updates.
export class HostHistoryStep extends Step {
  constructor(token, operation = 'commit') { super(); this.token = token; this.operation = operation; }
  apply(doc) { return StepResult.ok(doc); }
  invert() { return new HostHistoryStep(this.token, this.operation === 'undo' ? 'redo' : 'undo'); }
  map() { return this; }
  toJSON() { return { stepType: 'workfollowHost', token: this.token, operation: this.operation }; }
  static fromJSON(_, value) { return new HostHistoryStep(value.token, value.operation); }
}
Step.jsonID('workfollowHost', HostHistoryStep);

export function hostHistory(tr, token) {
  return token ? tr.step(new HostHistoryStep(token)) : tr;
}
export function historyBoundary(transactions, state) {
  return transactions.some(tr => tr.steps.some(step => step instanceof HostHistoryStep)) ? closeHistory(state.tr) : null;
}

export function clipboardBoundaries(selection) {
  return { startsAtParagraphBoundary: selection.$from.parentOffset === 0,
    endsAtParagraphBoundary: selection.$to.parentOffset === selection.$to.parent.content.size };
}

function sameNode(current, target) {
  if (current === target) return true;
  if (current.isTextblock && target.isTextblock) return current.attrs.id === target.attrs.id;
  if (current.type !== target.type) return false;
  if (current.type.name === 'list_item') return sameNode(current.firstChild, target.firstChild);
  // Inserting or removing a first item can leave the rest of a list intact.
  return sameNode(current.firstChild, target.firstChild) || sameNode(current.lastChild, target.lastChild);
}

function updateNode(tr, pos, target) {
  const current = tr.doc.nodeAt(pos);
  if (current.eq(target)) return;
  if (current.type !== target.type) {
    tr.setNodeMarkup(pos, target.type, target.attrs);
  } else {
    for (const [key, value] of Object.entries(target.attrs)) {
      if (JSON.stringify(current.attrs[key]) !== JSON.stringify(value)) tr.setNodeAttribute(pos, key, value);
    }
  }
  if (!current.isTextblock) {
    updateChildren(tr, pos + 1, current, target);
    return;
  }
  const start = current.content.findDiffStart(target.content);
  if (start == null) return;
  let { a, b } = current.content.findDiffEnd(target.content);
  const overlap = start - Math.min(a, b);
  if (overlap > 0) { a += overlap; b += overlap; }
  tr.replace(pos + 1 + start, pos + 1 + a, target.slice(start, b));
}

function updateChildren(tr, start, current, target) {
  const old = current.content.content, next = target.content.content;
  const count = Math.min(old.length, next.length);
  let prefix = 0, suffix = 0;
  while (prefix < count && sameNode(old[prefix], next[prefix])) prefix++;
  while (suffix < count - prefix && sameNode(old[old.length - 1 - suffix], next[next.length - 1 - suffix])) suffix++;
  let pos = start;
  for (let index = 0; index < prefix; index++) {
    updateNode(tr, pos, next[index]);
    pos += tr.doc.nodeAt(pos).nodeSize;
  }
  const removed = old.slice(prefix, old.length - suffix);
  const inserted = next.slice(prefix, next.length - suffix);
  if (removed.length || inserted.length) {
    tr.replaceWith(pos, pos + removed.reduce((size, node) => size + node.nodeSize, 0), inserted);
    pos += inserted.reduce((size, node) => size + node.nodeSize, 0);
  }
  for (const node of next.slice(next.length - suffix)) {
    updateNode(tr, pos, node);
    pos += tr.doc.nodeAt(pos).nodeSize;
  }
}

// Recurse into a list to keep the history maps of its existing rows. In
// particular, a reminder arriving from the host is an attribute-only change.
export function synchronizeDocument(state, target) {
  const tr = state.tr.setMeta('addToHistory', false);
  updateChildren(tr, 0, state.doc, target);
  return tr;
}

export function replaceDocumentRows(tr, rows) {
  const target = documentFromRows(tr.doc.type.schema, rows);
  const { doc, selection } = tr;
  if (doc.eq(target)) return tr;
  const anchor = plainOffset(doc, selection.anchor);
  const head = plainOffset(doc, selection.head);
  updateChildren(tr, 0, doc, target);
  tr.setSelection(TextSelection.create(tr.doc,
    positionForPlainOffset(tr.doc, anchor), positionForPlainOffset(tr.doc, head)));
  return tr;
}
