import { Fragment } from '@tiptap/pm/model';
import { Selection } from '@tiptap/pm/state';
import { closeHistory } from '@tiptap/pm/history';

const hiddenAttrs = ['id', 'bodySize', 'legacyChecklist', 'legacyLineIDs', 'ratio'];
const equivalentContent = (a, b) => a.type === b.type && a.textContent === b.textContent && a.childCount === b.childCount
  && ['src', 'href', 'latex', 'label', 'kind', 'level', 'language'].every(key => (a.attrs[key] ?? null) === (b.attrs[key] ?? null));

export function reattachSourceMetadata(old, next) {
  if (!old || old.type !== next.type || next.isText) return next;
  const originals = [], changed = [];
  old.forEach(child => originals.push(child));
  next.forEach(child => changed.push(child));
  const seen = new Set();
  const indices = changed.map((node, index) => {
    let match = !seen.has(index) && originals[index] && equivalentContent(originals[index], node) ? index :
      originals.findIndex((child, i) => !seen.has(i) && equivalentContent(child, node));
    if (match >= 0) seen.add(match);
    return match;
  });
  const content = changed.map((child, index) => {
    const exact = indices[index];
    const closest = exact >= 0 ? exact : !seen.has(index) && originals[index]?.type === child.type ? index : -1;
    return reattachSourceMetadata(originals[closest], child);
  });
  const attrs = { ...next.attrs };
  for (const key of hiddenAttrs) {
    if (Object.hasOwn(attrs, key) && (attrs[key] === null || !attrs[key]) && old.attrs[key] != null) attrs[key] = old.attrs[key];
  }
  return next.type.create(attrs, Fragment.fromArray(content), next.marks);
}

export function createSourceMode({ getEditor, markdown, parse, busy, onChange }) {
  let panel, text, gutter, stats, baseline, selection, originalDoc;
  const page = document.getElementById('page');
  let scrollPosition = 0;
  let lastSourceUndo = false;
  const active = () => !!panel;
  function render() {
    if (!text) return;
    const count = text.value.split('\n').length;
    if (gutter.dataset.lines !== String(count)) {
      gutter.dataset.lines = String(count);
      gutter.textContent = Array.from({ length: count }, (_, i) => i + 1).join('\n');
    }
    gutter.scrollTop = text.scrollTop;
    stats.textContent = String([...text.value].length) + ' 字符';
    lastSourceUndo = text.value !== baseline;
    onChange(true);
  }

  function enter() {
    const editor = getEditor();
    if (!editor || busy()) return false;
    originalDoc = editor.state.doc;
    selection = editor.state.selection;
    baseline = markdown(originalDoc);
    scrollPosition = page.scrollTop;
    panel = document.createElement('section'); panel.id = 'note-source';
    const viewport = document.createElement('div'); viewport.className = 'source-viewport';
    gutter = document.createElement('pre'); gutter.className = 'source-lines'; gutter.ariaHidden = 'true';
    text = document.createElement('textarea'); text.ariaLabel = 'Markdown 源码';
    text.wrap = 'off'; text.spellcheck = false; text.readOnly = !editor.isEditable;
    text.value = baseline;
    stats = document.createElement('div'); stats.className = 'source-stats';
    viewport.append(gutter, text);
    panel.append(viewport, stats);
    document.body.append(panel);
    document.body.dataset.source = 'true';
    text.oninput = render;
    text.onscroll = () => { gutter.scrollTop = text.scrollTop; };
    text.onkeydown = event => {
      if (event.isComposing || event.keyCode === 229) return;
      if (event.key === 'Tab' && !event.shiftKey && !text.readOnly) {
        event.preventDefault();
        document.execCommand('insertText', false, '  ');
      } else if (event.key === '/' && event.metaKey && !event.altKey && !event.shiftKey) {
        event.preventDefault(); exit();
      }
    };
    render();
    text.focus({ preventScroll: true });
    return true;
  }

  function commit() {
    if (!panel || text.value === baseline) return true;
    const editor = getEditor();
    if (!editor.isEditable) return true;
    try {
      const parsed = reattachSourceMetadata(originalDoc, parse(text.value));
      parsed.check();
      const tr = closeHistory(editor.state.tr.replaceWith(0, editor.state.doc.content.size, parsed.content));
      const resolved = tr.doc.resolve(Math.min(selection.from, tr.doc.content.size));
      tr.setSelection(Selection.near(resolved));
      editor.view.dispatch(tr);
      originalDoc = editor.state.doc;
      selection = editor.state.selection;
      baseline = text.value;
      render();
      return true;
    } catch {
      stats.textContent = '源码暂时无法应用，请检查内容。';
      return false;
    }
  }

  function exit(refocus = true) {
    if (!panel) return true;
    if (!commit()) return false;
    panel.remove(); panel = text = gutter = stats = undefined;
    delete document.body.dataset.source;
    page.scrollTop = scrollPosition;
    onChange(false);
    if (refocus) getEditor().view.focus();
    return true;
  }

  return {
    active, commit, exit,
    toggle: () => active() ? exit() : enter(),
    get dirty() { return lastSourceUndo; },
  };
}
