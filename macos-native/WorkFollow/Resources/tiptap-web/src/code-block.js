import { mergeAttributes } from '@tiptap/core';
import CodeBlock from '@tiptap/extension-code-block';
import { Plugin, PluginKey } from '@tiptap/pm/state';
import { Decoration, DecorationSet } from '@tiptap/pm/view';
import { escapeHtml, highlightCode, normalizeLang } from '../../markdown-viewer/highlighter.js';
import { contentView, control, setAttrs } from './blocks.js';
import { paintCarousel, renderMermaid, showLightbox } from './previews.js';
import { icon, iconButton } from './icons.js';
import { createPopoverSelect } from './popover-select.js';

const languages = new Map(Object.entries({
  '': '纯文本', javascript: 'JavaScript', typescript: 'TypeScript', jsx: 'JSX', tsx: 'TSX',
  python: 'Python', swift: 'Swift', 'objective-c': 'Objective-C', bash: 'Shell', json: 'JSON',
  yaml: 'YAML', toml: 'TOML', html: 'HTML', css: 'CSS', scss: 'SCSS', xml: 'XML', sql: 'SQL',
  java: 'Java', kotlin: 'Kotlin', go: 'Go', rust: 'Rust', c: 'C', cpp: 'C++', php: 'PHP',
  ruby: 'Ruby', vue: 'Vue', graphql: 'GraphQL', dockerfile: 'Dockerfile', diff: 'Diff',
  markdown: 'Markdown', mermaid: 'Mermaid', carousel: 'Carousel',
}));
const commonLanguages = ['swift', 'typescript', 'python', 'bash', 'json', 'sql', 'mermaid'];
const aliases = { '': 'wenben text', swift: '苹果 pingguo', typescript: 'ts', javascript: 'js', python: 'py', bash: '终端 zhongduan shell sh zsh',
  sql: '数据库 shujuku', mermaid: '流程图 liuchengtu', json: '数据 shuju', markdown: 'md' };
const languageOptions = Array.from(new Set([...commonLanguages, ...languages.keys()])).map(value => ({
  value, label: languages.get(value), keywords: aliases[value],
}));
const previewLanguages = new Set(['mermaid', 'carousel']);
const highlightKey = new PluginKey('noteCodeHighlight');
const cachedHighlights = new WeakMap();

function highlightedRanges(node) {
  if (cachedHighlights.has(node)) return cachedHighlights.get(node);
  const ranges = [];
  const language = normalizeLang(node.attrs.language);
  if (language && !previewLanguages.has(language) && node.textContent) {
    const template = document.createElement('template');
    template.innerHTML = highlightCode(node.textContent, language);
    let start = 0;
    for (const line of template.content.querySelectorAll('.line')) {
      for (const token of line.childNodes) {
        const length = token.textContent.length;
        if (length && token instanceof HTMLElement && token.style.color) {
          ranges.push([start, start + length, token.getAttribute('style')]);
        }
        start += length;
      }
      start++;
    }
  }
  cachedHighlights.set(node, ranges);
  return ranges;
}

function decorations(doc) {
  const decos = [];
  doc.descendants((node, pos) => {
    if (node.type.name !== 'codeBlock') return true;
    if (node.attrs.lineNumbers) {
      let position = pos + 1;
      node.textContent.split('\n').forEach((line, index) => {
        const number = index + 1;
        decos.push(Decoration.widget(position, () => {
          const item = control('span', 'code-line-number');
          item.dataset.number = String(number); item.ariaHidden = 'true';
          return item;
        }, { side: -1, key: 'line-' + number }));
        position += line.length + 1;
      });
    }
    for (const [start, end, style] of highlightedRanges(node)) {
      decos.push(Decoration.inline(pos + 1 + start, pos + 1 + end, { class: 'code-token', style }));
    }
    return false;
  });
  return DecorationSet.create(doc, decos);
}

export function codeBlockExtension(copyText, composing, diagramAction) {
  return CodeBlock.extend({
    addAttributes() {
      return {
        ...this.parent?.(),
        language: {
          default: '',
          parseHTML: el => el.dataset.language || el.querySelector('code')?.className.match(/(?:^|\s)language-([^\s]+)/)?.[1] || '',
          renderHTML: attrs => ({ 'data-language': attrs.language || '' }),
        },
        filename: {
          default: '', parseHTML: el => el.dataset.filename || '',
          renderHTML: attrs => attrs.filename ? { 'data-filename': attrs.filename } : {},
        },
        lineNumbers: {
          default: false, parseHTML: el => el.dataset.lineNumbers === 'true',
          renderHTML: attrs => attrs.lineNumbers ? { 'data-line-numbers': 'true' } : {},
        },
        wrap: {
          default: false, parseHTML: el => el.dataset.wrap === 'true',
          renderHTML: attrs => attrs.wrap ? { 'data-wrap': 'true' } : {},
        },
        legacyLineIDs: { default: null, rendered: false },
      };
    },
    parseHTML() { return [{ tag: 'pre', preserveWhitespace: 'full' }]; },
    renderHTML({ node, HTMLAttributes }) {
      return ['pre', mergeAttributes(HTMLAttributes, { 'data-language': node.attrs.language || '' }),
        ['code', node.attrs.language ? { class: 'language-' + node.attrs.language } : {}, 0]];
    },
    addProseMirrorPlugins() {
      return [...(this.parent?.() ?? []), new Plugin({
        key: highlightKey,
        state: {
          init: (_, state) => decorations(state.doc),
          apply(tr, old) {
            if (tr.getMeta(highlightKey) || (tr.docChanged && !composing())) return decorations(tr.doc);
            return tr.docChanged ? old.map(tr.mapping, tr.doc) : old;
          },
        },
        props: {
          decorations(state) {
            const highlighted = highlightKey.getState(state);
            const { $head } = state.selection;
            if ($head.parent.type.name !== 'codeBlock') return highlighted;
            return highlighted.add(state.doc, [
              Decoration.node($head.before(), $head.after(), { class: 'code-has-caret' }),
            ]);
          },
        },
      })];
    },
    addNodeView() {
      return ({ node, editor, getPos }) => {
        const dom = control('figure', 'note-code');
        const toolbar = control('div', 'code-tools');
        toolbar.contentEditable = 'false';
        let current, mode = 'code', renderID = 0, timer, copyTimer, lastPaint;
        const language = createPopoverSelect({ label: '代码语言', className: 'code-language',
          search: '搜索语言', options: () => languages.has(currentLanguage()) ? languageOptions :
            [...languageOptions, { value: currentLanguage(), label: currentLanguage() }],
          onSelect: value => setAttrs(editor, getPos, { language: value }) });
        const filename = control('input', 'code-filename', '代码文件名');
        filename.placeholder = '文件名';
        filename.spellcheck = false;
        filename.onblur = () => {
          if (filename.value.trim() !== current.attrs.filename) setAttrs(editor, getPos, { filename: filename.value.trim() });
        };
        filename.onkeydown = event => {
          if (event.isComposing || event.keyCode === 229) return;
          if (event.key === 'Enter') { event.preventDefault(); filename.blur(); }
          if (event.key === 'Escape') { filename.value = current.attrs.filename; filename.blur(); }
        };
        const zoom = iconButton('zoom', '放大查看图表', () => {
          const svg = preview.querySelector('svg');
          if (svg) showLightbox(svg);
        }, 'icon code-zoom');
        const toggle = iconButton('eye', '仅看预览', () => changeMode(mode === 'preview' ? 'code' : 'preview'), 'icon code-toggle');
        const split = iconButton('split', '分栏实时预览', () => changeMode(mode === 'split' ? 'preview' : 'split'), 'icon code-split');
        const lineNumbers = iconButton('numbers', '代码行号', () => setAttrs(editor, getPos, { lineNumbers: !current.attrs.lineNumbers }));
        const wrap = iconButton('wrap', '自动换行', () => setAttrs(editor, getPos, { wrap: !current.attrs.wrap }));
        const copy = iconButton('copy', '复制源码', () => {
          copyText(current.textContent);
          copy.innerHTML = icon('check');
          clearTimeout(copyTimer);
          copyTimer = setTimeout(() => { copy.innerHTML = icon('copy'); }, 1100);
        }, 'icon code-copy');
        const copyGraph = iconButton('image', '复制图表图片', () => copyDiagram());
        const exportGraph = iconButton('download', '导出 SVG', () => {
          const svg = preview.querySelector('svg');
          if (svg) diagramAction?.('saveSVG', svg.outerHTML, current.attrs.filename);
        });
        const pre = control('pre');
        const code = control('code');
        pre.append(code);
        const preview = control('div', 'code-preview');
        preview.contentEditable = 'false';
        const panes = control('div', 'code-panes');
        panes.append(pre, preview);
        const actions = control('div', 'code-actions');
        actions.append(toggle, split, lineNumbers, wrap, zoom, copyGraph, exportGraph, copy);
        toolbar.append(language.button, filename, actions);
        dom.append(toolbar, panes);

        function currentLanguage() { return normalizeLang(current?.attrs.language); }
        function changeMode(next) {
          if (!editor.isEditable && next !== 'preview') return;
          mode = next;
          layout();
          if (mode !== 'code') paint();
          else editor.commands.focus(getPos() + 1);
        }
        function layout() {
          const lang = currentLanguage();
          const canPreview = previewLanguages.has(lang);
          dom.dataset.language = lang;
          dom.dataset.mode = mode;
          dom.dataset.wrap = String(current.attrs.wrap);
          dom.dataset.lineNumbers = String(current.attrs.lineNumbers);
          pre.hidden = canPreview && mode === 'preview';
          preview.hidden = !canPreview || mode === 'code';
          const showGraph = lang === 'mermaid' && mode !== 'code';
          zoom.hidden = copyGraph.hidden = exportGraph.hidden = !showGraph;
          toggle.hidden = split.hidden = !canPreview;
          toggle.title = toggle.ariaLabel = mode === 'preview' ? '编辑源码' : (lang === 'mermaid' ? '仅看图表' : '仅看轮播');
          toggle.innerHTML = icon(mode === 'preview' ? 'code' : 'eye');
          toggle.ariaPressed = String(mode === 'preview');
          split.ariaPressed = String(mode === 'split');
          lineNumbers.ariaPressed = String(current.attrs.lineNumbers);
          wrap.ariaPressed = String(current.attrs.wrap);
          lineNumbers.disabled = wrap.disabled = !editor.isEditable;
          filename.readOnly = !editor.isEditable;
        }
        function paint() {
          if (mode === 'code' || !previewLanguages.has(currentLanguage())) return;
          const source = current.textContent;
          const lang = currentLanguage();
          const dark = document.documentElement.dataset.appearance === 'dark';
          if (lastPaint?.source === source && lastPaint?.lang === lang && (lang !== 'mermaid' || lastPaint.dark === dark)) return;
          lastPaint = { source, lang, dark };
          const id = ++renderID;
          if (lang === 'carousel') {
            paintCarousel(preview, source, Number(preview.dataset.index) || 0);
            return;
          }
          preview.dataset.index = '0';
          if (!source.trim()) {
            if (!preview.querySelector('svg')) preview.textContent = '输入 Mermaid 源码后显示图表';
            return;
          }
          if (!preview.querySelector('svg')) preview.textContent = '正在渲染…';
          renderMermaid(source, dark).then(svg => {
            if (id !== renderID) return;
            preview.innerHTML = svg;
            preview.classList.add('note-diagram');
            delete preview.dataset.invalid;
          }, () => {
            if (id !== renderID) return;
            if (!preview.querySelector('svg')) preview.textContent = 'Mermaid 语法有误';
            else preview.dataset.invalid = 'true';
          });
        }
        function copyDiagram() {
          const svg = preview.querySelector('svg');
          if (!svg) return;
          const bounds = svg.viewBox.baseVal;
          const width = Math.max(1, bounds.width || svg.clientWidth), height = Math.max(1, bounds.height || svg.clientHeight);
          const clone = svg.cloneNode(true);
          clone.setAttribute('width', String(width)); clone.setAttribute('height', String(height));
          const bitmap = new Image();
          const blob = URL.createObjectURL(new Blob([new XMLSerializer().serializeToString(clone)], { type: 'image/svg+xml' }));
          bitmap.onload = () => {
            URL.revokeObjectURL(blob);
            const surface = document.createElement('canvas');
            const scale = Math.min(2, 8192 / Math.max(width, height));
            surface.width = Math.max(1, Math.round(width * scale));
            surface.height = Math.max(1, Math.round(height * scale));
            const context = surface.getContext('2d');
            if (!context) return;
            context.drawImage(bitmap, 0, 0, surface.width, surface.height);
            diagramAction?.('copyPNG', surface.toDataURL('image/png').split(',')[1]);
          };
          bitmap.onerror = () => URL.revokeObjectURL(blob);
          bitmap.src = blob;
        }
        const appearanceChanged = () => { if (currentLanguage() === 'mermaid') paint(); };
        document.addEventListener('noteappearance', appearanceChanged);
        const update = next => {
          if (next.type !== node.type) return false;
          const lang = normalizeLang(next.attrs.language);
          const langChanged = !current || currentLanguage() !== lang;
          const sourceChanged = current?.textContent !== next.textContent;
          current = next;
          if (langChanged) {
            ++renderID;
            clearTimeout(timer);
            mode = previewLanguages.has(lang) && next.textContent.trim().length > 0 ? 'preview' : 'code';
            preview.classList.remove('note-diagram');
            preview.replaceChildren();
            lastPaint = undefined;
            language.set(lang);
          }
          language.button.disabled = !editor.isEditable;
          if (document.activeElement !== filename) filename.value = current.attrs.filename;
          layout();
          if (langChanged) paint();
          else if (sourceChanged && mode !== 'code') {
            clearTimeout(timer);
            timer = setTimeout(paint, 150);
          }
          return true;
        };
        update(node);
        return contentView(dom, code, update, () => {
          ++renderID;
          language.close();
          clearTimeout(timer); clearTimeout(copyTimer);
          document.removeEventListener('noteappearance', appearanceChanged);
        });
      };
    },
  });
}

export function refreshCodeColors(editor) {
  editor.view.dispatch(editor.state.tr.setMeta(highlightKey, true).setMeta('addToHistory', false));
}
