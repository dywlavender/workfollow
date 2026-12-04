import { Fragment } from '@tiptap/pm/model';
import { closeHistory } from '@tiptap/pm/history';
import { Plugin, PluginKey, Selection } from '@tiptap/pm/state';
import { Decoration, DecorationSet } from '@tiptap/pm/view';

const key = new PluginKey('noteMultipleBlocks');
const empty = { blocks: [], decorations: DecorationSet.empty };

function documentBlocks(doc) {
  const blocks = [];
  doc.forEach((node, pos, index) => { if (index > 0) blocks.push({ node, pos }); });
  return blocks;
}

export const selectedBlocks = state => key.getState(state)?.blocks ?? [];

export const multiBlockPlugin = new Plugin({
  key,
  state: {
    init: () => empty,
    apply(tr, previous) {
      const positions = tr.getMeta(key);
      if (!positions) return tr.docChanged ? empty : previous;
      if (!positions.size) return empty;
      const blocks = documentBlocks(tr.doc).filter(block => positions.has(block.pos));
      return { blocks, decorations: DecorationSet.create(tr.doc, blocks.map(({ node, pos }) =>
        Decoration.node(pos, pos + node.nodeSize, { class: 'note-multi-selected' }))) };
    },
  },
  props: { decorations: state => key.getState(state)?.decorations },
});

export function selectBlocks(view, positions) {
  const current = selectedBlocks(view.state);
  if (current.length === positions.size && current.every(block => positions.has(block.pos))) return false;
  view.dispatch(view.state.tr.setMeta(key, positions).setMeta('addToHistory', false));
  return true;
}

export function toggleBlock(view, pos) {
  const next = new Set(selectedBlocks(view.state).map(block => block.pos));
  if (next.has(pos)) next.delete(pos);
  else next.add(pos);
  return selectBlocks(view, next);
}

function commit(view, tr) {
  if (!tr.docChanged || tr.doc.eq(view.state.doc)) return false;
  view.dispatch(closeHistory(tr));
  view.dispatch(closeHistory(view.state.tr).setMeta('addToHistory', false));
  view.focus();
  return true;
}

function deleteSelected(tr, blocks) {
  for (const { node, pos } of [...blocks].reverse()) tr.delete(pos, pos + node.nodeSize);
  return tr;
}

export function applyBlockBatch(view, action, value) {
  const { state } = view;
  const blocks = selectedBlocks(state);
  if (!view.editable || !blocks.length) return false;
  const tr = state.tr;
  if (action === 'background') {
    for (const { node, pos } of blocks) {
      if (Object.hasOwn(node.attrs, 'bg') && node.attrs.bg !== value) tr.setNodeMarkup(pos, undefined, { ...node.attrs, bg: value });
    }
    return commit(view, tr);
  }
  if (action === 'delete') return commit(view, deleteSelected(tr, blocks));
  if (!['toggle', 'callout', 'blockquote'].includes(action)) return false;
  const wrapper = state.schema.nodes[action].create(null, blocks.map(block => block.node));
  // Keep the first replacement in place so the document always has a body block.
  deleteSelected(tr, blocks.slice(1));
  const first = blocks[0];
  tr.replaceWith(first.pos, first.pos + first.node.nodeSize, wrapper);
  tr.setSelection(Selection.near(tr.doc.resolve(first.pos), 1));
  return commit(view, tr);
}

export function moveSelectedBlocks(view, drop, draggedDoc) {
  const { state } = view;
  if (state.doc !== draggedDoc) return false;
  const blocks = selectedBlocks(state);
  if (!blocks.length) return false;
  const positions = new Set(blocks.map(({ pos }) => pos));
  const original = documentBlocks(state.doc);
  const remaining = original.filter(({ pos }) => !positions.has(pos));
  const before = remaining.filter(({ pos }) => pos < drop).length;
  const next = [...remaining.slice(0, before), ...blocks, ...remaining.slice(before)];
  let from = 0, to = original.length;
  while (from < to && original[from].pos === next[from].pos) from++;
  if (from === to) return false;
  while (to > from && original[to - 1].pos === next[to - 1].pos) to--;
  const start = original[from].pos, end = original[to]?.pos ?? state.doc.content.size;
  return commit(view, state.tr.replaceWith(start, end, Fragment.fromArray(next.slice(from, to).map(block => block.node))));
}

export function attachBlockMarquee({ page, getEditor, busy, changed }) {
  const marquee = document.createElement('div');
  marquee.className = 'note-block-marquee'; marquee.hidden = true;
  document.getElementById('menus').append(marquee);
  let drag, frame;

  function finish(event) {
    if (!drag || drag.id !== event.pointerId) return;
    if (event.type === 'pointerup' && drag.moved) {
      drag.y = event.clientY;
      drag.currentX = event.clientX;
      cancelAnimationFrame(frame);
      update();
    }
    if (drag.moved && selectedBlocks(drag.view.state).length) drag.view.focus();
    drag = undefined;
    cancelAnimationFrame(frame);
    marquee.hidden = true;
  }

  function update() {
    if (!drag || !drag.moved) return;
    const { top, bottom, left, right } = page.getBoundingClientRect();
    const direction = drag.y < top + 24 ? -1 : drag.y > bottom - 24 ? 1 : 0;
    if (direction) page.scrollTop += 12 * direction;
    const scroll = page.scrollTop;
    const y = Math.max(top, Math.min(bottom, drag.y));
    const origin = drag.origin - scroll + top;
    const start = Math.min(drag.origin, y - top + scroll);
    const end = Math.max(drag.origin, y - top + scroll);
    const positions = new Set(drag.blocks.filter(block => block.bottom > start && block.top < end).map(block => block.pos));
    if (selectBlocks(drag.view, positions)) changed();
    const x = Math.max(left, Math.min(right, Math.min(drag.x, drag.currentX)));
    marquee.hidden = false;
    Object.assign(marquee.style, {
      left: x + 'px', top: Math.max(top, Math.min(origin, y)) + 'px',
      width: Math.min(right - x, Math.max(8, Math.abs(drag.x - drag.currentX))) + 'px',
      height: Math.max(1, Math.min(bottom, Math.max(origin, y)) - Math.max(top, Math.min(origin, y))) + 'px',
    });
    if (direction) frame = requestAnimationFrame(update);
  }

  page.addEventListener('pointerdown', event => {
    const editor = getEditor();
    if (event.button !== 0 || !editor?.isEditable || busy() ||
      event.target.closest('a,button,input,textarea,[contenteditable="true"]')) return;
    const { view } = editor;
    const rect = view.dom.getBoundingClientRect();
    if (event.clientX >= rect.left || event.clientX < page.getBoundingClientRect().left) return;
    event.preventDefault();
    const offset = page.scrollTop - page.getBoundingClientRect().top;
    const blocks = documentBlocks(view.state.doc).flatMap(({ pos }) => {
      const bounds = view.nodeDOM(pos)?.getBoundingClientRect();
      return bounds?.height ? [{ pos, top: bounds.top + offset, bottom: bounds.bottom + offset }] : [];
    });
    drag = { id: event.pointerId, view, origin: event.clientY + offset, x: event.clientX, blocks };
    page.setPointerCapture(event.pointerId);
  }, true);
  page.addEventListener('pointermove', event => {
    if (!drag || drag.id !== event.pointerId) return;
    drag.y = event.clientY; drag.currentX = event.clientX;
    drag.moved ||= Math.abs(drag.origin - (drag.y - page.getBoundingClientRect().top + page.scrollTop)) > 3;
    cancelAnimationFrame(frame);
    if (drag.moved) frame = requestAnimationFrame(update);
  });
  for (const type of ['pointerup', 'pointercancel', 'lostpointercapture']) page.addEventListener(type, finish);
}
