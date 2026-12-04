import { Node, mergeAttributes } from '@tiptap/core';
import { closeHistory } from '@tiptap/pm/history';
import { Fragment } from '@tiptap/pm/model';
import { iconButton } from './icons.js';

const minimum = 20;
const equal = count => Array.from({ length: count }, () => 100 / count);

function weights(value, count) {
  if (!Array.isArray(value) || value.length !== count || value.some(part => !Number.isFinite(part) || part <= 0)) return equal(count);
  const sum = value.reduce((total, part) => total + part, 0);
  const normalized = value.map(part => part / sum * 100);
  return normalized.every(part => part >= minimum - 0.001) ? normalized : equal(count);
}

const tracks = values => values.map(value => 'minmax(0, ' + value.toFixed(4) + 'fr)').join(' ');
const layout = (node, ratios = node.attrs.ratios) => tracks(weights(ratios, node.childCount));

export const columnLayout = count => ({
  type: 'columns',
  content: Array.from({ length: count }, () => ({ type: 'column', content: [{ type: 'paragraph' }] })),
});

export const Column = Node.create({
  name: 'column', content: 'block+', isolating: true,
  parseHTML() { return [{ tag: 'div[data-note-column]' }]; },
  renderHTML() { return ['div', { 'data-note-column': 'true' }, 0]; },
});

const blank = column => column.childCount === 1 && column.firstChild.type.name === 'paragraph'
  && column.firstChild.content.size === 0;

export const Columns = Node.create({
  name: 'columns', group: 'block', content: 'column column column?', isolating: true, defining: true,
  addOptions() { return { busy: () => false }; },
  addAttributes() {
    return { ratios: {
      default: null, rendered: false,
      parseHTML: element => element.dataset.ratios?.split(',').map(Number) ?? null,
    } };
  },
  parseHTML() { return [{ tag: 'div[data-note-columns]' }]; },
  renderHTML({ node, HTMLAttributes }) {
    const ratios = weights(node.attrs.ratios, node.childCount);
    return ['div', mergeAttributes(HTMLAttributes, {
      'data-note-columns': 'true', 'data-ratios': ratios.join(','),
      style: '--note-columns-template:' + tracks(ratios),
    }), 0];
  },
  addNodeView() {
    const busy = this.options.busy;
    return ({ editor, node, getPos, HTMLAttributes }) => {
      let current = node, handles = [];
      const dom = document.createElement('div');
      dom.className = 'note-column-layout';
      const grid = document.createElement('div');
      grid.className = 'note-column-grid';
      const controls = document.createElement('div');
      controls.className = 'note-column-controls'; controls.contentEditable = 'false';
      const tools = document.createElement('div');
      tools.className = 'note-column-tools';
      dom.append(grid, controls);

      function mutate(build) {
        const pos = getPos(), { view, state } = editor;
        if (!editor.isEditable || busy() || typeof pos !== 'number' || state.doc.nodeAt(pos) !== current) return;
        const tr = build(state.tr, pos);
        if (!tr.docChanged) return;
        view.dispatch(closeHistory(tr));
        view.dispatch(closeHistory(view.state.tr).setMeta('addToHistory', false));
        view.focus();
      }

      function setRatios(values) {
        mutate((tr, pos) => tr.setNodeMarkup(pos, undefined, { ...current.attrs, ratios: values }));
      }

      const columns = () => Array.from({ length: current.childCount }, (_, i) => current.child(i));
      function replace(parts) {
        const replacement = parts.length === 1 ? parts[0].content
          : current.type.create({ ...current.attrs, ratios: null }, parts);
        mutate((tr, pos) => tr.replaceWith(pos, pos + current.nodeSize, replacement));
      }

      const add = iconButton('plus', '新增一栏', () => {
        if (current.childCount >= 3) return;
        const { column, paragraph } = editor.schema.nodes;
        replace([...columns(), column.create(null, paragraph.create())]);
      });
      const remove = iconButton('trash', '删除空栏', () => {
        const parts = columns(), index = parts.findLastIndex(blank);
        if (index >= 0) replace(parts.filter((_, i) => i !== index));
      });
      const flatten = iconButton('left', '取消分栏', () => {
        const contents = columns().reduce((body, part) => body.append(part.content), Fragment.empty);
        mutate((tr, pos) => tr.replaceWith(pos, pos + current.nodeSize, contents));
      });
      tools.append(add, remove, flatten);

      function preview(values) {
        grid.style.setProperty('--note-columns-template', layout(current, values));
        let left = 0;
        for (const [index, handle] of handles.entries()) {
          left += values[index];
          const offset = (index + .5 - (current.childCount - 1) * left / 100) * 18;
          handle.style.left = 'calc(' + left + '% + ' + offset.toFixed(2) + 'px)';
          handle.ariaValueNow = String(Math.round(left));
        }
      }

      function setPair(values, index, delta) {
        const total = values[index] + values[index + 1];
        const size = Math.max(minimum, Math.min(total - minimum, values[index] + delta));
        const next = values.slice();
        next[index] = size; next[index + 1] = total - size;
        return next;
      }

      function separator(index) {
        const handle = document.createElement('button');
        handle.type = 'button'; handle.className = 'note-column-resize';
        handle.role = 'separator'; handle.ariaOrientation = 'vertical';
        handle.ariaLabel = '调整第 ' + (index + 1) + ' 个分栏间距';
        handle.title = '拖动调整宽度，双击均分';
        let drag;
        handle.onpointerdown = event => {
          if (event.button !== 0 || !editor.isEditable || busy()) return;
          event.preventDefault();
          const original = weights(current.attrs.ratios, current.childCount);
          drag = { id: event.pointerId, start: event.clientX, width: grid.clientWidth, original, node: current };
          handle.setPointerCapture(event.pointerId);
        };
        const nextFor = event => setPair(drag.original, index, 100 * (event.clientX - drag.start) / Math.max(1, drag.width));
        handle.onpointermove = event => {
          if (drag?.id === event.pointerId && current === drag.node) preview(nextFor(event));
        };
        handle.onpointerup = event => {
          if (drag?.id !== event.pointerId) return;
          const next = nextFor(event), unchanged = current === drag.node;
          const moved = Math.abs(event.clientX - drag.start) >= 2;
          drag = undefined;
          if (unchanged && moved) setRatios(next);
          else preview(weights(current.attrs.ratios, current.childCount));
        };
        handle.onpointercancel = () => { drag = undefined; preview(weights(current.attrs.ratios, current.childCount)); };
        handle.ondblclick = () => setRatios(null);
        handle.onkeydown = event => {
          if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return;
          event.preventDefault();
          setRatios(setPair(weights(current.attrs.ratios, current.childCount), index, event.key === 'ArrowRight' ? 2 : -2));
        };
        return handle;
      }

      function update(next) {
        if (next.type !== node.type) return false;
        current = next;
        dom.dataset.noteId = next.attrs.id || HTMLAttributes['data-note-id'] || '';
        if (next.attrs.bg) dom.dataset.blockBg = next.attrs.bg;
        else delete dom.dataset.blockBg;
        if (handles.length !== next.childCount - 1) {
          handles = Array.from({ length: next.childCount - 1 }, (_, i) => separator(i));
          controls.replaceChildren(...handles, tools);
        }
        preview(weights(current.attrs.ratios, current.childCount));
        add.hidden = current.childCount >= 3;
        remove.hidden = !columns().some(blank);
        return true;
      }

      update(node);
      return {
        dom, contentDOM: grid, update,
        stopEvent: event => controls.contains(event.target),
        ignoreMutation: mutation => controls.contains(mutation.target) ||
          (mutation.type === 'attributes' && mutation.target === grid),
      };
    };
  },
});
