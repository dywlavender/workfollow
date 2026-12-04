import { Node, InputRule, mergeAttributes } from '@tiptap/core';
import katex from 'katex';
import { alertLabels } from './markdown.js';
import { icon, iconButton } from './icons.js';
import { createPopoverSelect, placePopover } from './popover-select.js';

export function control(tag, className, label) {
  const element = document.createElement(tag);
  if (className) element.className = className;
  if (tag === 'button') element.type = 'button';
  if (label) element.ariaLabel = label;
  return element;
}

export function setAttrs(editor, getPos, attrs) {
  const pos = getPos();
  if (typeof pos !== 'number') return;
  const node = editor.state.doc.nodeAt(pos);
  if (node && editor.isEditable) editor.view.dispatch(editor.state.tr.setNodeMarkup(pos, undefined, { ...node.attrs, ...attrs }));
}

export function contentView(dom, contentDOM, update, destroy) {
  return {
    dom, contentDOM, update, destroy,
    stopEvent: ({ target }) => !contentDOM?.contains(target),
    ignoreMutation: ({ type, target }) => type !== 'selection' && !contentDOM?.contains(target),
  };
}

const kindOf = kind => Object.hasOwn(alertLabels, kind) ? kind : 'note';

export const Callout = Node.create({
  name: 'callout', group: 'block', content: 'block+', defining: true,
  addAttributes() {
    return {
      kind: { default: 'note', rendered: false, parseHTML: el => kindOf(el.dataset.callout) },
      title: { default: '', rendered: false, parseHTML: el => el.dataset.calloutTitle || '' },
    };
  },
  parseHTML() { return [{ tag: 'blockquote[data-callout]', priority: 60 }, { tag: 'aside[data-callout]' }]; },
  renderHTML({ node, HTMLAttributes }) {
    return ['blockquote', mergeAttributes(HTMLAttributes, { 'data-callout': kindOf(node.attrs.kind),
      ...(node.attrs.title ? { 'data-callout-title': node.attrs.title } : {}) }), 0];
  },
  addNodeView() {
    return ({ node, editor, getPos }) => {
      const dom = control('aside', 'note-callout');
      const header = control('div', 'callout-title');
      header.contentEditable = 'false';
      const types = createPopoverSelect({
        label: '切换提示类型', className: 'callout-type', iconOnly: true,
        options: Object.entries(alertLabels).map(([value, label]) => ({ value, label, tone: value, icon: value })),
        onSelect: kind => setAttrs(editor, getPos, { kind }),
      });
      const label = control('input', 'callout-label', '提示卡片标题');
      label.spellcheck = false;
      let current;
      const save = () => {
        const title = label.value.trim();
        if (title !== current.attrs.title) setAttrs(editor, getPos, { title });
      };
      label.onblur = save;
      label.onkeydown = event => {
        if (event.isComposing || event.keyCode === 229) return;
        if (event.key === 'Enter') { event.preventDefault(); label.blur(); editor.commands.focus(getPos() + 2); }
        if (event.key === 'Escape') { label.value = current.attrs.title; label.blur(); }
      };
      header.append(types.button, label);
      const content = control('div', 'callout-body');
      dom.append(header, content);
      const update = next => {
        if (next.type !== node.type) return false;
        current = next;
        const kind = kindOf(next.attrs.kind);
        dom.dataset.kind = kind;
        types.set(kind);
        types.button.disabled = !editor.isEditable;
        label.placeholder = alertLabels[kind];
        label.readOnly = !editor.isEditable;
        if (document.activeElement !== label) label.value = next.attrs.title;
        return true;
      };
      update(node);
      return contentView(dom, content, update, () => types.close());
    };
  },
});

export const Toggle = Node.create({
  name: 'toggle', group: 'block', content: 'block+', defining: true,
  addAttributes() {
    return {
      label: { default: '', rendered: false, parseHTML: el => el.querySelector('summary')?.textContent || '' },
      collapsed: { default: false, rendered: false, parseHTML: el => !el.hasAttribute('open') },
    };
  },
  parseHTML() {
    return [{ tag: 'details', contentElement: element => {
      const content = element.querySelector(':scope > [data-toggle-body]');
      if (content) return content;
      const copy = element.cloneNode(true);
      copy.querySelector(':scope > summary')?.remove();
      return copy;
    } }];
  },
  renderHTML({ node, HTMLAttributes }) {
    return ['details', mergeAttributes(HTMLAttributes, node.attrs.collapsed ? {} : { open: 'open' }),
      ['summary', {}, node.attrs.label || '折叠内容'], ['div', { 'data-toggle-body': 'true' }, 0]];
  },
  addNodeView() {
    return ({ node, editor, getPos }) => {
      const dom = control('section', 'note-toggle');
      const header = control('div', 'toggle-title');
      header.contentEditable = 'false';
      const toggle = control('button', 'icon toggle-button', '展开或收起折叠块');
      toggle.innerHTML = icon('chevronRight');
      const label = control('input');
      label.placeholder = '折叠内容';
      label.ariaLabel = '折叠块标题';
      let current, composingLabel = false;
      const body = control('div', 'toggle-body');
      const inner = control('div', 'toggle-content');
      body.append(inner);
      const collapsed = () => body.dataset.collapsed === 'true' && body.dataset.reveal !== 'true';
      const display = value => {
        delete body.dataset.reveal;
        body.dataset.collapsed = String(value);
        inner.inert = value;
        toggle.ariaExpanded = String(!value);
      };
      toggle.addEventListener('click', () => {
        if (editor.isEditable) setAttrs(editor, getPos, { collapsed: !collapsed() });
        else display(!collapsed());
      });
      const saveLabel = () => {
        if (!composingLabel && label.value !== current.attrs.label) setAttrs(editor, getPos, { label: label.value });
      };
      label.addEventListener('compositionstart', () => { composingLabel = true; });
      label.addEventListener('compositionend', () => { composingLabel = false; saveLabel(); });
      label.addEventListener('input', event => { if (!event.isComposing) saveLabel(); });
      label.addEventListener('blur', saveLabel);
      label.addEventListener('keydown', event => {
        if (composingLabel || event.isComposing || event.keyCode === 229) return;
        if (event.key === 'Enter' && !event.shiftKey) {
          event.preventDefault();
          const pos = getPos();
          if (typeof pos !== 'number') return;
          if (collapsed() && editor.isEditable) setAttrs(editor, getPos, { collapsed: false });
          editor.commands.focus(pos + 2);
        }
      });
      header.append(toggle, label);
      dom.append(header, body);
      const update = next => {
        if (next.type !== node.type) return false;
        current = next;
        display(next.attrs.collapsed);
        label.readOnly = !editor.isEditable;
        if (!composingLabel && label.value !== next.attrs.label) label.value = next.attrs.label;
        return true;
      };
      update(node);
      return contentView(dom, inner, update);
    };
  },
});

function showFormula(anchor, equation, displayMode, onEdit) {
  document.querySelector('.formula-popover')?.remove();
  const popover = control('form', 'panel formula-popover');
  const preview = control('div', 'formula-live');
  const row = control('div', 'formula-row');
  const hint = control('span', 'formula-hint');
  hint.textContent = '⌘↵ 完成 · Esc 取消';
  const input = control('textarea');
  input.value = equation;
  input.placeholder = '输入 LaTeX，例如 E = mc^2';
  input.ariaLabel = 'LaTeX 公式';
  input.spellcheck = false;
  const done = control('button', 'primary');
  done.type = 'submit';
  done.textContent = '完成';
  const renderPreview = value => {
    if (!value.trim()) { preview.textContent = '公式实时预览'; preview.classList.add('is-empty'); return; }
    preview.classList.remove('is-empty');
    katex.render(value, preview, { displayMode, trust: false, throwOnError: false, strict: 'ignore' });
  };
  renderPreview(equation);
  row.append(hint, done);
  popover.append(preview, input, row);
  document.getElementById('menus').append(popover);
  placePopover(popover, anchor.getBoundingClientRect());
  const close = () => { popover.remove(); anchor.focus({ preventScroll: true }); };
  const commit = () => {
    if (input.value !== equation) onEdit(input.value);
    close();
  };
  input.addEventListener('input', () => {
    renderPreview(input.value);
  });
  popover.addEventListener('submit', event => { event.preventDefault(); commit(); });
  popover.addEventListener('keydown', event => {
    if (event.isComposing || event.keyCode === 229) return;
    if (event.key === 'Escape') { event.preventDefault(); close(); }
    else if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) { event.preventDefault(); commit(); }
  });
  popover.addEventListener('focusout', event => {
    if (!popover.contains(event.relatedTarget)) popover.remove();
  });
  input.focus();
  input.select();
  return popover;
}

function isCurrencyFragment(text) {
  return /^\d+(?:[.,]\d+)*(?:\s*[-–~至到/]\s*)?$/.test(text.trim());
}

function math(name, inline) {
  const tag = inline ? 'span' : 'div';
  return Node.create({
    name, inline, group: inline ? 'inline' : 'block', atom: true,
    addAttributes() {
      return {
        latex: { default: '', renderHTML: attrs => ({ 'data-latex': attrs.latex }), parseHTML: el => el.dataset.latex || '' },
        ...(inline ? { display: { default: false,
          parseHTML: el => el.dataset.display === 'true', renderHTML: attrs => attrs.display ? { 'data-display': 'true' } : {} } } : {}),
      };
    },
    parseHTML() { return [{ tag: tag + '[data-latex]' }]; },
    renderHTML({ node, HTMLAttributes }) { return [tag, HTMLAttributes, node.attrs.latex]; },
    addNodeView() {
      return ({ node, editor, getPos }) => {
        const dom = control(tag, inline ? 'note-math-inline' : 'note-math-block');
        const button = control('button', 'formula-button', '编辑公式');
        let popover, current;
        dom.append(button);
        button.addEventListener('click', () => {
          if (!editor.isEditable) return;
          popover = showFormula(button, current.attrs.latex, !inline || !!current.attrs.display,
            latex => setAttrs(editor, getPos, { latex }));
        });
        const update = next => {
          if (next.type !== node.type) return false;
          if (current?.attrs.latex !== next.attrs.latex || current?.attrs.display !== next.attrs.display) {
            if (!next.attrs.latex) button.textContent = '输入公式';
            else katex.render(next.attrs.latex, button, { displayMode: !inline || !!next.attrs.display, trust: false, throwOnError: false, strict: 'ignore' });
          }
          current = next;
          return true;
        };
        update(node);
        return contentView(dom, null, update, () => popover?.remove());
      };
    },
    addInputRules() {
      return [new InputRule({
        find: inline ? /(?<![$\\])\$([^\s$\n][^$\n]*?[^\s$\n]|[^\s$\n])\$$/ : /^\$\$(.+?)\$\$$/,
        handler: ({ state, range, match, commands }) => {
          if (state.selection.$from.parent.type.spec.code) return null;
          if (inline && isCurrencyFragment(match[1])) return null;
          commands.insertContentAt(range, { type: name, attrs: { latex: match[1] } });
        },
      })];
    },
  });
}

export const MathInline = math('mathInline', true);
export const MathBlock = math('mathBlock', false);

export function imageSource(value) {
  if (typeof value !== 'string') return '';
  if (/^data:image\/(?:png|jpeg|gif|webp|tiff|heic|heif);base64,/i.test(value)) return value;
  try {
    const url = new URL(value);
    if (url.protocol === 'https:' || (url.protocol === 'workfollow-note-asset:' && url.host === 'file')) return url.href;
  } catch { /* Relative image sources have no local base URL. */ }
  return '';
}

const imageAttrs = {
  align: { default: 'center', rendered: false },
  src: { default: '', rendered: false }, alt: { default: '', rendered: false },
  width: { default: null, rendered: false }, height: { default: null, rendered: false },
  ratio: { default: null, rendered: false }, caption: { default: null, rendered: false },
};
const readImage = element => element ? ({
  src: imageSource(element.getAttribute('src')), alt: element.getAttribute('alt') || '',
  width: Number(element.getAttribute('width')) || null, height: Number(element.getAttribute('height')) || null,
  caption: element.dataset.caption ?? null,
}) : false;
const imageDOM = node => ['img', { src: imageSource(node.attrs.src), alt: node.attrs.alt,
  ...(node.attrs.width ? { width: node.attrs.width } : {}), ...(node.attrs.height ? { height: node.attrs.height } : {}) }];

export const InlineImage = Node.create({
  name: 'inlineImage', inline: true, group: 'inline', atom: true, draggable: true,
  addAttributes() { return imageAttrs; },
  parseHTML() { return [{ tag: 'img[src]', getAttrs: readImage }]; },
  renderHTML({ node }) { return imageDOM(node); },
});

export const ImageBlock = Node.create({
  name: 'imageBlock', group: 'block', content: 'inline*', isolating: true, draggable: true,
  addOptions() { return { onPreview: () => {}, onReplace: () => {} }; },
  addAttributes() { return imageAttrs; },
  parseHTML() {
    return [{ tag: 'figure[data-type="noteImage"]', getAttrs: element => {
      const info = readImage(element.querySelector('img'));
      return info ? { ...info, align: element.dataset.align || 'center' } : false;
    }, contentElement: 'figcaption' }];
  },
  renderHTML({ node, HTMLAttributes }) {
    return ['figure', mergeAttributes(HTMLAttributes, { 'data-type': 'noteImage', 'data-align': node.attrs.align }), imageDOM(node), ['figcaption', {}, 0]];
  },
  addNodeView() {
    return ({ node, editor, getPos }) => {
      const dom = control('figure', 'note-image');
      const area = control('div', 'note-image-area');
      area.contentEditable = 'false';
      const image = control('img');
      const caption = control('figcaption');
      const tools = control('div', 'panel image-tools');
      const size = control('output', 'image-width');
      size.hidden = true;
      const alignment = [['left', '左对齐'], ['center', '居中'], ['right', '右对齐'], ['full', '撑满宽度']]
        .map(([value, label]) => iconButton(value, label, () => setAttrs(editor, getPos, { align: value })));
      const zoom = iconButton('zoom', '放大预览', () => this.options.onPreview(image));
      const replace = iconButton('replace', '替换图片', () => this.options.onReplace(getPos(), current.attrs.id));
      const remove = iconButton('trash', '删除图片', () => {
        const pos = getPos();
        if (typeof pos === 'number' && editor.isEditable) editor.commands.deleteRange({ from: pos, to: pos + current.nodeSize });
      });
      tools.append(...alignment, zoom, replace, remove);
      let current, resizing;
      function handle(side) {
        const grip = control('button', 'image-resize ' + side, side === 'left' ? '从左侧调整图片宽度' : '从右侧调整图片宽度');
        grip.addEventListener('pointerdown', event => {
          if (!editor.isEditable || current.attrs.align === 'full' || event.button !== 0) return;
          event.preventDefault();
          resizing = { x: event.clientX, width: image.getBoundingClientRect().width };
          dom.classList.add('is-resizing');
          grip.setPointerCapture(event.pointerId);
        });
        grip.addEventListener('pointermove', event => {
          if (!resizing) return;
          const delta = (event.clientX - resizing.x) * (side === 'left' ? -1 : 1) * (current.attrs.align === 'center' ? 2 : 1);
          const max = dom.clientWidth;
          const width = Math.round(Math.max(Math.min(max, 120), Math.min(max, resizing.width + delta)));
          resizing.next = width;
          area.style.width = width + 'px';
          size.value = width + ' px';
          size.hidden = false;
        });
        const finish = event => {
          if (!resizing) return;
          const width = resizing.next;
          resizing = undefined; dom.classList.remove('is-resizing'); size.hidden = true;
          if (event.type === 'pointerup' && width) setAttrs(editor, getPos, { width });
          else update(current);
        };
        grip.onpointerup = grip.onpointercancel = finish;
        return grip;
      }
      const handles = [handle('left'), handle('right')];
      area.append(image, tools, size, ...handles);
      dom.append(area, caption);
      const update = next => {
        if (next.type !== node.type) return false;
        current = next;
        const src = imageSource(next.attrs.src);
        if (image.getAttribute('src') !== src) { if (src) image.src = src; else image.removeAttribute('src'); }
        image.alt = next.attrs.alt;
        dom.dataset.align = ['left', 'center', 'right', 'full'].includes(next.attrs.align) ? next.attrs.align : 'center';
        if (!resizing) area.style.width = dom.dataset.align === 'full' ? '100%' : next.attrs.width ? next.attrs.width + 'px' : '';
        caption.dataset.placeholder = editor.isEditable ? '添加图注' : '';
        for (const [index, button] of alignment.entries()) {
          button.hidden = !editor.isEditable;
          button.ariaPressed = String(button === alignment[['left', 'center', 'right', 'full'].indexOf(dom.dataset.align)]);
        }
        replace.hidden = remove.hidden = !editor.isEditable;
        handles.forEach(grip => { grip.hidden = !editor.isEditable || dom.dataset.align === 'full'; });
        return true;
      };
      update(node);
      return contentView(dom, caption, update);
    };
  },
});

export const LegacyAsset = Node.create({
  name: 'legacyAsset', inline: true, group: 'inline', atom: true,
  addAttributes() {
    return { asset: { default: null }, drawing: { default: null }, alt: { default: '附件' } };
  },
  parseHTML() {
    return [{ tag: 'span[data-legacy-asset]', getAttrs: el => {
      try { return JSON.parse(el.dataset.legacyAsset); } catch { return false; }
    } }];
  },
  renderHTML({ node }) {
    const attrs = { 'data-legacy-asset': JSON.stringify(node.attrs), class: 'legacy-asset', title: node.attrs.alt };
    if (node.attrs.drawing?.previewPNG) {
      return ['span', attrs, ['img', { src: 'data:image/png;base64,' + node.attrs.drawing.previewPNG, alt: node.attrs.alt }]];
    }
    return ['span', attrs, node.attrs.alt];
  },
});
