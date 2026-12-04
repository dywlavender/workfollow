import { Plugin, PluginKey } from '@tiptap/pm/state';
import { Decoration, DecorationSet } from '@tiptap/pm/view';
import { iconButton } from './icons.js';
import { placePopover } from './popover-select.js';

const key = new PluginKey('noteInlineAI');
const labels = { polish: '润色', shorten: '精简', expand: '扩写', translate: '翻译', extract: '改写为待办清单' };

export const inlineAIPlugin = new Plugin({
  key,
  state: {
    init: () => DecorationSet.empty,
    apply(tr, previous) {
      const range = tr.getMeta(key);
      if (tr.docChanged || range === null) return DecorationSet.empty;
      if (!range) return previous;
      return DecorationSet.create(tr.doc, [Decoration.inline(range.from, range.to, { class: 'note-ai-locked' })]);
    },
  },
  props: { decorations: state => key.getState(state) },
});

export function createInlineAI({ getEditor, getRevision, getSession, post, busy }) {
  const panel = document.createElement('section');
  panel.className = 'panel note-inline-ai';
  panel.hidden = true; panel.tabIndex = -1; panel.ariaLabel = '选区 AI 写作';
  const header = document.createElement('div'); header.className = 'note-inline-ai-header';
  const title = document.createElement('strong');
  const status = document.createElement('span'); status.className = 'note-inline-ai-status'; status.ariaLive = 'polite';
  const closeButton = iconButton('close', '关闭原位 AI', () => close(true), 'icon inline-ai-close');
  header.append(title, status, closeButton);
  const preview = document.createElement('div'); preview.className = 'note-inline-ai-preview'; preview.tabIndex = 0;
  const footer = document.createElement('div'); footer.className = 'note-inline-ai-actions';
  const button = (name, label) => {
    const element = document.createElement('button');
    element.type = 'button'; element.dataset.action = name; element.textContent = label;
    element.onclick = () => perform(name);
    return element;
  };
  const replace = button('replace', '替换选区');
  replace.className = 'primary';
  const insert = button('insert', '插入下方');
  const retry = button('regenerate', '重新生成');
  const transfer = button('transfer', '转到右侧对话');
  const stop = button('stop', '停止');
  footer.append(replace, insert, retry, transfer, stop);
  panel.append(header, preview, footer);
  document.getElementById('menus').append(panel);
  let active, serial = 0, paintFrame, positionFrame;

  function send(action) {
    post({ type: 'aiInlineAction', action, token: active.token, request: active.request });
  }

  function setLock(range) {
    const view = getEditor()?.view;
    if (view) view.dispatch(view.state.tr.setMeta(key, range).setMeta('addToHistory', false));
  }

  function close(notify = true, refocus = true) {
    if (!active) return;
    if (notify) send('dismiss');
    active = undefined;
    cancelAnimationFrame(paintFrame);
    cancelAnimationFrame(positionFrame);
    setLock(null);
    panel.hidden = true;
    if (refocus) getEditor()?.view.focus();
  }

  function position() {
    if (!active || panel.hidden) return;
    const view = getEditor()?.view;
    const caret = view?.coordsAtPos(Math.min(active.to, view.state.doc.content.size));
    if (!caret) return;
    const page = document.getElementById('page').getBoundingClientRect();
    const toolbar = document.getElementById('format-bar');
    const minimum = Math.max(page.top, toolbar?.getBoundingClientRect().bottom ?? 0);
    const top = Math.max(minimum, Math.min(page.bottom - 2, caret.top));
    placePopover(panel, { left: caret.left, top, bottom: Math.max(top, Math.min(page.bottom, caret.bottom)) });
  }

  function draw() {
    if (!active || panel.hidden) return;
    const generating = active.state === 'generating';
    const applying = active.state === 'applying';
    const stale = active.revision !== getRevision() || active.state === 'stale';
    panel.dataset.state = active.state;
    panel.dataset.stale = String(stale);
    status.textContent = stale ? '选区已变化，请重新选择文字' :
      (active.message || (generating ? '正在生成…' : applying ? '正在写入…' :
        active.state === 'stopped' ? '已停止' : active.state === 'failed' ? '生成失败' : ''));
    const follow = preview.scrollHeight - preview.scrollTop - preview.clientHeight < 28;
    if (preview.textContent !== active.text) {
      preview.textContent = active.text;
      if (follow && generating) preview.scrollTop = preview.scrollHeight;
    }
    stop.hidden = !generating;
    replace.hidden = insert.hidden = generating || !active.canApply;
    replace.disabled = insert.disabled = stale || applying;
    retry.hidden = generating || !active.canRetry;
    retry.disabled = stale || applying;
    transfer.disabled = applying;
  }

  function perform(action) {
    if (!active || active.token !== getSession()?.token || busy()) return;
    if (action === 'transfer') { send(action); close(false, false); return; }
    if (action === 'stop') { if (active.state === 'generating') send(action); return; }
    if (active.revision !== getRevision() || active.state === 'stale' || active.state === 'applying') return;
    if ((action === 'replace' || action === 'insert') && (!active.canApply || active.state !== 'complete')) return;
    if (action === 'regenerate' && (!active.canRetry || active.state === 'generating')) return;
    send(action);
    active.state = action === 'regenerate' ? 'generating' : 'applying';
    if (action === 'regenerate') { active.text = active.message = ''; active.canApply = false; }
    draw();
  }

  panel.onkeydown = event => {
    if (event.isComposing || busy()) return;
    if (event.key === 'Escape') { event.preventDefault(); close(); }
    if (event.key === 'Enter' && !event.target.closest('button') && !replace.hidden && !replace.disabled) {
      event.preventDefault(); perform('replace');
    }
  };
  function schedulePosition() {
    if (!active) return;
    cancelAnimationFrame(positionFrame);
    positionFrame = requestAnimationFrame(position);
  }
  document.getElementById('page').addEventListener('scroll', schedulePosition, { passive: true });
  window.addEventListener('resize', schedulePosition);

  return {
    open(snapshot, intent) {
      if (active?.state === 'applying' || active?.state === 'generating') return null;
      close();
      active = { ...snapshot, request: ++serial, state: 'generating', text: '', canApply: false, canRetry: false };
      title.textContent = labels[intent];
      preview.scrollTop = 0;
      setLock({ from: active.from, to: active.to });
      panel.hidden = false;
      draw();
      position();
      panel.focus({ preventScroll: true });
      return active.request;
    },
    update(packet) {
      if (!active || packet.token !== active.token || packet.request !== active.request) return false;
      if (packet.state === 'applied') { close(false); return true; }
      Object.assign(active, { state: packet.state, text: packet.text ?? '', message: packet.message,
        canApply: !!packet.canApply, canRetry: !!packet.canRetry });
      cancelAnimationFrame(paintFrame);
      paintFrame = requestAnimationFrame(() => { draw(); position(); });
      return true;
    },
    close,
    documentChanged() { if (active) { draw(); schedulePosition(); } },
    keyDown(event) {
      if (active && event.key === 'Escape') { close(); return true; }
      return false;
    },
  };
}
