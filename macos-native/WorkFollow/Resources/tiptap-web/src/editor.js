import { Editor, Extension, Node, Mark, mergeAttributes } from '@tiptap/core';
import StarterKit from '@tiptap/starter-kit';
import BubbleMenu, { BubbleMenuView } from '@tiptap/extension-bubble-menu';
import Highlight from '@tiptap/extension-highlight';
import Link from '@tiptap/extension-link';
import Placeholder from '@tiptap/extension-placeholder';
import Table from '@tiptap/extension-table';
import TableCell from '@tiptap/extension-table-cell';
import TableHeader from '@tiptap/extension-table-header';
import TableRow from '@tiptap/extension-table-row';
import TaskItem from '@tiptap/extension-task-item';
import TaskList from '@tiptap/extension-task-list';
import TextStyle from '@tiptap/extension-text-style';
import Underline from '@tiptap/extension-underline';
import { Decoration, DecorationSet } from '@tiptap/pm/view';
import { DOMParser as ProseMirrorParser, DOMSerializer, Fragment, Slice } from '@tiptap/pm/model';
import { closeHistory, isHistoryTransaction, redoDepth, undoDepth } from '@tiptap/pm/history';
import { EditorState, Plugin, PluginKey, Selection, TextSelection } from '@tiptap/pm/state';
import DOMPurify from 'dompurify';
import 'katex/dist/katex.min.css';
import 'tippy.js/dist/tippy.css';
import 'tippy.js/animations/shift-away.css';
import './editor.css';
import { Callout, Toggle, MathInline, MathBlock, ImageBlock, InlineImage, LegacyAsset, imageSource } from './blocks.js';
import { codeBlockExtension, refreshCodeColors } from './code-block.js';
import { showLightbox } from './previews.js';
import { markdownDOM, looksLikeMarkdown, toMarkdown } from './markdown.js';
import { createMenus } from './menus.js';
import { placePopover } from './popover-select.js';
import { bodyStart, moveParagraph, pasteMatchingStyle, noteInputRules, noteRuleEnter, noteHeadingEnter, leadingParagraphKey, leadingParagraphDecoration, editorIndent, indentCode, indentableBackspaceOrEnter, serializeClipboardText, listItemMarkerAttrs, normalizePastedTableHTML, tsvToMarkdownTable } from './editing.js';
import { createLinkPreview } from './link-preview.js';
import { findTable } from '@tiptap/pm/tables';
import { findPlugin, createFindReplace } from './find-replace.js';
import { createSourceMode } from './source-mode.js';
import { notePresentation } from './presentation.js';
import { tones, toneAttribute, isLightHex } from './colors.js';
import { WikiLink, FileCard, Bookmark, DateChip, InlineTag, createWorkflow } from './workflow.js';
import { createAIWriting } from './ai-selection.js';
import { createInlineAI, inlineAIPlugin } from './inline-ai.js';
import { exportDocument } from './export.js';
import { sectionFoldingPlugin, revealSection, paragraphFocusPlugin, setParagraphFocus } from './section-folding.js';
import { Column, Columns } from './columns.js';
import { multiBlockPlugin, selectBlocks } from './multi-select.js';
import { icon } from './icons.js';
import { patchTaskReminder, recordTaskReference, refreshTaskChecklist, syncTaskChecklist, taskChecklistPlugin, taskReferenceChanges } from './task-editing.js';

const canvas = document.getElementById('canvas');
const page = document.getElementById('page');
const outline = document.getElementById('outline');
const formatBar = document.getElementById('format-bar');
const noteStates = new Map();
const noteScrolls = new Map();
const assets = new Map();
let editor, session, revision = 0, saveTimer, composingText = false, settlingComposition = false;
let outlineObserver, pendingScroll, outlineScrollFrame, outlineEntries = [], outlineProgressFill, outlineJumpTimer, lastOutlineSignature = '';
let hScrollFrame, lastHScrollKey = '';
let typewriterFrame;
let opening = false, historyTimer, lastHistory, revealTimer, bubbleView;
let compact, lastHeight, caretFrame;
let nativeNoteToolbar = false, lastFormatState, lastFormatPalette;
const taskMode = () => compact?.taskMode === true;
const allowsAI = () => !compact || compact.aiSelection;
const nativeToolbar = () => compact ? !!compact.nativeToolbar : nativeNoteToolbar;
const busy = () => composingText || settlingComposition || !!editor?.view.composing;
const bridge = window.webkit?.messageHandlers?.tipTapNotes;
const post = data => bridge?.postMessage(data);
let requestID = 0;
const presentation = notePresentation({ canvas, send: (type, payload) => {
  if (session) post({ type, token: session.token, ...payload });
} });
const leafText = node => node.type.name === 'inlineTag' ? '#' + node.attrs.name :
  node.attrs.title || node.attrs.name || node.attrs.date || '';
const visibleText = () => editor.state.doc.textBetween(0, editor.state.doc.content.size, ' ', leafText);
const isBodyEmpty = () => {
  const doc = editor?.state.doc;
  return !!doc && doc.childCount === (compact ? 1 : 2) && doc.lastChild.type.name === 'paragraph' && doc.lastChild.content.size === 0;
};

const compactSizeObserver = new ResizeObserver(measureCompact);
const compactScrollObserver = new MutationObserver(() => {
  if (!session || !compact?.contentSized) return;
  measureCompact();
  const rects = [...document.querySelectorAll('[data-scrollable="true"]')].flatMap(element => {
    const { x, y, width, height } = element.getBoundingClientRect();
    return height > 0 ? [[x, y, width, height]] : [];
  });
  post({ type: 'scrollRegions', token: session.token, rects });
});

function measureCompact() {
  if (!session || !compact?.contentSized) return;
  const bottom = canvas.getBoundingClientRect().bottom;
  const panels = document.querySelectorAll('#menus > .panel:not([hidden])');
  const height = Math.ceil(Math.max(bottom, ...[...panels].map(panel => panel.getBoundingClientRect().bottom + 8)));
  if (height === lastHeight) return;
  lastHeight = height;
  post({ type: 'height', token: session.token, height });
}

function applyCompact(options) {
  compact = options;
  const root = document.documentElement;
  root.dataset.mode = 'compact';
  root.dataset.contentSized = String(options.contentSized);
  root.dataset.toolbar = String(!options.nativeToolbar && options.toolbar);
  root.dataset.taskMode = String(!!options.taskMode);
  root.dataset.taskAI = String(!!options.aiSelection);
  root.style.setProperty('--compact-spacing', options.paragraphSpacing + 'px');
  if (options.contentSized) {
    compactSizeObserver.observe(canvas);
    compactSizeObserver.observe(formatBar);
    compactScrollObserver.observe(document.getElementById('menus'), { subtree: true, childList: true,
      attributes: true, attributeFilter: ['hidden', 'data-scrollable', 'style'] });
    measureCompact();
  } else {
    compactSizeObserver.disconnect();
    compactScrollObserver.disconnect();
  }
}

function compactCaret() {
  if (!compact?.contentSized || !editor?.view.hasFocus() || busy()) return;
  cancelAnimationFrame(caretFrame);
  caretFrame = requestAnimationFrame(() => {
    if (!session || !editor.view.hasFocus() || busy()) return;
    const { top, bottom } = editor.view.coordsAtPos(editor.state.selection.head);
    post({ type: 'caret', token: session.token, top, bottom });
  });
}

function compactKeys(view, event) {
  if (!compact || !editor.isEditable || !session) return false;
  if (event.key === 'Escape' && compact.dismissOnEscape) {
    post({ type: 'escape', token: session.token });
    return true;
  }
  if (!compact.titleHandoff || event.key !== 'ArrowLeft' || event.shiftKey || event.metaKey || event.altKey || event.ctrlKey) return false;
  const { selection, doc } = view.state;
  if (!selection.empty || !selection.$from.parent.isTextblock || selection.from !== Selection.atStart(doc).from) return false;
  post({ type: 'leftEdge', token: session.token });
  return true;
}
const workflow = createWorkflow({ getEditor: () => editor, getSession: () => session, taskMode, busy, post });
const inlineAI = createInlineAI({ getEditor: () => editor, getSession: () => session, getRevision: () => revision, busy, post });
const aiWriting = createAIWriting({ getEditor: () => editor, getSession: () => session, getRevision: () => revision,
  canWrite: () => !busy() && !sourceMode.active(), post,
  onCapture: (selection, intent) => taskMode() ? ++requestID : inlineAI.open(selection, intent) });
let taskSelection;

function createTasks() {
  if (compact || !session || !editor?.isEditable || busy() || sourceMode.active()) return false;
  const { doc, selection } = editor.state;
  if (!(selection instanceof TextSelection) || selection.empty) return false;
  const text = doc.textBetween(selection.from, selection.to, '\n', leafText).trim();
  if (!text) return false;
  let blockID;
  for (let depth = selection.$from.depth; depth > 0 && !blockID; depth--) {
    blockID = selection.$from.node(depth).attrs.id;
  }
  const coords = editor.view.coordsAtPos(selection.to);
  const rect = { x: coords.left, y: coords.top, width: Math.max(1, coords.right - coords.left), height: Math.max(16, coords.bottom - coords.top) };
  taskSelection = { doc, end: selection.to, request: ++requestID };
  post({ type: 'createTasks', token: session.token, request: taskSelection.request, text, blockID: blockID || '', rect });
  return true;
}

function selectionTaskResult({ token, request, item }) {
  const selected = taskSelection;
  if (!selected || token !== session?.token || request !== selected.request) return false;
  taskSelection = undefined;
  if (!item?.href || selected.doc !== editor.state.doc) return false;
  document.querySelector('.note-task-link-offer')?.remove();
  const offer = document.createElement('button');
  offer.type = 'button'; offer.className = 'panel note-task-link-offer'; offer.textContent = '插入任务链接';
  offer.onmousedown = event => event.preventDefault();
  offer.onclick = () => {
    offer.remove();
    if (token !== session?.token || !editor.isEditable || selected.doc !== editor.state.doc || busy()) return;
    editor.chain().focus().insertContentAt(selected.end, [
      { type: 'text', text: ' ' }, { type: 'wikiLink', attrs: item },
    ]).run();
  };
  document.getElementById('menus').append(offer);
  placePopover(offer, editor.view.coordsAtPos(selected.end));
  setTimeout(() => offer.remove(), 6500);
  return true;
}

function unlinkInlineTags(names) {
  const removed = new Set(names);
  const { state } = editor;
  const tr = state.tr;
  state.doc.descendants((node, pos) => {
    if (node.type.name === 'inlineTag' && removed.has(node.attrs.name)) {
      const start = tr.mapping.map(pos);
      tr.replaceWith(start, start + node.nodeSize, state.schema.text('#' + node.attrs.name, node.marks));
    }
  });
  if (tr.docChanged) editor.view.dispatch(tr);
  return true;
}

const NoteDocument = Node.create({ name: 'doc', topNode: true, content: 'noteTitle block+' });
const NoteTitle = Node.create({
  name: 'noteTitle', content: 'inline*', defining: true,
  parseHTML() { return [{ tag: 'h1[data-note-title]', priority: 70 }]; },
  renderHTML({ HTMLAttributes }) {
    return ['h1', mergeAttributes(HTMLAttributes, { 'data-note-title': 'true' }), 0];
  },
});
const LegacyStyle = Mark.create({
  name: 'legacyStyle',
  addAttributes() {
    return { values: {
      default: null, parseHTML: element => {
        try { return JSON.parse(element.dataset.legacyStyle); } catch { return null; }
      },
      renderHTML: attrs => {
        const values = attrs.values || {};
        const result = { 'data-legacy-style': JSON.stringify(values), class: values.caption ? 'legacy-caption' : values.muted ? 'legacy-muted' : '' };
        if (values.ink === 'accent' || values.ink === 'danger') result.style = 'color:var(--' + values.ink + ')';
        const customInk = typeof values.ink === 'string' && values.ink.match(/^argb:(\d{1,10})$/);
        if (customInk) {
          const color = Number(customInk[1]);
          const channels = [(color >>> 16) & 255, (color >>> 8) & 255, color & 255, (color >>> 24) / 255];
          result.style = 'color:rgba(' + channels.join(',') + ')';
        }
        return result;
      },
    } };
  },
  parseHTML() { return [{ tag: 'span[data-legacy-style]', priority: 60 }]; },
  renderHTML({ HTMLAttributes }) { return ['span', HTMLAttributes, 0]; },
});

const indentAttribute = {
  default: null,
  keepOnSplit: true,
  parseHTML: element => {
    const value = Number(element.dataset.indent);
    return Number.isInteger(value) && value >= 1 && value <= 6 ? value : null;
  },
  renderHTML: attrs => {
    const value = Number(attrs.nativeIndent);
    return Number.isInteger(value) && value >= 1 && value <= 6
      ? { 'data-indent': String(value), style: '--indent:' + value }
      : {};
  },
};
const alignments = new Set(['left', 'center', 'right', 'justify']);
const alignmentAttribute = {
  default: null,
  parseHTML: element => element.dataset.align ?? element.style.textAlign ?? null,
  renderHTML: attrs => alignments.has(attrs.align) ? { 'data-align': attrs.align, style: 'text-align:' + attrs.align } : {},
};
const idTypes = [
  'noteTitle', 'paragraph', 'heading', 'horizontalRule', 'codeBlock', 'callout', 'toggle', 'blockquote',
  'bulletList', 'orderedList', 'taskList',
  'mathBlock', 'mathInline', 'imageBlock', 'inlineImage', 'table', 'wikiLink', 'fileCard', 'bookmark', 'columns',
];
const idSet = new Set(idTypes);
const blockIDs = new PluginKey('noteBlockIDs');
const blockReveal = new PluginKey('noteBlockReveal');
const revealPlugin = new Plugin({
  key: blockReveal,
  state: {
    init: () => DecorationSet.empty,
    apply(tr, previous) {
      const range = tr.getMeta(blockReveal);
      if (range === null) return DecorationSet.empty;
      if (range) return DecorationSet.create(tr.doc, [Decoration.node(range.from, range.to, { class: 'note-block-revealed' })]);
      return tr.docChanged ? previous.map(tr.mapping, tr.doc) : previous;
    },
  },
  props: { decorations: state => blockReveal.getState(state) },
});

function blockChrome(doc) {
  const decorations = [];
  doc.descendants((node, pos) => {
    if (Object.hasOwn(tones, node.attrs.bg)) {
      decorations.push(Decoration.node(pos, pos + node.nodeSize, { 'data-block-bg': node.attrs.bg }));
    }
    if (node.type.name === 'listItem') {
      const marker = listItemMarkerAttrs(node, tones);
      if (marker) decorations.push(Decoration.node(pos, pos + node.nodeSize, marker));
    }
  });
  return DecorationSet.create(doc, decorations);
}

const NoteAttributes = Extension.create({
  name: 'noteAttributes',
  addGlobalAttributes() {
    return [
      { types: idTypes, attributes: { id: { default: null,
        parseHTML: element => element.dataset.noteId || null,
        renderHTML: attrs => attrs.id ? { 'data-note-id': attrs.id } : {},
      } } },
      { types: ['paragraph', 'heading'], attributes: {
        nativeIndent: indentAttribute,
        legacyChecklist: { default: null, keepOnSplit: false, rendered: false },
        align: alignmentAttribute,
      } },
      { types: ['bulletList', 'orderedList', 'taskList'], attributes: {
        nativeIndent: indentAttribute,
      } },
      { types: ['noteTitle'], attributes: {
        nativeIndent: { default: null, keepOnSplit: false, rendered: false },
        legacyChecklist: { default: null, keepOnSplit: false, rendered: false },
        align: alignmentAttribute,
      } },
      { types: ['paragraph'], attributes: { bodySize: {
        default: null, parseHTML: element => element.dataset.bodySize || null,
        renderHTML: attrs => ['12', '16', '18'].includes(attrs.bodySize) ? { 'data-body-size': attrs.bodySize } : {},
      } } },
      { types: idTypes.filter(name => !['noteTitle', 'mathInline', 'inlineImage', 'wikiLink'].includes(name)), attributes: {
        bg: {
          default: null,
          parseHTML: el => Object.hasOwn(tones, el.dataset.blockBg) ? el.dataset.blockBg : null,
          renderHTML: attrs => Object.hasOwn(tones, attrs.bg) ? { 'data-block-bg': attrs.bg } : {},
        },
      } },
      { types: ['tableCell', 'tableHeader'], attributes: { align: alignmentAttribute,
        backgroundColor: {
          default: null,
          parseHTML: el => Object.hasOwn(tones, el.dataset.cellBg) ? el.dataset.cellBg : null,
          renderHTML: attrs => Object.hasOwn(tones, attrs.backgroundColor) ? { 'data-cell-bg': attrs.backgroundColor } : {},
        },
      } },
      { types: ['highlight'], attributes: {
        tone: toneAttribute('highlight-tone'),
        contrast: {
          default: null,
          parseHTML: () => null,
          renderHTML: attrs => !attrs.tone && attrs.color
            ? { 'data-highlight-contrast': isLightHex(attrs.color) ? 'dark' : 'light' } : {},
        },
      } },
      { types: ['textStyle'], attributes: {
        tone: toneAttribute('ink-tone'),
        color: {
          default: null,
          parseHTML: el => el.style.color || null,
          renderHTML: attrs => attrs.color && CSS.supports('color', attrs.color) ? { style: 'color:' + attrs.color } : {},
        },
      } },
    ];
  },
  addProseMirrorPlugins() {
    return [new Plugin({
      key: blockIDs,
      state: { init: (_, state) => blockChrome(state.doc), apply: (tr, old) => tr.docChanged ? blockChrome(tr.doc) : old },
      props: { decorations: state => blockIDs.getState(state) },
      appendTransaction(transactions, _, state) {
        if (!transactions.some(tr => tr.docChanged) || busy()) return null;
        const seen = new Set(), tr = state.tr;
        state.doc.descendants((node, pos) => {
          if (!idSet.has(node.type.name)) return;
          const id = node.attrs.id;
          if (id && !seen.has(id)) seen.add(id);
          else tr.setNodeMarkup(pos, undefined, { ...node.attrs, id: newID() }, node.marks);
        });
        return tr.docChanged ? tr : null;
      },
    })];
  },
});

function newID() {
  return crypto.randomUUID();
}

function assignIDs(json, seen = new Set()) {
  if (idSet.has(json.type)) {
    const attrs = json.attrs ??= {};
    if (!attrs.id || seen.has(attrs.id)) attrs.id = newID();
    seen.add(attrs.id);
  }
  for (const child of json.content ?? []) assignIDs(child, seen);
  return json;
}

function copyText(text) {
  if (bridge) post({ type: 'copy', text });
  else navigator.clipboard?.writeText(text).catch(() => {});
}

function copyNoteMarkdown(blocks) {
  const { doc, selection } = editor.state;
  const content = blocks ? Fragment.fromArray(blocks) : selection.empty ? doc.content : selection.content().content;
  copyText(toMarkdown(doc.copy(content), {}, { sourceMode: true }));
}

const menus = createMenus({
  busy, noteActions: () => !compact, taskMode, allowsAI,
  taskCommand: command => { if (session) post({ type: 'taskCommand', token: session.token, command }); },
  importImage: position => beginImage(position),
  importFiles: position => beginFiles(position),
  openLink: url => post({ type: 'openLink', url }),
  blockLink: id => { if (session && !compact) copyText('workfollow://note/' + session.id + '?block=' + id); },
  aiSelection: intent => aiWriting.capture(intent), createTasks, insertDate: workflow.openDate,
  copySelection: () => {
    const { selection } = editor.state;
    copyText(serializeClipboardText(selection.content(), editor.view, leafText));
  },
  copyText,
  copyMarkdown: copyNoteMarkdown,
  pastePlain: () => { if (session) post({ type: 'pastePlain', token: session.token }); },
  onRecentColors: items => { if (session) post({ type: 'rememberPalette', token: session.token, items }); },
  nativeToolbar,
  onFormatState(state) {
    if (!session || opening) return;
    const key = JSON.stringify([session.token, state]);
    if (key === lastFormatState) return;
    lastFormatState = key;
    post({ type: 'formatState', token: session.token, state });
  },
  refreshBubble: () => { if (editor) bubbleView?.update(editor.view); },
});

function postFormatPalette() {
  if (!session || opening || !nativeToolbar()) return;
  const root = document.documentElement;
  const key = session.token + ':' + root.dataset.appearance;
  if (key === lastFormatPalette) return;
  lastFormatPalette = key;
  const style = getComputedStyle(root);
  const palette = Object.entries(tones).map(([id, tone]) => ({
    id, title: tone.title, ink: style.getPropertyValue('--ink-' + id).trim() || tone.ink,
    highlight: style.getPropertyValue('--tone-' + id).trim() || tone.fill,
  }));
  post({ type: 'formatPalette', token: session.token, palette });
}

function scheduleSave() {
  clearTimeout(saveTimer);
  if (busy()) return;
  const delay = compact ? 80 : (editor.state.doc.content.size > 4000 ? 320 : 180);
  saveTimer = setTimeout(() => {
    if (!session || !editor.isEditable) return;
    post({ type: 'change', ...snapshot(session.token) });
    if (!compact) {
      outlineSchedule();
      presentation.render(visibleText(), !editor.isEditable, isBodyEmpty());
      scheduleHorizontalScrollRegions();
    }
  }, delay);
}

function outgoingState() {
  if (!session || !editor) return;
  noteStates.delete(session.id);
  noteStates.set(session.id, editor.state);
  if (noteStates.size > 8) noteStates.delete(noteStates.keys().next().value);
  noteScrolls.delete(session.id);
  noteScrolls.set(session.id, page.scrollTop);
  if (noteScrolls.size > 50) noteScrolls.delete(noteScrolls.keys().next().value);
}

function setAppearance(dark) {
  const value = dark ? 'dark' : 'light';
  if (document.documentElement.dataset.appearance === value) return;
  document.documentElement.dataset.appearance = value;
  document.dispatchEvent(new Event('noteappearance'));
  postFormatPalette();
}

const outlineSizeObserver = new ResizeObserver(updateOutlineLayout);

function updateOutlineLayout() {
  if (outline.hidden || !editor) return;
  const gutter = outline.getBoundingClientRect().left - editor.view.dom.getBoundingClientRect().right;
  outline.classList.toggle('in-gutter', outline.dataset.mode !== 'mini' && document.documentElement.dataset.surface !== 'floating'
    && window.innerWidth >= 1080 && gutter >= 14);
}

function applyPresentation(options, readOnly) {
  nativeNoteToolbar = !!options?.nativeToolbar;
  presentation.apply(options, readOnly);
  outline.dataset.mode = options?.outlineMode === 'mini' ? 'mini' : 'fixed';
  updateOutlineLayout();
  document.documentElement.dataset.focusMode = String(!!options?.focusMode && !readOnly);
  document.documentElement.dataset.typewriter = String(!!options?.typewriter && !readOnly);
  setParagraphFocus(editor.view, !!options?.focusMode && !readOnly);
}

function centerTypingLine() {
  if (document.documentElement.dataset.typewriter !== 'true' || !editor.isEditable ||
      !editor.view.hasFocus() || !editor.state.selection.empty) return;
  cancelAnimationFrame(typewriterFrame);
  typewriterFrame = requestAnimationFrame(() => {
    if (!session || busy() || !editor.view.hasFocus() || sourceMode.active()) return;
    const caret = editor.view.coordsAtPos(editor.state.selection.head);
    const delta = caret.top - (page.getBoundingClientRect().top + page.clientHeight * .42);
    if (Math.abs(delta) >= 10) page.scrollTo({ top: page.scrollTop + delta,
      behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth' });
  });
}

function showOutline(visible) {
  outline.hidden = !visible;
  if (!visible) {
    outlineSizeObserver.disconnect();
    outlineObserver?.disconnect();
    outlineEntries = [];
    lastOutlineSignature = '';
  } else if (editor) {
    lastOutlineSignature = '';
    outlineSizeObserver.observe(page);
    outlineSizeObserver.observe(editor.view.dom);
    updateOutlineLayout();
    rebuildOutline();
  }
}

function updateOutlineActive() {
  if (outline.hidden || !outlineEntries.length) return;
  const pageRect = page.getBoundingClientRect();
  const threshold = pageRect.top + 96;
  let active = outlineEntries[0];
  for (const entry of outlineEntries) {
    if (!entry.element.isConnected) continue;
    if (entry.element.getBoundingClientRect().top <= threshold) active = entry;
    else break;
  }
  const previous = outline.querySelector('button[aria-current="location"]');
  if (previous !== active.button) {
    previous?.removeAttribute('aria-current');
    active.button.setAttribute('aria-current', 'location');
    if (outline.dataset.mode !== 'mini' && !outline.matches(':hover')) {
      active.button.scrollIntoView({ block: 'nearest' });
    }
  }
  if (outlineProgressFill) {
    const maxScroll = Math.max(1, page.scrollHeight - page.clientHeight);
    const ratio = Math.max(0, Math.min(1, page.scrollTop / maxScroll));
    outlineProgressFill.style.transform = `scaleX(${ratio.toFixed(4)})`;
  }
}

function scheduleOutlineSpy() {
  if (outline.hidden || !outlineEntries.length) return;
  cancelAnimationFrame(outlineScrollFrame);
  outlineScrollFrame = requestAnimationFrame(updateOutlineActive);
}

page.addEventListener('scroll', scheduleOutlineSpy, { passive: true });
page.addEventListener('scroll', scheduleHorizontalScrollRegions, { passive: true });
canvas.addEventListener('scroll', scheduleHorizontalScrollRegions, { capture: true, passive: true });
window.addEventListener('resize', scheduleHorizontalScrollRegions, { passive: true });

function reportHorizontalScrollRegions() {
  if (compact || !session) return;
  const candidates = canvas.querySelectorAll('.tableWrapper, pre, .carousel-track, .note-columns');
  if (!candidates.length) {
    if (lastHScrollKey === '[]') return;
    lastHScrollKey = '[]';
    post({ type: 'horizontalScrollRegions', token: session.token, regions: [] });
    return;
  }
  const regions = [];
  for (const el of candidates) {
    const overflow = el.scrollWidth - el.clientWidth;
    if (overflow <= 2) continue;
    const rect = el.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0 || rect.bottom < 0 || rect.top > window.innerHeight) continue;
    regions.push([
      Math.round(rect.left), Math.round(rect.top), Math.round(rect.width), Math.round(rect.height),
      el.scrollLeft > 1 ? 1 : 0,
      el.scrollLeft < overflow - 1 ? 1 : 0,
    ]);
  }
  const key = JSON.stringify(regions);
  if (key === lastHScrollKey) return;
  lastHScrollKey = key;
  post({ type: 'horizontalScrollRegions', token: session.token, regions });
}

function scheduleHorizontalScrollRegions() {
  if (compact || !session) return;
  cancelAnimationFrame(hScrollFrame);
  hScrollFrame = requestAnimationFrame(reportHorizontalScrollRegions);
}

function rebuildOutline() {
  if (!editor || outline.hidden) return;
  outlineObserver?.disconnect();
  const collected = [];
  editor.state.doc.descendants((node, pos) => {
    if (node.type.name !== 'heading' || !node.textContent.trim()) return;
    const element = editor.view.nodeDOM(pos);
    if (!element) return;
    collected.push({ element, pos, level: Math.min(node.attrs.level, 4) - 1, text: node.textContent });
  });
  const signature = collected.map(item => `${item.pos}:${item.level}:${item.text}`).join('\u0001');
  if (signature === lastOutlineSignature && outlineEntries.length === collected.length
      && outlineEntries.every((entry, i) => entry.element === collected[i].element && entry.element.isConnected)) {
    updateOutlineActive();
    return;
  }
  lastOutlineSignature = signature;
  const fragment = document.createDocumentFragment();
  const entries = [];
  for (const item of collected) {
    const { element, pos, level, text } = item;
    const button = document.createElement('button');
    button.type = 'button';
    button.title = text;
    const label = document.createElement('span'); label.textContent = text;
    button.append(label);
    button.style.setProperty('--level', level);
    entries.push({ element, button, pos });
    button.addEventListener('click', () => {
      if (!element.isConnected) return;
      editor.view.dispatch(revealSection(editor.state.tr, pos).setMeta('addToHistory', false));
      const behavior = matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth';
      element.scrollIntoView({ block: 'start', inline: 'nearest', behavior });
      element.classList.remove('outline-jump-flash');
      void element.offsetWidth;
      element.classList.add('outline-jump-flash');
      clearTimeout(outlineJumpTimer);
      outlineJumpTimer = setTimeout(() => element.classList.remove('outline-jump-flash'), 950);
      const previous = outline.querySelector('button[aria-current="location"]');
      previous?.removeAttribute('aria-current');
      button.setAttribute('aria-current', 'location');
    });
    fragment.append(button);
  }
  outlineEntries = entries;
  outline.dataset.empty = String(entries.length === 0);
  if (entries.length === 0) {
    outlineProgressFill = undefined;
    const empty = document.createElement('p');
    empty.textContent = '暂无正文标题';
    fragment.append(empty);
  } else {
    const header = document.createElement('div');
    header.className = 'outline-header';
    const title = document.createElement('span');
    title.className = 'outline-title';
    title.textContent = `目录 · ${entries.length}`;
    const track = document.createElement('div');
    track.className = 'outline-progress';
    const fill = document.createElement('div');
    fill.className = 'outline-progress-fill';
    track.append(fill);
    header.append(title, track);
    outlineProgressFill = fill;
    fragment.prepend(header);
  }
  outline.replaceChildren(fragment);
  updateOutlineActive();
}

function outlineSchedule() {
  if (outline.hidden) return;
  cancelAnimationFrame(pendingScroll);
  pendingScroll = requestAnimationFrame(rebuildOutline);
}

function tabIndentKey(view, event) {
  if (event.key !== 'Tab' || event.metaKey || event.ctrlKey || event.altKey || !editor?.isEditable) return false;
  const { $from } = view.state.selection;
  if ($from.parent.type.spec.code) {
    indentCode(view, event.shiftKey ? -1 : 1);
    return true;
  }
  if (findTable($from)) {
    if (!event.shiftKey) return false;
    editor.commands.goToPreviousCell();
    return true;
  }
  if ($from.parent.type.name === 'noteTitle') {
    if (!event.shiftKey) {
      const afterTitle = view.state.doc.firstChild.nodeSize;
      const next = Selection.findFrom(view.state.doc.resolve(afterTitle), 1, true);
      if (next) view.dispatch(view.state.tr.setSelection(next).scrollIntoView());
    }
    return true;
  }
  editorIndent(view, event.shiftKey ? -1 : 1);
  return true;
}

function titleReturn(view, event) {
  const { $from, empty } = view.state.selection;
  if (event.key !== 'Enter' || event.shiftKey || !empty || $from.parent.type.name !== 'noteTitle') return false;
  const afterTitle = view.state.doc.firstChild.nodeSize;
  const next = Selection.findFrom(view.state.doc.resolve(afterTitle), 1, true);
  const tr = view.state.tr;
  if (next) tr.setSelection(next);
  else tr.insert(afterTitle, view.state.schema.nodes.paragraph.create()).setSelection(TextSelection.create(tr.doc, afterTitle + 1));
  view.dispatch(tr.scrollIntoView());
  return true;
}

function containerKeys(view, event) {
  const { state } = view;
  const { $from, empty } = state.selection;
  if (event.metaKey && !event.shiftKey && event.key.toLowerCase() === 'f') {
    find.open(event.altKey);
    return true;
  }
  if (!compact && event.metaKey && !event.shiftKey && !event.altKey && event.key === '/') return sourceMode.toggle();
  if (event.metaKey && event.altKey && !event.shiftKey && ['ArrowUp', 'ArrowDown'].includes(event.key)) {
    return editor.isEditable && moveParagraph(view, event.key === 'ArrowUp' ? -1 : 1);
  }
  if (!empty) return false;

  // Cmd+Enter exits codeBlock / callout / toggle / blockquote / table into a fresh paragraph below.
  if ((event.metaKey || event.ctrlKey) && event.key === 'Enter' && $from.depth >= 1) {
    const top = $from.node(1);
    if (['codeBlock', 'callout', 'toggle', 'blockquote', 'table'].includes(top.type.name)) {
      event.preventDefault();
      const after = $from.after(1);
      const paragraph = state.schema.nodes.paragraph.create();
      const tr = state.tr.insert(after, paragraph);
      view.dispatch(tr.setSelection(TextSelection.create(tr.doc, after + 1)).scrollIntoView());
      return true;
    }
  }

  // ArrowDown on the last line of a trailing non-paragraph block creates a fresh paragraph below.
  if (event.key === 'ArrowDown' && !event.shiftKey && !event.metaKey && !event.ctrlKey && !event.altKey) {
    if (state.selection.node && state.selection.to === state.doc.content.size && state.selection.node.type.name !== 'paragraph') {
      event.preventDefault();
      const endPos = state.doc.content.size;
      const tr = state.tr.insert(endPos, state.schema.nodes.paragraph.create());
      view.dispatch(tr.setSelection(TextSelection.create(tr.doc, endPos + 1)).scrollIntoView());
      return true;
    }
    if (empty && $from.depth >= 1 && $from.after(1) === state.doc.content.size) {
      const top = $from.node(1);
      const escapable = ['codeBlock', 'table', 'blockquote', 'callout', 'toggle', 'columns'];
      if (escapable.includes(top.type.name)) {
        const atLastLine = top.type.name === 'codeBlock' && $from.parent === top
          ? !top.textContent.slice($from.parentOffset).includes('\n')
          : view.endOfTextblock('down') && !Selection.findFrom(state.doc.resolve($from.after()), 1, true);
        if (atLastLine) {
          event.preventDefault();
          const after = $from.after(1);
          const tr = state.tr.insert(after, state.schema.nodes.paragraph.create());
          view.dispatch(tr.setSelection(TextSelection.create(tr.doc, after + 1)).scrollIntoView());
          return true;
        }
      }
    }
  }

  // Inside Callout or Toggle: pressing Enter on a trailing empty paragraph exits the container cleanly.
  if (event.key === 'Enter' && !event.shiftKey && !event.metaKey && !event.ctrlKey && $from.depth >= 2) {
    const container = $from.node(1);
    if ((container.type.name === 'callout' || container.type.name === 'toggle') &&
        $from.parent.type.name === 'paragraph' && $from.parent.content.size === 0 &&
        container.childCount >= 2 && $from.index(1) === container.childCount - 1) {
      event.preventDefault();
      const blockStart = $from.before($from.depth);
      const blockEnd = $from.after($from.depth);
      const tr = state.tr.delete(blockStart, blockEnd);
      const after = tr.mapping.map($from.after(1));
      tr.insert(after, state.schema.nodes.paragraph.create());
      view.dispatch(tr.setSelection(TextSelection.create(tr.doc, after + 1)).scrollIntoView());
      return true;
    }
  }

  // Backspace at offset 0 of a single empty paragraph inside Callout / Toggle unwraps it into a paragraph.
  if (event.key === 'Backspace' && $from.parentOffset === 0 && $from.depth >= 2) {
    const container = $from.node(1);
    if ((container.type.name === 'callout' || container.type.name === 'toggle') &&
        container.childCount === 1 && $from.parent.type.name === 'paragraph' && $from.parent.content.size === 0) {
      event.preventDefault();
      const start = $from.before(1), end = $from.after(1);
      const tr = state.tr.replaceWith(start, end, state.schema.nodes.paragraph.create());
      view.dispatch(tr.setSelection(TextSelection.create(tr.doc, start + 1)).scrollIntoView());
      return true;
    }
  }
  return false;
}

const find = createFindReplace(() => editor, busy);
const sourceMode = createSourceMode({
  getEditor: () => editor,
  markdown: doc => toMarkdown(doc, {}, { sourceMode: true }),
  parse: source => parseNoteMarkdown(markdownDOM(source), editor.schema),
  busy,
  onChange(active) {
    if (active) { menus.reset(); inlineAI.close(true, false); }
    else menus.update();
    post({ type: 'sourceState', token: session?.token, active });
    scheduleHistory();
  },
});

function scheduleHistory() {
  if (historyTimer) return;
  historyTimer = setTimeout(() => {
    historyTimer = undefined;
    if (!session || !editor) return;
    const source = sourceMode.active();
    const canUndo = editor.isEditable && (source ? sourceMode.dirty : undoDepth(editor.state) > 0);
    const canRedo = editor.isEditable && !source && redoDepth(editor.state) > 0;
    const packet = { type: 'historyState', token: session.token, canUndo, canRedo };
    if (lastHistory?.token === packet.token && lastHistory?.canUndo === canUndo && lastHistory?.canRedo === canRedo) return;
    lastHistory = packet;
    post(packet);
  }, 45);
}

function parseNoteMarkdown(container, schema) {
  ownPasteTitle(container);
  const parts = ProseMirrorParser.fromSchema(schema).parseSlice(container).content;
  const hasTitle = parts.firstChild?.type === schema.nodes.noteTitle;
  const title = hasTitle ? parts.firstChild : schema.nodes.noteTitle.create();
  const body = hasTitle ? parts.cut(title.nodeSize) : parts;
  const content = Fragment.from(title).append(body.size ? body : Fragment.from(schema.nodes.paragraph.create()));
  return schema.topNodeType.createChecked(null, content);
}

function ownPasteTitle(body) {
  const title = body.firstElementChild;
  if (title?.tagName !== 'H1') return false;
  title.dataset.noteTitle = 'true';
  return true;
}

function pasteMarkdown(view, text) {
  const container = markdownDOM(text);
  const parser = ProseMirrorParser.fromSchema(view.state.schema);
  const current = view.state.doc;
  const empty = current.childCount === 2 && [current.firstChild, current.lastChild].every(node => node.content.size === 0);
  if (!compact && empty && ownPasteTitle(container)) {
    const children = parseNoteMarkdown(container, view.state.schema).content;
    view.dispatch(view.state.tr.replaceWith(0, current.content.size, children).scrollIntoView());
  } else if (view.state.selection.$from.parent.type.name === 'noteTitle' &&
      container.querySelector('blockquote, pre, table, ul, ol, details, hr, h2, h3, h4, h5, h6, [data-indent], [data-note-columns]')) {
    const bodyStart = current.firstChild.nodeSize;
    const bodyEmpty = current.childCount === 2 && current.lastChild.content.size === 0;
    const slice = parser.parseSlice(container);
    if (!slice.size) return false;
    const tr = bodyEmpty
      ? view.state.tr.replaceRange(bodyStart, current.content.size, slice)
      : view.state.tr.insert(bodyStart, slice.content);
    view.dispatch(tr.scrollIntoView());
  } else {
    const parsed = parser.parseSlice(container, { context: view.state.selection.$from });
    const styledBlock = [...container.children].some(element => element.matches(
      ':is(p,h1,h2,h3,h4,h5,h6,ul,ol)[data-indent], :is(p,h1,h2,h3,h4,h5,h6)[data-align], [data-block-bg], [data-body-size]'));
    const slice = styledBlock ? new Slice(parsed.content, 0, 0) : parsed;
    if (!slice.size) return false;
    view.dispatch(view.state.tr.replaceSelection(slice).scrollIntoView());
  }
  return true;
}

function putFiles(data, position) {
  const files = [...(data?.files || [])];
  if (!files.length) return false;
  const images = files.filter(file => file.type.startsWith('image/'));
  const other = files.filter(file => !images.includes(file));
  if (other.reduce((total, file) => total + file.size, 0) > 64 * 1024 * 1024) {
    post({ type: 'fileTransferTooLarge', token: session?.token });
    return true;
  }
  if (images.length) beginImage(position, images);
  if (other.length) beginFiles(position, other);
  return true;
}

function beginImage(position, files = [], replacing) { beginAssets(position, files, 'image', replacing); }
function beginFiles(position, files = []) { beginAssets(position, files, taskMode() ? 'taskFile' : 'file'); }

function beginAssets(position, files, kind, replacing) {
  if (!editor.isEditable || !session || !Number.isInteger(position)) return;
  const token = session.token, request = String(++requestID);
  const image = kind === 'image';
  const taskFile = kind === 'taskFile';
  if (!taskFile) assets.set(request, { token, pos: position, replacing, kind });
  if (!files.length) { post({ type: image ? 'chooseImage' : taskFile ? 'taskChooseFiles' : 'chooseFiles', token, request }); return; }
  Promise.all(files.map(file => new Promise(resolve => {
    if (image && file.size > 32 * 1024 * 1024) { resolve(null); return; }
    const reader = new FileReader();
    reader.onload = () => resolve({ name: file.name || (image ? '图片' : '附件'), mime: file.type, data: reader.result.split(',')[1] });
    reader.onerror = () => resolve(null);
    reader.readAsDataURL(file);
  }))).then(values => {
    if (session?.token === token) post({ type: image ? 'importImages' : taskFile ? 'taskPasteFiles' : 'importFiles', token, request,
      [image ? 'images' : 'files']: values.filter(Boolean) });
  });
}

function takeAssets({ token, request }, kind) {
  const pending = assets.get(request);
  assets.delete(request);
  return pending?.kind === kind && pending.token === token && session?.token === token && editor.isEditable ? pending : null;
}
function insertAssetNodes(pending, content) {
  if (!pending || !content.length) return false;
  const { state, view } = editor;
  const titleEnd = bodyStart(state.doc);
  const target = state.doc.resolve(Math.max(titleEnd, Math.min(pending.pos, state.doc.content.size)));
  const position = target.depth && target.parent.isTextblock ? target.after() : target.pos;
  const tr = state.tr.insert(position, content);
  if (!tr.docChanged) return false;
  view.dispatch(tr.scrollIntoView());
  return true;
}

function processAssetAction(type, value, id) {
  if (type === 'openLink') post({ type, url: value });
  else if (type === 'fetchBookmark') post({ type, token: session?.token, url: value, id });
  else post({ type, token: session?.token, storedName: value, ...(id ? { name: id } : {}) });
}

function setup(document) {
  let composingHeading;
  editor = new Editor({
    element: canvas,
    content: document,
    injectCSS: false,
    enableCoreExtensions: { clipboardTextSerializer: false },
    extensions: [
      StarterKit.configure({ document: false, codeBlock: false, heading: { levels: [1, 2, 3, 4, 5, 6] } }),
      ...(compact ? [NoteDocument.extend({ content: 'block+' })] : [NoteDocument, NoteTitle]),
      NoteAttributes, LegacyStyle, noteInputRules(busy),
      Extension.create({ name: 'noteNavigation', addProseMirrorPlugins: () => [
        findPlugin, revealPlugin, sectionFoldingPlugin(busy), paragraphFocusPlugin, multiBlockPlugin, inlineAIPlugin,
        taskChecklistPlugin(() => !compact || (taskMode() && compact.checklistReminders), (id, rect) => {
          if (session) post({ type: 'openChecklistReminder', token: session.token, id,
            rect: { x: rect.x, y: rect.y, width: rect.width, height: rect.height } });
        }, icon('directory:calendar')),
        new Plugin({ props: { decorations: presentation.tagWidgets } }),
        new Plugin({ props: { decorations: state => leadingParagraphDecoration(state, busy) } }),
      ] }),
      Link.configure({ autolink: true, openOnClick: false, protocols: ['workfollow', 'file'] }), Underline,
      TextStyle.extend({
        parseHTML() {
          return [{ tag: 'span[data-ink-tone]', getAttrs: element => Object.hasOwn(tones, element.dataset.inkTone) ? {} : false },
            ...(this.parent?.() ?? [])];
        },
      }),
      Highlight.extend({ addKeyboardShortcuts() { return {}; } }).configure({ multicolor: true }), TaskList,
      TaskItem.configure({ nested: true, HTMLAttributes: { 'data-type': 'taskItem' },
        a11y: { checkboxLabel: node => node.textContent || '检查项' } }),
      Table.configure({ resizable: true, cellMinWidth: 108, allowTableNodeSelection: true }), TableRow, TableHeader, TableCell,
      Callout, Toggle, MathInline, MathBlock, Column, Columns.configure({ busy }),
      ImageBlock.configure({ onPreview: showLightbox, onReplace: (pos, id) => beginImage(pos, [], id) }),
      InlineImage, LegacyAsset, WikiLink, InlineTag,
      DateChip.configure({ onEdit: (pos, node, anchor) => workflow.openDate(pos, pos + node.nodeSize, node.attrs.date, anchor) }),
      FileCard.configure({ onAction: processAssetAction }),
      Bookmark.configure({ onAction: processAssetAction }),
      codeBlockExtension(copyText, busy, (action, data, filename) => post({ type: action, token: session?.token, data, filename: filename || '' })),
      Placeholder.configure({
        placeholder: ({ editor: ed, node, pos }) => {
          if (node.type.name === 'noteTitle') return '未命名笔记';
          const doc = ed?.state.doc;
          if (!doc || node.type.name !== 'paragraph') return '';
          if (compact) return pos === 0 && doc.childCount === 1 ? compact.placeholder : '';
          if (pos === doc.firstChild.nodeSize && doc.childCount === 2) {
            return '开始写作，或输入 / 插入内容';
          }
          const { selection } = ed.state;
          if (ed.isEditable && ed.isFocused && selection.empty && selection.$from.depth === 1 && selection.$from.before(1) === pos) {
            return '输入正文，或键入 / 插入块';
          }
          return '';
        },
        includeChildren: true,
        showOnlyCurrent: false,
      }),
      BubbleMenu.extend({
        addProseMirrorPlugins() {
          if (!this.options.element) return [];
          return [new Plugin({
            key: new PluginKey('bubbleMenu'),
            view: view => {
              bubbleView = new BubbleMenuView({ view, editor: this.editor, ...this.options });
              return bubbleView;
            },
          })];
        },
      }).configure({ element: menus.bubble, tippyOptions: { duration: matchMedia('(prefers-reduced-motion: reduce)').matches ? 0 : [65, 50], maxWidth: 'none', animation: 'shift-away' },
        updateDelay: 0, shouldShow: menus.shouldShow }),
    ],
    editorProps: {
      attributes: { class: 'note-body', role: 'textbox', 'aria-label': compact?.label || '笔记编辑器', 'aria-multiline': 'true', spellcheck: 'false' },
      clipboardTextSerializer(slice, view) {
        return serializeClipboardText(slice, view, leafText);
      },
      handleKeyDown(view, event) {
        if (event.isComposing || event.keyCode === 229 || busy()) return false;
        return inlineAI.keyDown(event) || workflow.keyDown(event) || menus.keyDown(view, event) || compactKeys(view, event) ||
          tabIndentKey(view, event) || (editor.isEditable && indentableBackspaceOrEnter(view, event)) ||
          (editor.isEditable && leadingParagraphKey(view, event)) || titleReturn(view, event)
          || (event.key === 'Enter' && !event.metaKey && !event.shiftKey && noteRuleEnter(view))
          || (!compact && editor.isEditable && noteHeadingEnter(editor, event))
          || containerKeys(view, event);
      },
      handleDOMEvents: {
        contextmenu(_view, event) { return menus.showContextMenu(event); },
        keydown(view, event) {
          if (!view.editable || event.key !== 'Enter') return false;
          // Let the input method finish the candidate without running the editor keymap.
          if (event.isComposing || event.keyCode === 229 || composingText || view.composing) return true;
          if (!settlingComposition) return false;
          event.preventDefault();
          return true;
        },
        beforeinput(view, event) {
          if (!view.editable || event.target !== view.dom) return false;
          if (event.inputType === 'deleteCompositionText' && composingText) {
            const { $from } = view.state.selection;
            if ($from.parent.type.name === 'heading') {
              composingHeading = { pos: $from.before(), node: $from.parent, token: session?.token };
            }
          }
          if (!event.cancelable || (event.inputType !== 'insertParagraph' && event.inputType !== 'insertLineBreak') ||
              !(event.isComposing || busy())) return false;
          event.preventDefault();
          return true;
        },
        compositionstart() {
          composingHeading = undefined;
          composingText = true;
          clearTimeout(saveTimer);
          menus.reset(); workflow.resetSuggestions();
          return false;
        },
        compositionend(view) {
          const heading = composingHeading;
          composingHeading = undefined;
          composingText = false;
          settlingComposition = true;
          setTimeout(() => {
            settlingComposition = false;
            // WebKit can replace the heading with a paragraph while clearing the marked text.
            if (heading && heading.token === session?.token && view.editable && !composingText && !view.composing) {
              const { $from } = view.state.selection;
              if ($from.parent.type.name === 'paragraph' && $from.before() === heading.pos) {
                view.dispatch(view.state.tr.setNodeMarkup(heading.pos, heading.node.type, heading.node.attrs)
                  .setMeta('addToHistory', false));
              }
            }
            if (editor && !editor.view.composing) refreshCodeColors(editor);
            scheduleSave();
            menus.update(); if (!compact || taskMode()) workflow.update();
            centerTypingLine(); compactCaret();
          }, 25);
          return false;
        },
      },
      transformPastedHTML(html) {
        const sanitized = DOMPurify.sanitize(html, {
          USE_PROFILES: { html: true }, ADD_ATTR: ['data-pm-slice', 'data-legacy-asset', 'data-align'],
          ALLOWED_URI_REGEXP: /^(?:(?:https?|mailto|tel|workfollow|workfollow-note-asset):|[^a-z]|[a-z+.\-]+(?:[^a-z+.\-:]|$))/i,
        });
        return normalizePastedTableHTML(sanitized);
      },
      handlePaste(view, event) {
        if (putFiles(event.clipboardData, view.state.selection.to)) return true;
        const text = event.clipboardData?.getData('text/plain') || '';
        const html = event.clipboardData?.getData('text/html') || '';
        if (!compact && workflow.offerBookmark(view, text.trim())) return true;
        if (!view.state.selection.$from.parent.type.spec.code) {
          if (!/<table\b/i.test(html)) {
            const tsvTable = tsvToMarkdownTable(text);
            if (tsvTable) return pasteMarkdown(view, tsvTable);
          }
          if (looksLikeMarkdown(text)) return pasteMarkdown(view, text);
        }
        return false;
      },
      handleDrop(view, event, _, moved) {
        return !moved && putFiles(event.dataTransfer, view.posAtCoords({ left: event.clientX, top: event.clientY })?.pos ?? view.state.selection.to);
      },
    },
    onTransaction({ transaction }) {
      scheduleHistory();
      if (nativeToolbar() && transaction.storedMarksSet) menus.updateFormatStates();
      if (!transaction.docChanged) return;
      find.sync();
      for (const entry of assets.values()) entry.pos = transaction.mapping.map(entry.pos);
    },
    onUpdate({ transaction }) {
      if (!session || opening || !editor?.isEditable) return;
      revision++;
      inlineAI.documentChanged();
      if (!transaction.getMeta('workspaceChecklistSync')) scheduleSave();
      if (taskMode() && isHistoryTransaction(transaction)) {
        const references = taskReferenceChanges(transaction);
        if (references.length) {
          clearTimeout(saveTimer);
          post({ type: 'referenceHistory', ...snapshot(session.token), references });
        }
      }
      menus.update(); if (!compact || taskMode()) workflow.update();
      if (!busy()) { centerTypingLine(); compactCaret(); }
    },
    onSelectionUpdate() { menus.update(); if (!compact || taskMode()) workflow.update(); compactCaret(); },
    onFocus() {
      if (session) post({ type: 'bodyFocus', token: session.token, focused: true });
      menus.update(); if (!compact || taskMode()) workflow.update();
    },
    onBlur() {
      if (!session) return;
      if (compact && !busy() && editor.isEditable) {
        clearTimeout(saveTimer);
        post({ type: 'change', ...snapshot(session.token) });
      }
      post({ type: 'bodyFocus', token: session.token, focused: false });
    },
  });
  menus.attach(editor);
}

function snapshot(token) {
  if (!editor || session?.token !== token) return null;
  return { token, revision, document: assignIDs(editor.getJSON()) };
}


function setEditable(editable) {
  if (!editable) inlineAI.close(true, false);
  editor.setEditable(editable, false);
  document.body.classList.toggle('read-only', !editable);
  document.documentElement.dataset.readOnly = String(!editable);
  menus.update();
}

function open(packet) {
  if (packet.mode === 'compact') applyCompact(packet.compact);
  const doc = assignIDs(structuredClone(packet.document));
  if (!editor) setup(doc);
  let node = editor.schema.nodeFromJSON(doc);
  if (typeof packet.markdown === 'string') {
    node = parseNoteMarkdown(markdownDOM(packet.markdown), editor.schema);
    if (packet.document.content[0]?.content?.length && !node.firstChild.textContent) {
      node = editor.schema.nodeFromJSON(assignIDs({ type: 'doc', content: [
        packet.document.content[0], ...node.toJSON().content.slice(1),
      ] }));
    } else node = editor.schema.nodeFromJSON(assignIDs(node.toJSON()));
  }
  node.check();
  if (session) {
    if (!sourceMode.exit(false)) return false;
    inlineAI.close(true, false);
    find.close(false);
    clearReveal();
    if (!compact) outgoingState();
  }
  const previous = noteStates.get(packet.id);
  const state = previous?.doc.eq(node) ? previous : EditorState.create({ doc: node, plugins: editor.state.plugins });
  opening = true;
  // A rendering failure must not leave the outgoing token attached to the new document.
  session = null;
  try {
    clearTimeout(saveTimer);
    assets.clear();
    menus.reset(); workflow.reset(); linkPreview.close();
    taskSelection = undefined;
    document.querySelector('.note-task-link-offer')?.remove();
    document.querySelector('.lightbox')?.remove();
    setAppearance(packet.dark);
    setEditable(!packet.readOnly);
    editor.view.updateState(state);
    selectBlocks(editor.view, new Set());
    if (!compact) {
      applyPresentation(packet.presentation, packet.readOnly);
      presentation.render(visibleText(), packet.readOnly, isBodyEmpty());
      showOutline(packet.outline);
    }
    page.scrollTop = noteScrolls.get(packet.id) ?? 0;
    session = { id: packet.id, token: packet.token, title: compact?.title };
    revision = 0;
    lastHeight = undefined;
    lastHScrollKey = '';
    lastOutlineSignature = '';
  } finally {
    opening = false;
  }
  menus.update();
  postFormatPalette();
  measureCompact();
  scheduleHistory();
  scheduleHorizontalScrollRegions();
  if (packet.focusTitle && !packet.readOnly) editor.commands.focus(1, { scrollIntoView: false });
  return true;
}

function clearReveal() {
  if (!revealTimer) return;
  clearTimeout(revealTimer);
  revealTimer = undefined;
  editor.view.dispatch(editor.state.tr.setMeta(blockReveal, null).setMeta('addToHistory', false));
}

function reveal({ token, query, blockID }) {
  if (session?.token !== token || !sourceMode.exit(false)) return false;
  let exact, textMatch;
  editor.state.doc.descendants((node, pos) => {
    if (exact || textMatch && !blockID) return false;
    const direct = blockID && node.attrs.id?.toLowerCase() === blockID.toLowerCase();
    const offset = query && node.isTextblock ? node.textContent.toLowerCase().indexOf(query.toLowerCase()) : -1;
    if (direct || (!textMatch && offset >= 0)) {
      const from = pos + 1 + Math.max(0, offset);
      const match = { pos, size: node.nodeSize, text: node.isTextblock, from, to: from + (offset >= 0 ? query.length : 0) };
      if (direct) exact = match;
      else textMatch = match;
    }
    return !exact;
  });
  const match = exact ?? textMatch;
  if (!match) return false;
  clearReveal();
  const tr = revealSection(editor.state.tr, match.pos).setMeta('addToHistory', false);
  if (match.text) tr.setSelection(TextSelection.create(tr.doc, match.from, match.to));
  if (!match.text || match.from === match.to) {
    tr.setMeta(blockReveal, { from: match.pos, to: match.pos + match.size });
    revealTimer = setTimeout(clearReveal, 1500);
  }
  editor.view.dispatch(tr);
  const element = editor.view.nodeDOM(match.pos);
  for (let parent = element?.parentElement; parent && parent !== canvas; parent = parent.parentElement) {
    if (parent.classList.contains('toggle-body') && parent.dataset.collapsed === 'true') {
      parent.dataset.reveal = 'true';
      parent.firstElementChild.inert = false;
    }
  }
  editor.commands.focus(undefined, { scrollIntoView: false });
  element?.scrollIntoView({ block: 'center' });
  if (compact?.contentSized && element) {
    const { top, bottom } = element.getBoundingClientRect();
    post({ type: 'caret', token, top, bottom });
  }
  return true;
}

function taskDrawing(target) {
  if (!taskMode() || !session || !editor.isEditable) return null;
  const asset = target.closest('.legacy-asset[data-legacy-asset]');
  return asset && JSON.parse(asset.dataset.legacyAsset).drawing;
}

canvas.addEventListener('dblclick', event => {
  const drawing = taskDrawing(event.target);
  if (!drawing?.id || event.metaKey) return;
  event.preventDefault();
  post({ type: 'editDiagram', token: session.token, id: drawing.id });
});

const linkPreview = createLinkPreview({
  container: canvas,
  scroller: page,
  post,
  getToken: () => session?.token,
  canShow: () => !compact && !busy() && !sourceMode.active(),
});

canvas.addEventListener('click', event => {
  const tag = event.target.closest('[data-note-tag]');
  if (tag && session) { post({ type: 'filterTag', token: session.token, name: tag.dataset.noteTag }); return; }
  if (!event.metaKey && taskDrawing(event.target)?.id) return;
  const image = event.target.closest('.note-image img,.carousel-slide img,.legacy-asset img,.note-body img');
  const svg = event.target.closest('.note-diagram svg');
  if (image?.naturalWidth || svg) { event.preventDefault(); showLightbox(image || svg); return; }
  const link = event.target.closest('a[href]');
  if (link) {
    if (event.metaKey || !editor?.isEditable || link.matches('[data-wiki-link]') || link.closest('.carousel-slide') ||
        compact && link.getAttribute('href').startsWith('workfollow:')) {
      event.preventDefault();
      linkPreview.close();
      post({ type: 'openLink', url: link.getAttribute('href') });
    } else if (editor.state.selection.empty) {
      menus.showLinkBar(link);
    }
  }
});
page.addEventListener('mousedown', event => {
  if (event.button !== 0 || !editor?.isEditable) return;
  const editorDom = editor.view.dom;
  const lastEl = editorDom.lastElementChild;
  const belowLastBlock = lastEl ? event.clientY > lastEl.getBoundingClientRect().bottom : false;
  const clickedOutsideBlocks = event.target === page || event.target === canvas || (event.target === editorDom && belowLastBlock);
  if (!clickedOutsideBlocks) return;
  event.preventDefault();
  const { doc } = editor.state;
  const last = doc.lastChild;
  if (last && last.type.name !== 'paragraph') {
    const endPos = doc.content.size;
    const tr = editor.state.tr.insert(endPos, editor.state.schema.nodes.paragraph.create());
    editor.view.dispatch(tr.setSelection(TextSelection.create(tr.doc, endPos + 1)).scrollIntoView());
    editor.view.focus();
  } else {
    editor.commands.focus('end');
  }
});

window.tipTapNotes = {
  open, snapshot, reveal,
  configureCompact({ token, options, dark, readOnly }) {
    if (!compact || session?.token !== token) return false;
    applyCompact(options);
    setAppearance(dark);
    setEditable(!readOnly);
    session.title = options.title;
    refreshTaskChecklist(editor.view);
    postFormatPalette();
    return true;
  },
  replaceCompact({ token, expectedRevision, document }) {
    if (!compact || session?.token !== token || revision !== expectedRevision || !editor.isEditable || busy()) return null;
    const node = editor.schema.nodeFromJSON(assignIDs(structuredClone(document)));
    node.check();
    const { state, view } = editor;
    if (!state.doc.eq(node)) {
      const tr = closeHistory(state.tr.replaceWith(0, state.doc.content.size, node.content));
      view.dispatch(tr.setSelection(Selection.atStart(tr.doc)).scrollIntoView());
      view.dispatch(closeHistory(view.state.tr));
      clearTimeout(saveTimer);
    }
    return snapshot(token);
  },
  compactSelection({ token }) {
    if (!compact || session?.token !== token) return null;
    const { from, to } = editor.state.selection;
    return editor.state.doc.textBetween(from, to, '\n', leafText);
  },
  insertCompactLink({ token, href, label }) {
    if (!compact || session?.token !== token || !editor.isEditable || busy()) return false;
    if (!label && !editor.state.selection.empty) return editor.commands.setLink({ href });
    return editor.commands.insertContent({ type: 'text', text: label || href, marks: [{ type: 'link', attrs: { href } }] });
  },
  insertTaskReference({ token, href, label, id }) {
    if (!taskMode() || session?.token !== token || !editor.isEditable || busy() || !/^workfollow:\/\/(note|task)\//i.test(href)) return null;
    const { state, view } = editor;
    const target = state.schema.nodes.wikiLink.create({ id, href, title: label, kind: href.startsWith('workfollow://task/') ? 'task' : 'note' });
    const tr = state.tr.replaceSelectionWith(target, false);
    if (!tr.docChanged) return null;
    view.dispatch(closeHistory(recordTaskReference(tr, id)).scrollIntoView());
    view.dispatch(closeHistory(view.state.tr));
    clearTimeout(saveTimer);
    return snapshot(token);
  },
  setTaskReminder({ token, id, reminderAt }) {
    const allowsChecklistReminder = !compact || (taskMode() && compact.checklistReminders);
    if (!allowsChecklistReminder || session?.token !== token || !editor.isEditable || busy()) return null;
    if (!patchTaskReminder(editor.view, id, reminderAt)) return null;
    clearTimeout(saveTimer);
    return snapshot(token);
  },
  syncTaskChecklist({ token, rows }) {
    if (taskMode() && session?.token === token) syncTaskChecklist(editor.view, rows);
  },
  saveTaskDiagram({ token, drawing, id, title, updating }) {
    if (!taskMode() || session?.token !== token || !editor.isEditable || busy()) return null;
    const { state, view } = editor;
    let position;
    state.doc.descendants((node, pos) => { if (node.type.name === 'legacyAsset' && node.attrs.drawing?.id === id) position = pos; });
    if (updating && position == null) return null;
    const attrs = { drawing, alt: title };
    const tr = updating ? state.tr.setNodeMarkup(position, undefined, attrs)
      : state.tr.replaceSelectionWith(state.schema.nodes.legacyAsset.create(attrs), false);
    view.dispatch(closeHistory(tr).scrollIntoView());
    view.dispatch(closeHistory(view.state.tr));
    clearTimeout(saveTimer);
    return snapshot(token);
  },
  ...aiWriting.bridge,
  inlineWritingState: inlineAI.update,
  dismissInlineWriting: () => inlineAI.close(false, false),
  linkPreviewResult: payload => linkPreview.handleResult(payload || {}),
  showLinkPreview({ href, preview }) {
    const link = href ? canvas.querySelector(`a.wiki-link[data-wiki-link][href="${CSS.escape(href)}"]`)
      : canvas.querySelector('a.wiki-link[data-wiki-link][href]');
    return link ? linkPreview.showForLink(link, preview) : false;
  },
  pasteHTML({ token, html }) {
    if (session?.token !== token || !editor?.isEditable || busy() || typeof html !== 'string') return false;
    editor.commands.focus('end');
    editor.view.pasteHTML(html);
    return true;
  },
  paletteRecents: ({ items }) => menus.restoreColors(items),
  refreshFormatting({ token }) {
    if (session?.token !== token || !nativeToolbar()) return;
    lastFormatState = lastFormatPalette = undefined;
    menus.updateFormatStates();
    postFormatPalette();
  },
  toolbarAction(packet) {
    if (session?.token !== packet.token || !nativeToolbar()) return;
    if (packet.action === 'panel') {
      const open = packet.value === true && editor.isEditable && !busy() && !sourceMode.active();
      document.documentElement.toggleAttribute('data-native-format-panel', open);
      if (open) editor.view.focus();
    } else if (!sourceMode.active()) menus.toolbarAction(packet);
  },
  linkResults: workflow.receive, tagResults: workflow.receive, selectionTaskResult,
  dismissTaskLinkOffer({ token }) {
    if (session?.token !== token) return;
    taskSelection = undefined;
    document.querySelector('.note-task-link-offer')?.remove();
  },
  unlinkInlineTags({ token, names }) {
    return session?.token === token && editor.isEditable && !busy() && !sourceMode.active() && unlinkInlineTags(names);
  },
  backlinks: workflow.showBacklinks,
  appearance: ({ dark }) => setAppearance(dark),
  presentation: options => {
    if (!editor) return;
    const hadNativeToolbar = nativeToolbar();
    applyPresentation(options, !editor.isEditable);
    if (hadNativeToolbar !== nativeToolbar()) {
      menus.updateFormatStates();
      postFormatPalette();
    }
  },
  outline: ({ visible }) => showOutline(visible),
  command({ name, text, token }) {
    if (!editor || !session || token && session.token !== token) return false;
    if (compact && (name === 'focusFirst' || name === 'focusFirstEnd')) {
      const { state, view } = editor;
      const start = Selection.atStart(state.doc);
      const selection = name === 'focusFirstEnd' && start.$from.parent.isTextblock
        ? TextSelection.create(state.doc, start.$from.end()) : start;
      view.dispatch(state.tr.setSelection(selection).scrollIntoView());
      view.focus();
      compactCaret();
      return true;
    }
    if (name === 'toggleToolbar' && compact && !compact.contentSized && !compact.nativeToolbar && editor.isEditable) {
      applyCompact({ ...compact, toolbar: !compact.toolbar });
      return true;
    }
    if (name === 'focus') {
      if (!sourceMode.active()) editor.view.focus();
      return true;
    }
    if (name === 'focusEnd' && compact && editor.isEditable) {
      editor.commands.focus('end');
      return true;
    }
    if (name === 'source') return !compact && editor.isEditable && sourceMode.toggle();
    if (['toggleStrike', 'toggleHighlight', 'addLink'].includes(name)) {
      return !sourceMode.active() && menus.inlineCommand(name);
    }
    if (name === 'find' || name === 'findReplace') {
      if (name === 'findReplace' && !editor.isEditable) return false;
      if (!sourceMode.exit(false)) return false;
      find.open(name === 'findReplace');
      return true;
    }
    if (sourceMode.active()) {
      if (name === 'undo' || name === 'redo') return document.execCommand(name);
      if (name === 'pasteMatchingStyle' && !document.activeElement?.readOnly) return document.execCommand('insertText', false, text);
      return false;
    }
    if (name === 'pasteMatchingStyle') return editor.isEditable && !busy() && pasteMatchingStyle(editor.view, text);
    if (name === 'createTasks') return createTasks();
    if (name === 'moveParagraphUp' || name === 'moveParagraphDown') {
      return editor.isEditable && !busy() && moveParagraph(editor.view, name === 'moveParagraphUp' ? -1 : 1);
    }
    if (name === 'copyMarkdown') {
      copyNoteMarkdown();
      return true;
    }
    if (name === 'undo' || name === 'redo') return editor.isEditable && !busy() && editor.commands[name]();
    return false;
  },
  async capture({ token, freeze }) {
    if (session?.token !== token) return null;
    if (freeze || busy()) document.activeElement?.blur();
    if (busy()) {
      await new Promise(resolve => setTimeout(resolve, 40));
    }
    if (session?.token !== token) return null;
    if (busy()) throw Error('请先确认正在输入的文字。');
    if (!(freeze ? sourceMode.exit(false) : sourceMode.commit())) throw Error('Markdown 源码暂时无法应用。');
    if (freeze) {
      clearTimeout(saveTimer);
      menus.reset(); workflow.resetSuggestions();
      find.close(false);
      setEditable(false);
      presentation.render(visibleText(), true, isBodyEmpty());
    }
    return snapshot(token);
  },
  resumeEditing({ token }) {
    if (session?.token !== token) return false;
    setEditable(true);
    presentation.render(visibleText(), false, isBodyEmpty());
    return true;
  },
  exportMarkdown({ token, images }) {
    return session?.token === token ? toMarkdown(editor.state.doc, images || {}) : null;
  },
  exportHTML({ token, assets = {}, includeFiles = false, includeCover = true }) {
    return session?.token === token
      ? exportDocument(editor, assets, includeFiles === true, includeCover !== false ? presentation.exportCover(assets) : null) : null;
  },
  copyBodyHTML({ token }) {
    if (session?.token !== token || !editor) return null;
    const { doc } = editor.state;
    const start = bodyStart(doc);
    const fragment = doc.content.cut(start);
    const container = document.createElement('div');
    container.append(DOMSerializer.fromSchema(editor.schema).serializeFragment(fragment));
    return container.innerHTML;
  },
  imageAssets({ token, includeFiles = false, includeCover = false }) {
    if (!editor || session?.token !== token) return [];
    const prefix = 'workfollow-note-asset://file/';
    const names = new Set();
    const cover = presentation.coverSource();
    if (includeCover && cover?.startsWith(prefix)) names.add(cover.slice(prefix.length));
    editor.state.doc.descendants(node => {
      if (node.type.name === 'imageBlock' || node.type.name === 'inlineImage') {
        const src = node.attrs.src;
        if (typeof src === 'string' && src.startsWith(prefix)) names.add(src.slice(prefix.length));
      } else if (includeFiles === true && node.type.name === 'fileCard' && node.attrs.storedName) {
        names.add(node.attrs.storedName);
      }
    });
    return [...names];
  },
  imagesImported(payload) {
    const pending = takeAssets(payload, 'image');
    if (!pending) return false;
    const { state, view } = editor;
    const content = payload.images.filter(item => imageSource(item.src)).map(attrs => state.schema.nodes.imageBlock.create(attrs));
    if (!content.length) return false;
    if (pending.replacing) {
      let position;
      state.doc.descendants((node, pos) => { if (node.attrs.id === pending.replacing && node.type.name === 'imageBlock') position = pos; });
      if (position == null) return false;
      const previous = state.doc.nodeAt(position);
      view.dispatch(state.tr.setNodeMarkup(position, undefined, {
        ...previous.attrs, src: content[0].attrs.src, alt: content[0].attrs.alt,
      }).scrollIntoView());
      return true;
    }
    return insertAssetNodes(pending, content);
  },
  filesImported(payload) {
    const pending = takeAssets(payload, 'file');
    return insertAssetNodes(pending, payload.files.map(attrs => editor.schema.nodes.fileCard.create(attrs)));
  },
  bookmarkMetadata({ token, id, url, title, description, favicon }) {
    if (session?.token !== token || !editor.isEditable) return false;
    const { state, view } = editor;
    let position;
    state.doc.descendants((node, pos) => {
      if (node.type.name === 'bookmark' && node.attrs.id === id && node.attrs.href === url) position = pos;
    });
    if (position == null) return false;
    const node = state.doc.nodeAt(position);
    view.dispatch(state.tr.setNodeMarkup(position, undefined, { ...node.attrs, title, description, favicon }));
    return true;
  },
};
post({ type: 'ready' });
