import { Plugin, PluginKey, TextSelection } from '@tiptap/pm/state';
import { Decoration, DecorationSet } from '@tiptap/pm/view';
import { icon } from './icons.js';

const key = new PluginKey('noteSectionFolding');
const empty = new Set();
const sectionsByDocument = new WeakMap();

export function documentSections(doc) {
  const cached = sectionsByDocument.get(doc);
  if (cached) return cached;
  const sections = new Map(), stack = [];
  doc.forEach((node, pos, index) => {
    if (node.type.name !== 'heading') return;
    const { id, level } = node.attrs;
    while (stack.length && stack.at(-1).level >= level) {
      const section = stack.pop();
      section.to = pos;
      section.count = index - section.index - 1;
    }
    if (level <= 3 && id) {
      const section = { id, level, pos, index, from: pos + node.nodeSize, to: doc.content.size,
        count: doc.childCount - index - 1 };
      sections.set(id, section);
      stack.push(section);
    }
  });
  sectionsByDocument.set(doc, sections);
  return sections;
}

const contains = (section, pos) => pos >= section.from && pos < section.to;
const includesSelection = (section, selection) => contains(section, selection.anchor) || contains(section, selection.head);
const foldedSections = state => key.getState(state)?.folded ?? empty;

export function revealSection(tr, pos) {
  return tr.setMeta(key, { reveal: pos });
}

export function toggleSection(state, id) {
  const section = documentSections(state.doc).get(id);
  if (!section?.count) return null;
  const folded = !foldedSections(state).has(id);
  const tr = state.tr.setMeta(key, { id, folded }).setMeta('addToHistory', false);
  if (folded && includesSelection(section, state.selection)) tr.setSelection(TextSelection.create(tr.doc, section.pos + 1));
  return tr;
}

function foldControls(view, section, folded, busy) {
  const controls = document.createElement('span');
  controls.className = 'section-fold-controls';
  controls.contentEditable = 'false';
  controls.dataset.folded = String(folded);
  const label = folded ? '展开章节' : '折叠章节';
  function button(className) {
    const button = document.createElement('button');
    button.type = 'button'; button.className = className; button.title = label; button.ariaLabel = label;
    button.ariaExpanded = String(!folded);
    button.onmousedown = event => event.preventDefault();
    button.onclick = () => {
      if (busy() || view.composing) return;
      const tr = toggleSection(view.state, section.id);
      if (tr) view.dispatch(tr);
    };
    controls.append(button);
    return button;
  }
  button('section-fold-toggle').innerHTML = icon('chevronRight');
  if (folded) button('section-fold-summary').textContent = '已折叠 ' + section.count + ' 块';
  return controls;
}

function decorationsFor(doc, sections, folded, busy) {
  const items = [];
  let hiddenUntil = 0;
  doc.forEach((node, pos) => {
    if (pos < hiddenUntil) {
      items.push(Decoration.node(pos, pos + node.nodeSize, { class: 'note-section-hidden' }));
      return;
    }
    if (node.type.name !== 'heading') return;
    const section = sections.get(node.attrs.id);
    if (!section?.count) return;
    const collapsed = folded.has(section.id);
    if (collapsed) hiddenUntil = section.to;
    items.push(Decoration.widget(section.from - 1, view => foldControls(view, section, collapsed, busy), {
      key: 'fold:' + section.id + ':' + collapsed + ':' + section.count,
      side: 1, stopEvent: () => true, ignoreSelection: true,
    }));
  });
  return DecorationSet.create(doc, items);
}

export function sectionFoldingPlugin(busy = () => false) {
  return new Plugin({
    key,
    state: {
      init: (_, state) => ({ folded: empty, decorations: decorationsFor(state.doc, documentSections(state.doc), empty, busy) }),
      apply(tr, previous) {
        const change = tr.getMeta(key);
        if (!change && !tr.docChanged && (!tr.selectionSet || !previous.folded.size)) return previous;
        const sections = documentSections(tr.doc);
        const folded = new Set(previous.folded);
        if (change?.id) {
          if (change.folded) folded.add(change.id);
          else folded.delete(change.id);
        }
        for (const id of folded) {
          const section = sections.get(id);
          if (!section?.count || (tr.selectionSet && includesSelection(section, tr.selection)) ||
              (change?.reveal != null && contains(section, change.reveal))) folded.delete(id);
        }
        if (!tr.docChanged && !change?.id && folded.size === previous.folded.size) return previous;
        return { folded, decorations: decorationsFor(tr.doc, sections, folded, busy) };
      },
    },
    props: { decorations: state => key.getState(state)?.decorations },
  });
}

const focusKey = new PluginKey('noteParagraphFocus');
const inactive = { enabled: false, decorations: DecorationSet.empty };

export function setParagraphFocus(view, enabled) {
  if (enabled !== focusKey.getState(view.state)?.enabled) {
    view.dispatch(view.state.tr.setMeta(focusKey, enabled).setMeta('addToHistory', false));
  }
}

export const paragraphFocusPlugin = new Plugin({
  key: focusKey,
  state: {
    init: () => inactive,
    apply(tr, previous) {
      const enabled = tr.getMeta(focusKey) ?? previous.enabled;
      const head = tr.selection.$head;
      if (!enabled) return inactive;
      if (!head.depth) return { enabled, decorations: DecorationSet.empty };
      const from = head.before(1), to = head.after(1);
      if (previous.enabled && from === previous.from && !tr.docChanged) return previous;
      return { enabled, from, decorations: DecorationSet.create(tr.doc, [
        Decoration.node(from, to, { class: 'is-focused-block' }),
      ]) };
    },
  },
  props: { decorations: state => focusKey.getState(state)?.decorations },
});
