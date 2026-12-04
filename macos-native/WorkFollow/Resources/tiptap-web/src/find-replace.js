import { Plugin, PluginKey } from '@tiptap/pm/state';
import { closeHistory } from '@tiptap/pm/history';
import { Decoration, DecorationSet } from '@tiptap/pm/view';
import { control } from './blocks.js';
import { iconButton } from './icons.js';
import { findMatches } from './editing.js';
import { revealSection } from './section-folding.js';

const key = new PluginKey('noteFind');
const empty = { query: '', exact: false, index: -1, matches: [], decorations: DecorationSet.empty };

export const findPlugin = new Plugin({
  key,
  state: {
    init: () => empty,
    apply(tr, prev) {
      const change = tr.getMeta(key);
      if (!change && (!tr.docChanged || !prev.query)) return prev;
      const { query, exact, index } = { ...prev, ...change };
      if (!query) return empty;
      const results = query === prev.query && exact === prev.exact && !tr.docChanged ? prev.matches : findMatches(tr.doc, query, exact);
      const current = Math.min(index, results.length - 1);
      const marks = results.map(({ from, to }, i) => Decoration.inline(from, to, { class: i === current ? 'note-find-hit current' : 'note-find-hit' }));
      return { query, exact, index: current, matches: results, decorations: DecorationSet.create(tr.doc, marks) };
    },
  },
  props: { decorations: state => key.getState(state)?.decorations },
});

export function createFindReplace(getEditor, isBusy) {
  let form, updateCount;
  function close(refocus = true) {
    if (!form) return;
    form.remove(); form = undefined; updateCount = undefined;
    const editor = getEditor();
    editor.view.dispatch(editor.state.tr.setMeta(key, empty).setMeta('addToHistory', false));
    if (refocus) editor.view.focus();
  }

  function open(replace = false) {
    const editor = getEditor();
    if (form) {
      if (replace && editor.isEditable) {
        form.querySelector('.note-replace-row').hidden = false;
        form.querySelector('.note-find-toggle').ariaExpanded = 'true';
      }
      form.querySelector('input').select();
      return;
    }
    const panel = control('form', 'panel note-find');
    form = panel;
    const row = control('div', 'note-find-row'), replaceRow = control('div', 'note-replace-row');
    const input = control('input', '', '查找正文'), replacement = control('input', '', '替换为');
    const field = control('div', 'note-find-field');
    const count = control('span', 'note-find-count');
    count.ariaLive = 'polite';
    field.append(input, count);
    input.placeholder = '查找正文'; replacement.placeholder = '替换为';
    const state = () => key.getState(editor.state);
    const toggleReplace = iconButton('chevronRight', '显示替换', () => {
      replaceRow.hidden = !replaceRow.hidden;
      toggleReplace.ariaExpanded = String(!replaceRow.hidden);
    }, 'icon note-find-toggle');
    const exact = control('button', 'quiet', '区分大小写');
    exact.textContent = 'Aa'; exact.ariaPressed = 'false';
    const update = (index = -1, position) => {
      const tr = editor.state.tr.setMeta(key, { query: input.value, exact: exact.ariaPressed === 'true', index })
        .setMeta('addToHistory', false);
      editor.view.dispatch(position == null ? tr : revealSection(tr, position));
      updateCount?.();
    };
    updateCount = () => {
      const { query, matches, index } = state();
      count.textContent = !query ? '' : !matches.length ? '无匹配' : index < 0 ? matches.length + ' 处' : (index + 1) + ' / ' + matches.length;
    };
    const move = direction => {
      const { matches, index } = state();
      if (!matches.length) return;
      const next = (index < 0 ? (direction === -1 ? matches.length - 1 : 0) : (index + direction + matches.length) % matches.length);
      const { from } = matches[next];
      update(next, from);
      const found = editor.view.domAtPos(from).node;
      const element = found.nodeType === 1 ? found : found.parentElement;
      // A hit can be in a collapsed block. Reveal its viewport for this navigation.
      for (let parent = element; parent && parent !== editor.view.dom; parent = parent.parentElement) {
        if (parent.classList.contains('toggle-body') && parent.dataset.collapsed === 'true') {
          parent.dataset.reveal = 'true'; parent.firstElementChild.inert = false;
        }
      }
      editor.view.dom.querySelector('.note-find-hit.current')?.scrollIntoView({ block: 'center' });
    };
    const performReplace = all => {
      if (!editor.isEditable || isBusy()) return;
      const { matches, index } = state();
      const targets = all ? [...matches].reverse() : matches.slice(Math.max(index, 0), Math.max(index, 0) + 1);
      if (!targets.length) return;
      const tr = closeHistory(editor.state.tr);
      for (const { from, to } of targets) tr.insertText(replacement.value, from, to);
      editor.view.dispatch(tr);
      updateCount?.();
    };
    const replaceOne = control('button', 'quiet'), replaceAll = control('button', 'quiet');
    replaceOne.textContent = '替换'; replaceOne.onclick = () => performReplace(false);
    replaceAll.textContent = '全部替换'; replaceAll.onclick = () => performReplace(true);
    replaceRow.append(replacement, replaceOne, replaceAll);
    replaceRow.hidden = !replace || !editor.isEditable;
    toggleReplace.hidden = !editor.isEditable;
    toggleReplace.ariaExpanded = String(!replaceRow.hidden);
    row.append(toggleReplace, field, exact, iconButton('up', '上一处', () => move(-1)),
      iconButton('down', '下一处', () => move(1)), iconButton('close', '关闭查找', () => close()));
    panel.append(row, replaceRow);
    document.getElementById('menus').append(panel);
    input.oninput = event => { if (!event.isComposing) update(); };
    input.oncompositionend = () => update();
    exact.onclick = () => { exact.ariaPressed = String(exact.ariaPressed !== 'true'); update(); input.focus(); };
    panel.onsubmit = event => event.preventDefault();
    panel.onkeydown = event => {
      if (event.isComposing || event.keyCode === 229) return;
      if (event.key === 'Escape') { event.preventDefault(); close(); }
      if (event.key === 'Enter' && event.target === input) { event.preventDefault(); move(event.shiftKey ? -1 : 1); }
      if (event.key === 'Enter' && event.target === replacement) { event.preventDefault(); performReplace(false); }
    };
    input.focus();
  }
  return { open, close, sync: () => updateCount?.() };
}
