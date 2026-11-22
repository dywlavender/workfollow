import { closeHistory } from '@milkdown/prose/history';
import { NodeSelection, TextSelection } from '@milkdown/prose/state';
import { dropPoint } from '@milkdown/prose/transform';
import { documentRows } from './schema.js';
import { replaceDocumentRows } from './transactions.js';

export function blockRow(node) {
  if (node?.type.name === 'list_item') return node.firstChild;
  return node?.isTextblock ? node : null;
}

export function moveBlock(state, source, position, slice) {
  const { doc } = state;
  const target = dropPoint(doc, position, slice);
  if (target == null || (target >= source.from && target <= source.to)) return null;
  const rows = documentRows(doc);
  const start = rows.findIndex(({ pos }) => pos >= source.from);
  const end = rows.findIndex(({ pos }) => pos >= source.to);
  const size = (end < 0 ? rows.length : end) - start;
  const next = rows.map(({ node }) => node);
  const group = next.splice(start, size);
  const boundary = rows.findIndex(({ pos }) => pos >= target);
  const index = boundary < 0 ? rows.length : boundary;
  next.splice(index > start ? index - size : index, 0, ...group);

  const tr = replaceDocumentRows(closeHistory(state.tr), next);
  if (!tr.docChanged) return null;
  return settleBlockSelection(tr, source).scrollIntoView();
}

export function settleBlockSelection(tr, source = tr.selection) {
  if (!(source instanceof NodeSelection)) return tr;
  const row = blockRow(source.node);
  if (!row) return tr;
  const found = documentRows(tr.doc).find(({ node }) => node.attrs.id === row.attrs.id);
  return found ? tr.setSelection(TextSelection.create(tr.doc, found.pos + 1)) : tr;
}

export function blockDrop(view, event, slice, moved) {
  const source = view.dragging?.node;
  if (!moved || !blockRow(source?.node)) return false;
  if (source.$from.doc !== view.state.doc) return true;
  const hit = view.posAtCoords({ left: event.clientX, top: event.clientY });
  if (!hit) return true;
  const tr = moveBlock(view.state, source, hit.pos, slice);
  const result = tr || settleBlockSelection(view.state.tr);
  if (result.selectionSet || result.docChanged) {
    view.dispatch(result);
    view.focus();
  }
  return true;
}
