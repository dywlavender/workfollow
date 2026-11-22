import './workfollow.css';
import 'katex/dist/katex.min.css';
import { Editor, editorViewCtx, rootCtx, defaultValueCtx, editorViewOptionsCtx, nodeViewCtx } from '@milkdown/core';
import { block } from '@milkdown/plugin-block';
import { historyProviderConfig, historyProviderPlugin } from '@milkdown/plugin-history';
import { $prose } from '@milkdown/utils';
import { Plugin, EditorState, NodeSelection, TextSelection } from '@milkdown/prose/state';
import { Fragment, Slice } from '@milkdown/prose/model';
import { ReplaceStep } from '@milkdown/prose/transform';
import { toggleMark, splitBlock, deleteSelection, joinBackward, joinForward, selectAll } from '@milkdown/prose/commands';
import { liftListItem, sinkListItem, splitListItemKeepMarks } from '@milkdown/prose/schema-list';
import { undo, redo, undoDepth, redoDepth, closeHistory } from '@milkdown/prose/history';
import { dropCursor } from '@milkdown/prose/dropcursor';
import { inputRules, InputRule, undoInputRule } from '@milkdown/prose/inputrules';
import { Decoration, DecorationSet } from '@milkdown/prose/view';
import katex from 'katex';
import hljs from 'highlight.js/lib/common';
import { schemaPlugins, fromNative, toNative, toNativeBlocks, wireKey, plainText, plainOffset, positionForPlainOffset, selectionDocument, uuid, isList, shiftedBlocks, listNumbers, getSerializeCount, applyBlockDOMAttrs, blockType, documentFromRows, documentRows } from './schema.js';
import { HostHistoryStep, hostHistory, historyBoundary, clipboardBoundaries, synchronizeDocument, replaceDocumentRows } from './transactions.js';
import { configureBlockControls } from './block-controls.js';
import { blockRow, blockDrop } from './drag.js';
import { inputRuleSpecs, suppressed } from './input-rules.js';
import { selectionPieces } from './selection-layer.js';
import { isImeCommitEnter, isRecentImeCommit } from './ime.js';

let editor, view, current, loading = false, revision = 0, height = -1, pendingCommit = false;
let settings = { readOnly: false }, popup, painter, pendingHostToken, lastOperation, lastCommit;
let numberedDocument, numberedNodes = [], numberedMarkers = new Map();
const markerRegistry = new Map(); // blockID → 该块 NodeView 的 .wf-marker 元素，随视图生命周期维护
let numberedMarkerEls = new Map(); // 上次编号写回用过的元素：元素或编号变了才写 DOM
let syntaxDocument, syntaxDecorations;
let highlightRuns = 0, highlightAutos = 0; // 测试探针：高亮计算次数 / highlightAuto 全语言扫描次数
let ghostVersion = 0, renderedGhostVersion = -1, renderedGhostAnchor = -1;
let ghostTimer, ghostRequest = 0;
let ghost = { text: '', anchor: -1, documentID: '', epoch: '' };
const INLINE_DATE = /(?:今天|明天|后天|大后天|明早|明晚|今早|今晚|下下周[一二三四五六日天]|下周[一二三四五六日天]|本周[一二三四五六日天]|周[一二三四五六日天]|星期[一二三四五六日天]|\d{1,2}月\d{1,2}[日号]|\d{1,2}\/\d{1,2}|\d+\s*(?:天|周|小时)后)(?:前|之前|截止|以前)?/g;
let pointerAnchor;
let hoverTimer, hoveredLink;
let popupSession = 0;
const syntaxCache = new Map();
let compositionActive = false; // compositionstart→compositionend 的硬状态，不依赖任何时间窗
let imeCommittedAt = 0; // 最近一次 compositionend 的时刻，供时间窗判据使用
let compositionInput;
// 输入法/回车事件时序追踪：过桥写日志文件，定位「空列表项被输入法确认回车降级」这类时序问题。
const imeTrace = [];
const traceIme = entry => { entry.t = Math.round(performance.now()); imeTrace.push(entry);
  if (imeTrace.length > 80) imeTrace.shift();
  post({ event: 'imeTrace', entries: [entry] }); };
// 行内日期命中区间按块节点缓存：ProseMirror 结构共享，未改动块不再全文重扫正则。
const dateSpansCache = new WeakMap();
const emptyBlock = node => node.content.size === 0 || node.content.content.every(child => child.type.name === 'wf_empty');
const post = message => window.webkit?.messageHandlers?.milkdown?.postMessage({ ...message,
  documentID: current?.documentID, epoch: current?.epoch });
const action = (name, payload = {}) => post({ event: 'requestAction', action: name, payload });
const nativeTime = () => Date.now() / 1000 - 978307200;
// 宿主 JSON 里 Date 走 timeIntervalSinceReferenceDate（相对 2001-01-01 的秒），
// 与 nativeTime 同一参考点；格式化成 M月d日 HH:mm 供悬浮菜单回显。
const formatReminderStamp = stamp => {
  const date = new Date((stamp + 978307200) * 1000);
  const pad = value => String(value).padStart(2, '0');
  return `${date.getMonth() + 1}月${date.getDate()}日 ${pad(date.getHours())}:${pad(date.getMinutes())}`;
};
const blockAt = () => view?.state.selection.$from.parent;
const editable = () => !!current && !settings.readOnly;
const button = (text, title, fn) => {
  const element = document.createElement('button'); element.type = 'button'; element.textContent = text; element.title = title;
  // Node-view controls are outside the document. WebKit must not move the
  // caret into their labels while navigating between editable paragraphs.
  element.contentEditable = 'false';
  element.setAttribute('aria-label', title); element.addEventListener('mousedown', event => event.preventDefault());
  element.addEventListener('click', fn); return element;
};
// 选区所在节的标题下标：块本身是标题就取自己，否则取最近的前一个标题。
// 语雀式大纲除了滚动几何驱动外，还有选区驱动——点选视口中部的标题时，
// 焦点线没有越过它，几何口径答不出来，必须由选区直接点亮。
function outlineIndexForBlock(block) {
  let count = 0;
  for (const { node } of documentRows(view.state.doc)) {
    if (node.attrs.id === block.attrs.id) {
      return node.type.name === 'heading' ? count : Math.max(0, count - 1);
    }
    if (node.type.name === 'heading') count += 1;
  }
  return null;
}
function snapshot() {
  const state = view.state, selection = state.selection;
  const block = blockRow(selection.node) || selection.$from.parent;
  let marks = state.storedMarks || selection.$from.marks();
  if (!selection.empty) {
    let intersection;
    state.doc.nodesBetween(selection.from, selection.to, node => {
      if (!node.isInline) return;
      intersection = intersection ? intersection.filter(mark => node.marks.some(other => other.eq(mark))) : node.marks;
    });
    marks = intersection || [];
  }
  return { revision, from: selection.from, to: selection.to,
    text: selection.empty ? '' : state.doc.textBetween(selection.from, selection.to, '\n', node => node.type.name === 'wf_embed' ? node.attrs.text : ''),
    plainFrom: plainOffset(state.doc, selection.from), plainTo: plainOffset(state.doc, selection.to),
    style: { blockToken: block.attrs.kind === 'heading' ? `h${block.attrs.level}` : block.attrs.kind === 'checklist' && block.attrs.checked ? 'checked' : block.attrs.kind,
      marks: marks.filter(mark => mark.type.name !== 'wf_run').map(mark => ({ type: mark.type.name, value: mark.attrs.value })),
      indentLevel: block.attrs.indentLevel || 0, align: block.attrs.align, bodySize: block.attrs.bodySize },
    canUndo: undoDepth(state) > 0, canRedo: redoDepth(state) > 0,
    outlineIndex: outlineIndexForBlock(block),
    empty: documentRows(state.doc).length === 1 && emptyBlock(documentRows(state.doc)[0].node), formatPainterActive: !!painter,
    ...(selection.empty ? {} : { fragment: selectionDocument(state) }) };
}
let sentBlocks = null, sentOrder = null; // 差量基线：load 后置空，下一次提交转全量
function commitNow() {
  if (loading || !current || !view) return;
  const parts = toNativeBlocks(view.state.doc);
  const order = parts.map(part => part.id);
  const token = pendingHostToken ? { hostToken: pendingHostToken } : {};
  if (sentBlocks) {
    const changed = {};
    let touched = false;
    for (const part of parts) {
      const key = wireKey(part.wire);
      if (sentBlocks.get(part.id) !== key) { changed[part.id] = part.wire; touched = true; }
    }
    const orderChanged = !sentOrder || sentOrder.length !== order.length
      || order.some((id, index) => sentOrder[index] !== id);
    // 无变化且没有宿主事务要确认时不再过桥（编号刷新等空转一律拦下）。
    if (!touched && !orderChanged && !pendingHostToken && !lastOperation) return;
    revision += 1;
    const doc = { blocks: parts.map(part => part.wire) };
    lastCommit = { revision, doc, ...token, operation: lastOperation };
    post({ event: 'docChanged', revision, order, ...(touched ? { changed } : {}), ...token, operation: lastOperation });
  } else {
    revision += 1;
    const doc = { blocks: parts.map(part => part.wire) };
    lastCommit = { revision, doc, ...token, operation: lastOperation };
    post({ event: 'docChanged', revision, doc, ...token, operation: lastOperation });
  }
  sentBlocks = new Map(parts.map(part => [part.id, wireKey(part.wire)]));
  sentOrder = order;
  scheduleOutline();
  pendingHostToken = undefined; lastOperation = undefined;
}
function commitSoon() {
  if (pendingCommit || loading) return;
  pendingCommit = true; const epoch = current?.epoch;
  queueMicrotask(() => { if (!pendingCommit) return; pendingCommit = false; if (epoch === current?.epoch) commitNow(); });
}
function updateUI() {
  if (!view || loading) return;
  post({ event: 'selectionChanged', selection: snapshot() });
  updateNumbering(); updateToolbar(); updateSelectionLayer(); updateSuggestions(); reportHeight();
}
function revealSelection() {
  const rect = view.coordsAtPos(view.state.selection.head);
  post({ event: 'revealRect', rect: { x: rect.left, y: rect.top, width: Math.max(1, rect.right - rect.left), height: rect.bottom - rect.top } });
}
// 语雀式大纲：上报标题块（id/层级/文本/内容坐标）。块级 DOM 自带
// data-block-id/data-kind/data-level（schema.js blockDOMAttrs），top 取
// getBoundingClientRect 叠加内部滚动量，与原生 updateViewport 的
// viewport.top 同一参考系——阅读位置判定与跳转都由原生完成，web 只报几何。
// 刷新点：load / 文档提交 / configure（字号重排）/ #root 尺寸变化（图片加载、
// 宽度重排都会走 ResizeObserver），统一 150ms 防抖。
let outlineTimer = undefined;
function collectOutline() {
  if (!view || loading) return;
  const scrollTop = window.scrollY || document.documentElement.scrollTop || 0;
  const entries = [];
  for (const el of document.querySelectorAll('.wf-block[data-kind="heading"]')) {
    const rect = el.getBoundingClientRect();
    entries.push({ id: el.dataset.blockId, level: Number(el.dataset.level) || 1,
      text: (el.querySelector('.wf-block-content')?.textContent || '').trim(),
      top: rect.top + scrollTop });
  }
  post({ event: 'outlineChanged', entries });
}
function scheduleOutline() {
  clearTimeout(outlineTimer);
  outlineTimer = setTimeout(collectOutline, 150);
}
function selectedBlocks(state = view.state) {
  const end = state.selection.empty ? state.selection.to : state.selection.to - 1;
  return documentRows(state.doc).filter(({ node, pos }) =>
    pos + 1 <= end && pos + node.nodeSize - 1 >= state.selection.from);
}
function wholeBlockSelection(state) {
  const { from, to, empty } = state.selection;
  return selectedBlocks(state).filter(({ node, pos }) =>
    empty || (from <= pos + 1 && to >= pos + node.nodeSize - 1));
}
function withBlockAttrs(node, attrs) {
  const next = { ...node.attrs, ...attrs };
  if (attrs.kind && attrs.kind !== 'ordered') next.listStart = null;
  if (attrs.kind && attrs.kind !== 'paragraph') next.bodySize = null;
  return blockType(node.type.schema, next.kind).create(next, node.content);
}
function changeBlocks(tr, attrs, blocks = selectedBlocks(tr)) {
  const changes = new Map(blocks.map(({ node, pos }) =>
    [pos, withBlockAttrs(node, typeof attrs === 'function' ? attrs(node) : attrs)]));
  return replaceDocumentRows(tr, documentRows(tr.doc).map(({ node, pos }) => changes.get(pos) || node));
}
function setBlock(attrs) {
  const tr = changeBlocks(closeHistory(view.state.tr), attrs);
  view.dispatch(tr.scrollIntoView()); view.focus();
}
function replaceTypingStyles(tr, styles = []) {
  const { from, to, empty } = tr.selection;
  const marks = styles.flatMap(({ type, value }) => {
    const mark = tr.doc.type.schema.marks[type];
    return mark && type !== 'wf_run' ? [mark.create({ value })] : [];
  });
  if (empty) return tr.setStoredMarks(marks);
  for (const [name, type] of Object.entries(tr.doc.type.schema.marks)) {
    if (name !== 'wf_run') tr.removeMark(from, to, type);
  }
  for (const mark of marks) tr.addMark(from, to, mark);
  return tr;
}
function format(id, toggle = true) {
  const mark = { bold: 'bold', italic: 'italic', underline: 'underline', strikethrough: 'strikethrough', highlight: 'highlight', inlineCode: 'code' }[id];
  if (mark) { toggleMark(view.state.schema.marks[mark])(view.state, view.dispatch); view.focus(); return; }
  if (/^heading[1-6]$/.test(id)) {
    const level = Number(id.at(-1)), repeated = toggle && selectedBlocks().every(({ node }) => node.attrs.kind === 'heading' && node.attrs.level === level);
    setBlock({ kind: repeated ? 'paragraph' : 'heading', level: repeated ? null : level });
  } else if (/^body[1-3]$/.test(id)) {
    const size = ({ body1: '12', body2: '16', body3: '18' })[id];
    setBlock({ kind: 'paragraph', level: null, bodySize: toggle && selectedBlocks().every(({ node }) => node.attrs.kind === 'paragraph' && node.attrs.bodySize === size) ? null : size });
  }
  else {
    const kind = ({ codeBlock: 'code', checkedChecklist: 'checklist' })[id] || id;
    const repeat = toggle && kind !== 'paragraph' && selectedBlocks().every(({ node }) => node.attrs.kind === kind && (kind !== 'checklist' || node.attrs.checked === (id === 'checkedChecklist')));
    setBlock({ kind: repeat ? 'paragraph' : kind, checked: kind === 'checklist' ? id === 'checkedChecklist' : null, level: null, bodySize: null });
  }
}
function setMark(type, value) {
  const { state } = view, markType = state.schema.marks[type], tr = closeHistory(state.tr);
  if (state.selection.empty) {
    value == null ? tr.removeStoredMark(markType) : tr.addStoredMark(markType.create({ value }));
    if (type === 'highlightColor') tr.removeStoredMark(state.schema.marks.highlight);
  } else {
    tr.removeMark(state.selection.from, state.selection.to, markType);
    if (type === 'highlightColor') tr.removeMark(state.selection.from, state.selection.to, state.schema.marks.highlight);
    if (value != null) tr.addMark(state.selection.from, state.selection.to, markType.create({ value }));
  }
  view.dispatch(tr); view.focus();
}
function insertFragment(wire, { whole = false, hostToken } = {}) {
  const doc = fromNative(view.state.schema, wire, { newIDs: !whole });
  let tr = closeHistory(view.state.tr);
  if (whole) tr.replaceWith(0, tr.doc.content.size, doc.content);
  else {
    const rows = documentRows(doc);
    const slice = wire.wholeBlocks ? new Slice(doc.content, 0, 0)
      : rows.length === 1 ? new Slice(rows[0].node.content, 0, 0)
      : Slice.maxOpen(doc.content);
    tr.replaceSelection(slice);
  }
  view.dispatch(hostHistory(tr, hostToken).scrollIntoView()); view.focus();
}
function updateEmbed(id, value) {
  const matches = [];
  view.state.doc.descendants((node, pos) => { if (node.type.name === 'wf_embed' && node.attrs.embed.id === id) matches.push({ node, pos }); });
  const found = matches[0]; if (!found) return false;
  const tr = closeHistory(view.state.tr).setNodeMarkup(found.pos, undefined, { ...found.node.attrs, embed: { ...found.node.attrs.embed, ...value } });
  // Older repeated DrawIO saves could leave duplicate copies of one drawing ID.
  if (found.node.attrs.embed.type === 'diagram') {
    for (const duplicate of matches.slice(1).reverse()) {
      const resolved = tr.doc.resolve(duplicate.pos), parent = resolved.parent;
      const rows = documentRows(tr.doc);
      if (parent.childCount === 1 && rows.length > 1) {
        replaceDocumentRows(tr, rows.filter(({ pos }) => pos !== resolved.before()).map(({ node }) => node));
      }
      else tr.delete(duplicate.pos, duplicate.pos + duplicate.node.nodeSize);
    }
  }
  view.dispatch(tr);
  return true;
}
function insertText(text) {
  const lines = String(text).split(/\r\n?|\n/);
  if (lines.length === 1) { view.dispatch(closeHistory(view.state.tr).insertText(text)); return; }
  const { state } = view, attrs = state.selection.$from.parent.attrs;
  const marks = state.storedMarks || state.selection.$from.marks();
  const blocks = lines.map(line => blockType(state.schema, attrs.kind).create({ ...attrs, id: uuid(), checklist: null,
    checked: attrs.kind === 'checklist' ? false : attrs.checked }, line ? state.schema.text(line, marks) : null));
  const document = documentFromRows(state.schema, blocks);
  view.dispatch(closeHistory(state.tr).replaceSelection(Slice.maxOpen(document.content)).scrollIntoView());
}
function positionNearPoint(x, y) {
  const blocks = Array.from(view.dom.querySelectorAll('.wf-block-content'));
  if (!blocks.length) return 1;
  const last = blocks.at(-1).getBoundingClientRect();
  if (y > last.bottom) return TextSelection.atEnd(view.state.doc).from;
  let nearest = blocks[0], distance = Infinity;
  for (const element of blocks) {
    const rect = element.getBoundingClientRect(), next = Math.max(rect.top - y, y - rect.bottom, 0);
    if (next < distance) { nearest = element; distance = next; }
  }
  const rect = nearest.getBoundingClientRect();
  const hit = view.posAtCoords({ left: Math.max(rect.left + .5, Math.min(rect.right - .5, x)), top: Math.max(rect.top + .5, Math.min(rect.bottom - .5, y)) });
  return hit?.pos ?? 1;
}
function enterTransaction(state) {
  const block = state.selection.$from.parent;
  if (block.type === state.schema.nodes.heading) {
    const tr = state.tr.deleteSelection(), { $from } = tr.selection;
    const type = state.schema.nodes.wf_block;
    const attrs = { id: uuid(), indentLevel: block.attrs.indentLevel, align: block.attrs.align, emptyRuns: true };
    if ($from.parentOffset === 0 && !emptyBlock($from.parent)) return tr.insert($from.before(), type.create(attrs));
    return tr.split($from.pos, 1, [{ type, attrs }]);
  }
  if (state.selection.empty && emptyBlock(block) && ['bullet', 'ordered', 'checklist', 'quote', 'code'].includes(block.attrs.kind)) {
    if (isList(block.attrs) && block.attrs.indentLevel > 0) return indentTransaction(state, -1);
    if (isList(block.attrs)) {
      const rows = documentRows(state.doc).map(({ node }) => node === block
        ? withBlockAttrs(node, { kind: 'paragraph', checked: null }) : node);
      const lifted = standardListChange(state, liftListItem(state.schema.nodes.list_item), rows);
      if (lifted) return closeHistory(lifted);
    }
    return changeBlocks(closeHistory(state.tr), { kind: 'paragraph', checked: null });
  }
  const split = isList(block.attrs) ? splitListItemKeepMarks(state.schema.nodes.list_item) : splitBlock;
  let result;
  split(state, tr => {
    const reset = block.attrs.kind === 'divider';
    const kind = reset ? 'paragraph' : block.attrs.kind;
    const marks = tr.storedMarks;
    tr.setNodeMarkup(tr.selection.$from.before(), blockType(state.schema, kind), { ...block.attrs, id: uuid(), kind,
      level: reset ? null : block.attrs.level, checked: kind === 'checklist' ? false : null,
      listStart: null, checklist: null, emptyRuns: true });
    if (marks) tr.ensureMarks(marks);
    result = tr;
  });
  return result;
}

function enter(state, dispatch) {
  imeCommittedAt = 0;
  const { $from, $to } = state.selection;
  if ($from.sameParent($to)) {
    const tr = enterTransaction(state);
    if (!tr) return false;
    dispatch(tr.scrollIntoView());
  } else {
    // Delete across rows first, then use the command for the surviving row.
    const tr = state.tr.deleteSelection();
    const result = enterTransaction(EditorState.create({ doc: tr.doc, selection: tr.selection }));
    if (result) {
      for (const step of result.steps) tr.step(step);
      tr.setSelection(result.selection);
      if (result.storedMarks) tr.ensureMarks(result.storedMarks);
    }
    dispatch(tr.scrollIntoView());
  }
  return true;
}

function isEmptyListItem(state) {
  const { empty, $from } = state.selection;
  return empty && isList($from.parent.attrs) && emptyBlock($from.parent);
}

function startComposition(owner) {
  compositionActive = true;
  compositionInput = undefined;
  const { selection, storedMarks } = owner.state;
  const { $from, $to, empty } = selection;
  const blockID = $from.parent.attrs.id;
  if ($from.parent.isTextblock && $from.sameParent($to) && blockID) {
    const marks = storedMarks ?? (empty ? $from.marks() : $from.marksAcross($to));
    compositionInput = { blockID, marks: marks ?? [] };
  }
  traceIme({ e: 'cs' });
  return false;
}

function normalizeCompositionEdit(state, nativeEdit) {
  const input = compositionInput;
  const edit = input?.edit;
  const composition = nativeEdit.getMeta('composition');
  if (!edit || composition == null || !nativeEdit.docChanged || edit.doc !== state.doc) return nativeEdit;
  input.edit = undefined;

  const [step] = nativeEdit.steps;
  if (nativeEdit.steps.length !== 1 || !(step instanceof ReplaceStep) ||
      step.from > edit.from || step.to < edit.to) return nativeEdit;
  // WebKit can remove the whole list item when clearing its marked text. Its
  // input range identifies the text to change, even if the DOM diff spans rows.
  const tr = state.tr;
  if (edit.text) tr.replaceWith(edit.from, edit.to, state.schema.text(edit.text, input.marks));
  else tr.delete(edit.from, edit.to);
  if (tr.doc.eq(nativeEdit.doc)) return nativeEdit;
  return tr.setSelection(TextSelection.create(tr.doc, edit.from + edit.text.length))
    .setMeta('composition', composition).setTime(nativeEdit.time).scrollIntoView();
}

function handleBeforeInput(owner, event) {
  if (!editable() || event.target !== owner.dom) return false;
  if (event.inputType === 'deleteCompositionText' || event.inputType === 'insertFromComposition') {
    const input = compositionInput;
    if (!input) return false;
    input.edit = undefined;
    const text = event.inputType === 'deleteCompositionText' ? '' : event.data;
    const range = event.getTargetRanges?.()[0];
    if (!range || typeof text !== 'string') return false;
    const { doc } = owner.state;
    const from = owner.posAtDOM(range.startContainer, range.startOffset);
    const to = owner.posAtDOM(range.endContainer, range.endOffset);
    const $from = doc.resolve(from);
    if (from <= to && $from.sameParent(doc.resolve(to)) && $from.parent.attrs.id === input.blockID) {
      input.edit = { doc, from, to, text };
    }
    return false;
  }
  if (event.inputType !== 'insertParagraph' || !event.cancelable) return false;
  // WKWebView 的原生回车可以直接到 beforeinput。由编辑器分段才能保留列表块和原有属性。
  event.preventDefault();
  if (compositionActive || owner.composing || event.isComposing) return true;
  // 先让当前文字和光标进入编辑器状态，再判断是否应退出空列表。
  owner.domObserver.forceFlush();
  owner.domObserver.flush();
  if (isEmptyListItem(owner.state) && isRecentImeCommit(imeCommittedAt)) return true;
  if (popup) popupKey('Enter');
  else enter(owner.state, owner.dispatch);
  return true;
}
function standardListChange(state, command, rows) {
  let result;
  command(state, tr => {
    const edited = documentRows(tr.doc);
    if (edited.length !== rows.length || edited.some(({ node }, index) => node.attrs.id !== rows[index].attrs.id)) return;
    for (const [index, { node, pos }] of edited.entries()) {
      if (!node.sameMarkup(rows[index])) tr.setNodeMarkup(pos, rows[index].type, rows[index].attrs);
    }
    if (tr.doc.eq(documentFromRows(state.schema, rows))) result = tr;
  });
  return result;
}
function indentTransaction(state, delta) {
  const rows = documentRows(state.doc);
  const positions = new Set(selectedBlocks(state).map(({ pos }) => pos));
  const selected = rows.flatMap(({ pos }, index) => positions.has(pos) ? [index] : []);
  const attrs = rows.map(({ node }) => node.attrs);
  const changed = shiftedBlocks(attrs, selected, delta);
  if (changed.every((value, index) => value === attrs[index])) return null;
  const target = rows.map(({ node }, index) => changed[index] === attrs[index] ? node : withBlockAttrs(node, changed[index]));
  const standard = delta > 0 ? sinkListItem : liftListItem;
  const listEdit = selected.every(index => isList(attrs[index]))
    ? standardListChange(state, standard(state.schema.nodes.list_item), target) : undefined;
  return closeHistory(listEdit || replaceDocumentRows(state.tr, target));
}

function adjustIndent(delta) {
  const tr = indentTransaction(view.state, delta);
  if (!tr) return;
  view.dispatch(tr.scrollIntoView()); view.focus();
}
function clearGhost(redraw = true) {
  ghostRequest += 1;
  if (!ghost.text) { if (redraw) ghostVersion += 1; return; }
  ghost = { text: '', anchor: -1, documentID: '', epoch: '' };
  ghostVersion += 1;
  if (redraw && view) view.dispatch(view.state.tr.setMeta('wfGhost', true));
}
function scheduleGhost() {
  clearTimeout(ghostTimer);
  clearGhost(false);
  if (!settings.ghostEnabled || settings.readOnly || loading || !current || !view || view.composing) return;
  const { selection } = view.state;
  if (!selection.empty) return;
  const before = selection.$from.parent.textBetween(0, selection.$from.parentOffset, '', '\uFFFC');
  if (before.length < 8) return;
  const request = ++ghostRequest, anchor = selection.head;
  const documentID = current.documentID, epoch = current.epoch;
  ghostTimer = setTimeout(() => {
    action('ghostRequest', { context: before.slice(-500), documentID, epoch, anchor, request });
  }, 900);
}
function acceptGhost() {
  const text = ghost.text;
  clearGhost(false);
  insertText(text);
}
function applyGhost(payload) {
  if (settings.readOnly || !view || !current || payload.documentID !== current.documentID
      || payload.epoch !== current.epoch || payload.request !== ghostRequest) return false;
  const text = String(payload.text || '').replace(/\s+/g, ' ').trim().slice(0, 80);
  if (!text || !view.state.selection.empty || view.state.selection.head !== payload.anchor) return false;
  ghost = { text, anchor: payload.anchor, documentID: payload.documentID, epoch: payload.epoch };
  ghostVersion += 1;
  view.dispatch(view.state.tr.setMeta('wfGhost', true));
  return true;
}
function matchesShortcut(binding, event) {
  const key = event.key.toLowerCase();
  return (key === binding.key || key === binding.typedKey)
    && event.metaKey === binding.meta && event.shiftKey === binding.shift
    && event.altKey === binding.alt && event.ctrlKey === binding.ctrl;
}
function handleKeyDown(owner, event) {
  if (event.key === 'Enter' && !event.shiftKey) {
    const block = owner.state.selection.$from.parent;
    traceIme({ e: 'kd', code: event.keyCode, ic: !!event.isComposing, comp: !!owner.composing,
      act: compositionActive, kind: block.attrs.kind, empty: emptyBlock(block) });
    // 组合结束但文字尚未落到空列表项时，普通回车也可能仍属于本次提交。
    const pendingListInput = isEmptyListItem(owner.state) ? imeCommittedAt : 0;
    if (compositionActive || event.isComposing || isImeCommitEnter(event, pendingListInput)) {
      traceIme({ e: 'sw', code: event.keyCode, act: compositionActive });
      event.preventDefault();
      return true;
    }
  }
  if (event.isComposing || view.composing) return false;
  if (editable()) {
    const binding = settings.editorShortcuts?.find(item => matchesShortcut(item, event));
    if (binding) {
      if (binding.action === 'undo' || binding.action === 'redo') command(binding.action);
      else format(binding.action);
      return true;
    }
    if (settings.removedEditorShortcuts?.some(item => matchesShortcut(item, event))) return true;
  }
  if (popup && ['ArrowUp', 'ArrowDown', 'Enter', 'Escape'].includes(event.key)) {
    event.preventDefault(); popupKey(event.key); return true;
  }
  if (event.key === 'Escape') {
    if (ghost.text) { clearGhost(); return true; }
    if (painter) { painter = undefined; return true; }
    // 选中样式条还开着时，Esc 只收起它，不把「关闭编辑」的语义传给宿主。
    if (!toolbar.hidden) {
      dismissedToolbarSelection = view.state.selection;
      updateToolbar();
      return true;
    }
    closePopups(); post({ event: 'escapePressed' }); return true;
  }
  if (!editable()) return false;
  if (event.key === 'Tab' && !event.shiftKey && ghost.text && view.state.selection.empty) { acceptGhost(); return true; }
  if (event.key === 'Tab') { adjustIndent(event.shiftKey ? -1 : 1); return true; }
  // 正文第一行行首按左方向键：把焦点交还标题栏，与标题的回车/右方向键接力互补。
  if (event.key === 'ArrowLeft' && !event.shiftKey && !event.metaKey && !event.ctrlKey && !event.altKey
      && view.state.selection.empty && view.state.selection.$from.pos === 1) {
    post({ event: 'leftEdgePressed' }); return true;
  }
  if (event.key === 'Enter' && !event.shiftKey) return enter(view.state, view.dispatch);
  if (event.key === 'Backspace' && view.state.selection.empty && view.state.selection.$from.parentOffset === 0) {
    if (blockAt().attrs.indentLevel > 0) { adjustIndent(-1); return true; }
    if (blockAt().attrs.kind !== 'paragraph') { setBlock({ kind: 'paragraph', level: null, checked: null }); return true; }
    return joinBackward(view.state, view.dispatch, view);
  }
  return false;
}
function markdownRules() {
  // 规则表与抑制谓词在 input-rules.js（纯模块，可单测）；这里只做 view 相关
  // 的装配（取位置、写事务）。规则顺序有意义：** 必须先于 *，否则 **x** 会
  // 先命中 italic。
  return inputRules({ rules: inputRuleSpecs.map(spec => new InputRule(spec.pattern, (state, match, start, end) => {
    const from = state.selection.$from;
    const context = { parentKind: from.parent.attrs.kind,
      atLineEnd: end === from.end(),
      precedingChar: start > from.start() ? state.doc.textBetween(start - 1, start) : null,
      match };
    if (suppressed(spec, context)) return null;
    if (spec.type === 'block') {
      const pos = from.before();
      const tr = closeHistory(state.tr).delete(start, end);
      return changeBlocks(tr, spec.attrs(match), [{ node: tr.doc.nodeAt(pos), pos }]);
    }
    if (spec.type === 'divider') {
      const pos = from.before();
      const rows = documentRows(state.doc);
      const index = rows.findIndex(row => row.pos === pos);
      const line = state.schema.nodes.wf_block.create({ ...from.parent.attrs, kind: 'divider' }, state.schema.text('\uFFFC'));
      const nodes = rows.map(row => row.pos === pos ? line : row.node);
      if (index === rows.length - 1) nodes.push(state.schema.nodes.wf_block.create({ id: uuid(), kind: 'paragraph' }));
      const tr = replaceDocumentRows(closeHistory(state.tr), nodes);
      return tr.setSelection(TextSelection.create(tr.doc, documentRows(tr.doc)[index + 1].pos + 1));
    }
    if (spec.type === 'link') {
      return closeHistory(state.tr).insertText(match[1], start, end)
        .addMark(start, start + match[1].length, state.schema.marks.link.create({ value: match[2] }));
    }
    const mark = state.schema.marks[spec.mark].create();
    return closeHistory(state.tr).insertText(match[1], start, end)
      .addMark(start, start + match[1].length, mark).addStoredMark(mark);
  })) });
}
// 代码块高亮按块缓存：highlightAuto 扫几十种语言，缓存键原来只是文本相等，
// 代码块里每打一个字就全量重跑。检出语言后改用单语法高亮，命中快一个数量级。
const highlightSpans = (id, text) => {
  const cached = syntaxCache.get(id);
  if (cached?.text === text) return cached.spans;
  highlightRuns += 1;
  // language：string 已检出；null 试过没检出（不再重扫）；undefined 还没试过。
  // 短文本不锁语言，避免开头几个字符误检；块长过 32 字符的首次检测才缓存。
  let language = cached ? cached.language : undefined, value = '';
  if (language) {
    try { value = hljs.highlight(text, { language, ignoreIllegals: true }).value; }
    catch (_) { language = undefined; }
  }
  if (!language && language !== null) {
    highlightAutos += 1;
    const result = hljs.highlightAuto(text); value = result.value; language = result.language ?? null;
  }
  if (text.length < 32) language = undefined;
  const template = document.createElement('div'); template.innerHTML = value;
  const spans = []; let offset = 0;
  const walk = (dom, classes = '') => {
    if (dom.nodeType === 3) { if (classes && dom.textContent.length) spans.push({ from: offset, to: offset + dom.textContent.length, classes }); offset += dom.textContent.length; }
    else for (const child of dom.childNodes) walk(child, [classes, dom.className || ''].filter(Boolean).join(' '));
  };
  walk(template);
  syntaxCache.set(id, { text, language, spans });
  return spans;
};
const integration = $prose(() => new Plugin({
  appendTransaction(transactions, old, state) {
    for (const tr of transactions) for (const step of tr.steps) {
      if (step instanceof HostHistoryStep && !loading) { pendingHostToken = step.token; lastOperation = step.operation; }
    }
    if (!transactions.some(tr => tr.docChanged)) return null;
    // WebKit can remove a block's DOM while replacing marked text, leaving an
    // unstyled paragraph. Keep the identity and formatting of the edited block
    // for every kind — list items lose their markers just like paragraphs lose text style.
    const { $from, $to } = old.selection;
    const originalBlock = $from.parent;
    const rows = documentRows(state.doc);
    const oldRows = documentRows(old.doc);
    const composingBlockIndex = originalBlock.isTextblock && $from.sameParent($to) && originalBlock.attrs.id != null
      && oldRows.length === rows.length
      && transactions.some(tr => tr.docChanged && tr.getMeta('composition') != null)
      ? oldRows.findIndex(({ pos }) => pos === $from.before()) : -1;
    const seen = new Set(), tr = state.tr;
    const empties = [];
    rows.forEach(({ node, pos }) => {
      if (!emptyBlock(node)) node.forEach((child, offset) => { if (child.type.name === 'wf_empty') empties.push({ from: pos + 1 + offset, to: pos + 1 + offset + child.nodeSize }); });
    });
    for (const range of empties.reverse()) tr.delete(range.from, range.to);
    for (const { node, pos } of documentRows(tr.doc)) {
      if (!node.attrs.id || seen.has(node.attrs.id)) {
        tr.setNodeMarkup(pos, undefined, { ...node.attrs, id: uuid(), checklist: null, checked: node.attrs.kind === 'checklist' ? false : node.attrs.checked });
      }
      seen.add(tr.doc.nodeAt(pos).attrs.id);
    }
    if (composingBlockIndex >= 0 && !rows[composingBlockIndex].node.attrs.id) {
      const repaired = documentRows(tr.doc).map(({ node }, index) => index === composingBlockIndex
        ? withBlockAttrs(node, originalBlock.attrs) : node);
      replaceDocumentRows(tr, repaired);
    }
    const boundary = historyBoundary(transactions, state);
    if (tr.docChanged) return (boundary ? closeHistory(tr) : tr).setMeta('addToHistory', false);
    return boundary;
  },
  props: {
    handleKeyDown,
    dragCopies: () => false,
    handleDrop: blockDrop,
    handleScrollToSelection() { if (!settings.grows) return false; revealSelection(); return true; },
    handleDOMEvents: {
      beforeinput: handleBeforeInput,
      copy: (_, event) => copySelection(event, false), cut: (_, event) => copySelection(event, true),
      paste: (_, event) => { if (!editable()) return false; event.preventDefault(); action('paste'); return true; },
      drop: (_, event) => { if (!editable() || !event.dataTransfer?.files?.length) return false;
        event.preventDefault(); const hit = view.posAtCoords({ left: event.clientX, top: event.clientY });
        if (hit) view.dispatch(view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(hit.pos))));
        Promise.all(Array.from(event.dataTransfer.files).map(file => new Promise(resolve => { const reader = new FileReader(); reader.onload = () => resolve({ name: file.name, data: String(reader.result).split(',')[1] }); reader.readAsDataURL(file); })))
          .then(files => action('dropFiles', { files })); return true; },
      compositionstart: startComposition,
      compositionupdate: () => { compositionActive = true; traceIme({ e: 'cu' }); return false; },
      compositionend: () => {
        compositionActive = false;
        imeCommittedAt = Date.now();
        if (!compositionInput?.edit?.text) compositionInput = undefined;
        traceIme({ e: 'ce' });
        return false;
      },
      focus: () => { post({ event: 'focusChanged', focused: true }); return false; },
      blur: () => { post({ event: 'focusChanged', focused: false }); return false; },
      contextmenu: (_, event) => { event.preventDefault(); showContextMenu(event.clientX, event.clientY); return true; },
    },
    decorations(state) {
      const head = state.selection.empty ? state.selection.head : -1;
      if (syntaxDocument === state.doc && renderedGhostVersion === ghostVersion && renderedGhostAnchor === head) return syntaxDecorations;
      const decorations = [], codeGroups = [];
      const rows = documentRows(state.doc);
      const tail = rows.at(-1);
      if (tail) decorations.push(Decoration.node(tail.pos, tail.pos + tail.node.nodeSize, { 'data-wf-last': '' }));
      let group;
      rows.forEach(({ node, pos }) => {
        if (node.attrs.kind !== 'code') { group = undefined; return; }
        if (!group) { group = { id: node.attrs.id, lines: [], text: '' }; codeGroups.push(group); }
        if (group.lines.length) group.text += '\n';
        group.lines.push({ node, pos, offset: group.text.length });
        group.text += node.textContent;
      });
      for (const group of codeGroups) {
        let spans = [], spanIndex = 0;
        if (group.text.trim() && group.text.length <= 100000) {
          try { spans = highlightSpans(group.id, group.text); } catch (_) {}
        }
        group.lines.forEach(({ node, pos, offset }, index) => {
          decorations.push(Decoration.node(pos, pos + node.nodeSize, {
            'data-code-group': group.id, 'data-code-start': String(index === 0),
            'data-code-end': String(index === group.lines.length - 1),
          }));
          const end = offset + node.textContent.length;
          while (spanIndex < spans.length && spans[spanIndex].to <= offset) spanIndex += 1;
          for (let i = spanIndex; i < spans.length && spans[i].from < end; i += 1) {
            const span = spans[i], from = Math.max(offset, span.from), to = Math.min(end, span.to);
            if (from < to) decorations.push(Decoration.inline(pos + 1 + from - offset, pos + 1 + to - offset, { class: span.classes }));
          }
        });
      }
      rows.forEach(({ node, pos }) => {
        // 行内日期只加视图层装饰，不进文档模型，也不影响按块差量提交。
        if (settings.inlineDateReminders !== false) {
          let spans = dateSpansCache.get(node);
          if (spans === undefined) {
            spans = []; let offset = 0;
            node.forEach(child => {
              if (child.isText) {
                INLINE_DATE.lastIndex = 0;
                for (let match; (match = INLINE_DATE.exec(child.text)); ) {
                  spans.push({ start: offset + match.index, end: offset + match.index + match[0].length });
                  if (!match[0].length) break;
                }
              }
              offset += child.nodeSize;
            });
            dateSpansCache.set(node, spans);
          }
          // 块上已设提醒（含行内日期所在普通段落）时给日期词加标记，提醒状态在正文里可见。
          const reminded = node.attrs.checklist?.reminderAt != null ? ' wf-inline-date-reminded' : '';
          for (const span of spans) decorations.push(Decoration.inline(pos + 1 + span.start, pos + 1 + span.end, { class: 'wf-inline-date' + reminded }));
        }
      });
      if (ghost.text && head === ghost.anchor && ghost.documentID === current?.documentID && ghost.epoch === current?.epoch && !settings.readOnly) {
        decorations.push(Decoration.widget(head, () => {
          const element = document.createElement('span');
          element.className = 'wf-ghost'; element.textContent = ghost.text; element.contentEditable = 'false';
          return element;
        }, { side: 1, key: 'wf-ghost', ignoreSelection: true, marks: [] }));
      }
      // 顺带清掉已删除代码块的缓存条目：长会话里删块不攒垃圾。
      if (syntaxCache.size) {
        const alive = new Set(codeGroups.map(group => group.id));
        for (const id of syntaxCache.keys()) if (!alive.has(id)) syntaxCache.delete(id);
      }
      syntaxDocument = state.doc; renderedGhostVersion = ghostVersion; renderedGhostAnchor = head;
      syntaxDecorations = DecorationSet.create(state.doc, decorations); return syntaxDecorations;
    },
  },
  view: () => ({ update: (next, previous) => {
    const changed = !loading && current && !next.state.doc.eq(previous.doc);
    if (changed) commitSoon();
    if (changed) scheduleGhost();
    else if (ghost.text && next.state.selection.head !== ghost.anchor) clearGhost();
    queueMicrotask(updateUI);
  } }),
}));

function copySelection(event, cutting) {
  if (!current || view.state.selection.empty) return false;
  event.preventDefault(); const selection = snapshot();
  event.clipboardData?.setData('text/plain', selection.text);
  action('copy', { doc: selection.fragment, ...clipboardBoundaries(view.state.selection) });
  if (cutting && editable()) view.dispatch(closeHistory(view.state.tr).deleteSelection());
  return true;
}

function deleteChecklistBlock(blockView) {
  if (!editable() || !view) return;
  const pos = blockView.getPos();
  const node = typeof pos === 'number' ? view.state.doc.nodeAt(pos) : null;
  if (!node || node.attrs.kind !== 'checklist') return;
  const rows = documentRows(view.state.doc).filter(row => row.pos !== pos).map(row => row.node);
  const tr = replaceDocumentRows(closeHistory(view.state.tr), rows);
  view.dispatch(tr.scrollIntoView());
  view.focus();
}

class BlockView {
  constructor(node, _, getPos) {
    this.node = node; this.getPos = getPos;
    this.dom = document.createElement('div'); this.dom.dataset.wfBlock = '';
    this.marker = button('', '切换检查项', () => {
      if (!editable() || this.node.attrs.kind !== 'checklist') return;
      const checked = !this.node.attrs.checked;
      view.dispatch(closeHistory(view.state.tr).setNodeMarkup(getPos(), undefined, { ...this.node.attrs, checked,
        checklist: { ...(this.node.attrs.checklist || {}), completedAt: checked ? nativeTime() : null } }));
    }); this.marker.className = 'wf-marker';
    const tag = node.type.name === 'heading' ? node.type.spec.toDOM(node)[0] : 'div';
    this.contentDOM = document.createElement(tag); this.contentDOM.className = 'wf-block-content';
    this.reminder = button('♧', '设置检查项提醒', () => {
      if (!editable()) return;
      const rect = this.reminder.getBoundingClientRect();
      action('reminder', { blockID: this.node.attrs.id, rect: { x: rect.x, y: rect.y, width: rect.width, height: rect.height } });
    }); this.reminder.className = 'wf-reminder';
    // 检查项行尾删除：与旧 NativeTextView 的 drawChecklistDeleteGlyph 同一行为契约
    // （hover 哪一行显示哪一行、点一下删整项、无确认、走编辑器 undo）。删除是通用
    // 操作，不受 checklistReminders 开关约束——笔记宿主该开关为 false。
    this.deleteButton = button('', '删除检查事项', () => deleteChecklistBlock(this));
    this.deleteButton.className = 'wf-delete';
    this.deleteButton.innerHTML = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M2.5 4h11M6 4V2.4h4V4M4.2 4l.65 9.1h6.3L11.8 4M6.5 6.6v4.4M9.5 6.6v4.4"/></svg>';
    this.dom.append(this.marker, this.contentDOM, this.reminder, this.deleteButton); this.update(node);
  }
  update(node) {
    if (node.type !== this.node.type || (node.type.name === 'heading' && node.attrs.level !== this.node.attrs.level)) return false;
    this.node = node;
    const attrs = node.attrs;
    if (this.boundID !== attrs.id) { if (this.boundID) markerRegistry.delete(this.boundID); this.boundID = attrs.id; }
    if (attrs.id) markerRegistry.set(attrs.id, this.marker);
    applyBlockDOMAttrs(this.dom, attrs);
    this.dom.className = `wf-block wf-${attrs.kind}${attrs.checked ? ' wf-checked' : ''}${emptyBlock(node) ? ' wf-is-empty' : ''}`;
    this.dom.style.setProperty('--indent', attrs.indentLevel || 0);
    this.dom.style.textAlign = attrs.align || 'left';
    this.contentDOM.style.fontSize = attrs.kind === 'heading' ? `${attrs.level === 1 ? 18 : attrs.level === 2 ? 16 : 14}px` : attrs.bodySize ? `${attrs.bodySize}px` : '';
    // ordered 直接写真值编号：update() 会重置 marker 文本，写已知值就省掉
    // updateNumbering 在同一帧里的第二次写（以前列表尾部打字每键白写一遍）。
    this.marker.textContent = attrs.kind === 'bullet' ? '•' : attrs.kind === 'checklist' ? (attrs.checked ? '✓' : '') : attrs.kind === 'ordered' ? `${numberedMarkers.get(attrs.id) ?? 1}.` : '';
    this.marker.disabled = !editable(); this.marker.tabIndex = -1;
    this.marker.setAttribute('role', attrs.kind === 'checklist' ? 'checkbox' : 'presentation');
    this.marker.setAttribute('aria-checked', String(!!attrs.checked));
    this.marker.setAttribute('aria-label', `${attrs.checked ? '取消完成' : '完成'}：${node.textContent || '空白检查项'}`);
    this.reminder.hidden = !editable() || attrs.kind !== 'checklist' || !settings.checklistReminders;
    this.reminder.classList.toggle('has-reminder', attrs.checklist?.reminderAt != null);
    // 只依赖同步的 attrs.kind。不能挂 editable()：NodeView 首次构造可能早于
    // current/settings 到达，一旦那时被设成 hidden，文档未变时 update() 不会重跑，
    // 按钮就永久隐藏了（真机上表现为「功能没实现」）。只读由 CSS .wf-readonly 隐藏，
    // 点击时 deleteChecklistBlock 还有 editable() 兜底。configure() 也会刷新这一项。
    this.deleteButton.hidden = attrs.kind !== 'checklist';
    this.contentDOM.dataset.placeholder = settings.placeholder || '';
    return true;
  }
  stopEvent(event) { return !!event.target.closest('button'); }
  ignoreMutation(mutation) { return mutation.type !== 'selection' && !this.contentDOM.contains(mutation.target); }
  destroy() { if (this.boundID && markerRegistry.get(this.boundID) === this.marker) markerRegistry.delete(this.boundID); }
}

class EmbedView {
  constructor(node, _, getPos) {
    this.node = node; this.getPos = getPos; this.dom = document.createElement('span');
    this.dom.className = 'wf-embed'; this.dom.contentEditable = 'false'; this.render();
  }
  render() {
    this.dom.replaceChildren(); const embed = this.node.attrs.embed;
    this.dom.dataset.embedId = embed.id; this.dom.dataset.type = embed.type;
    if (embed.type === 'table') { this.renderTable(); return; }
    if (embed.type === 'formula') { this.renderFormula(); return; }
    if (embed.src && (embed.type === 'diagram' || embed.image)) {
      const image = document.createElement('img'); image.src = embed.src; image.alt = image.title = embed.name || '图片';
      if (embed.width) image.style.width = `${embed.width}px`;
      if (embed.height) image.style.height = `${embed.height}px`;
      image.addEventListener('load', reportHeight);
      image.addEventListener('dblclick', event => { event.preventDefault(); const editing = embed.type === 'diagram' && editable(); action(editing ? 'editDiagram' : 'previewImage', { id: editing ? embed.id : embed.assetKey || embed.id }); });
      this.dom.append(image);
      if (editable() && embed.type === 'attachment' && embed.image) {
        const handle = button('', '拖动调整图片大小', () => {}); handle.className = 'wf-image-resize';
        handle.addEventListener('pointerdown', event => {
          event.preventDefault(); event.stopPropagation(); handle.setPointerCapture(event.pointerId);
          const width = image.getBoundingClientRect().width, ratio = image.naturalWidth / image.naturalHeight || 1, x = event.clientX;
          let next = width;
          const move = value => { next = Math.max(48, Math.min(1600, width + value.clientX - x)); image.style.width = `${next}px`; image.style.height = `${next / ratio}px`; reportHeight(); };
          const end = () => { handle.removeEventListener('pointermove', move); handle.removeEventListener('pointerup', end); updateEmbed(embed.id, { width: next, height: next / ratio }); };
          handle.addEventListener('pointermove', move); handle.addEventListener('pointerup', end, { once: true });
        });
        this.dom.append(handle);
      }
    } else {
      this.dom.append(button(`▧ ${embed.name || '附件'}`, embed.name || '打开附件', () => action('openAttachment', { id: embed.assetKey || embed.id })));
    }
  }
  renderTable() {
    const embed = this.node.attrs.embed, rows = embed.rows || [['']], table = document.createElement('table');
    this.dom.classList.add('wf-table-wrap');
    rows.forEach((row, r) => {
      const tr = document.createElement('tr');
      row.forEach((text, c) => {
        const td = document.createElement('td'), field = document.createElement('textarea'); field.value = text;
        field.readOnly = !editable(); field.spellcheck = !!settings.spellChecking; field.rows = Math.max(1, text.split('\n').length); field.setAttribute('aria-label', `表格第${r + 1}行第${c + 1}列`);
        field.addEventListener('input', () => {
          const next = structuredClone(this.node.attrs.embed.rows); next[r][c] = field.value;
          field.rows = Math.max(1, field.value.split('\n').length); updateEmbed(embed.id, { rows: next }); reportHeight();
        });
        field.addEventListener('focus', () => post({ event: 'focusChanged', focused: true }));
        field.addEventListener('keydown', event => {
          if (event.key !== 'Tab') return;
          event.preventDefault(); const fields = Array.from(this.dom.querySelectorAll('textarea')), index = fields.indexOf(field) + (event.shiftKey ? -1 : 1);
          if (fields[index]) fields[index].focus();
        });
        td.append(field); tr.append(td);
      }); table.append(tr);
    });
    this.dom.append(table);
    if (editable()) {
      const controls = document.createElement('span'); controls.className = 'wf-embed-controls';
      controls.append(button('+ 行', '增加一行', () => { const current = this.node.attrs.embed.rows; updateEmbed(embed.id, { rows: [...current, current[0].map(() => '')] }); }),
        button('+ 列', '增加一列', () => updateEmbed(embed.id, { rows: this.node.attrs.embed.rows.map(row => [...row, '']) })),
        button('− 行', '删除最后一行', () => { const current = this.node.attrs.embed.rows; if (current.length > 1) updateEmbed(embed.id, { rows: current.slice(0, -1) }); }),
        button('− 列', '删除最后一列', () => { const current = this.node.attrs.embed.rows; if (current[0].length > 1) updateEmbed(embed.id, { rows: current.map(row => row.slice(0, -1)) }); }));
      this.dom.append(controls);
    }
  }
  renderFormula() {
    const embed = this.node.attrs.embed, preview = document.createElement('span'); preview.className = 'wf-formula-preview';
    katex.render(embed.latex || '', preview, { throwOnError: false, strict: false, trust: false }); this.dom.append(preview);
    if (editable()) {
      const input = document.createElement('input'); input.value = embed.latex || ''; input.spellcheck = false; input.setAttribute('aria-label', 'LaTeX 公式');
      input.addEventListener('compositionstart', () => { input.dataset.composing = 'true'; });
      input.addEventListener('compositionend', () => { delete input.dataset.composing; this.syncFormulaInput(); });
      input.addEventListener('input', () => updateEmbed(embed.id, { latex: input.value }));
      input.addEventListener('focus', () => post({ event: 'focusChanged', focused: true }));
      this.dom.append(input);
    }
  }
  syncFormulaInput() {
    const input = this.dom.querySelector('input'), value = this.node.attrs.embed.latex || '';
    if (!input || input.dataset.composing || input.value === value) return;
    const focused = input === document.activeElement, from = input.selectionStart, to = input.selectionEnd;
    input.value = value;
    if (focused) input.setSelectionRange(Math.min(from ?? value.length, value.length), Math.min(to ?? value.length, value.length));
  }
  update(node) {
    if (node.type.name !== 'wf_embed') return false;
    const old = this.node.attrs.embed, embed = node.attrs.embed; this.node = node;
    if (old.type !== embed.type || old.id !== embed.id) return false;
    if (embed.type === 'formula' && this.dom.contains(document.activeElement)) {
      katex.render(embed.latex || '', this.dom.querySelector('.wf-formula-preview'), { throwOnError: false, strict: false }); this.syncFormulaInput(); return true;
    }
    if (embed.type === 'table' && old.rows?.length === embed.rows?.length && old.rows?.[0]?.length === embed.rows?.[0]?.length) {
      const fields = this.dom.querySelectorAll('textarea');
      embed.rows.flat().forEach((text, index) => { if (fields[index]) { if (fields[index].value !== text) fields[index].value = text; fields[index].rows = Math.max(1, text.split('\n').length); } }); return true;
    }
    if (JSON.stringify(old) !== JSON.stringify(embed)) this.render();
    return true;
  }
  stopEvent(event) { return !!event.target.closest('button, input, textarea, table') || event.type.startsWith('pointer'); }
  ignoreMutation() { return true; }
}

function updateNumbering() {
  const doc = view.state.doc;
  if (numberedDocument === doc) return;
  numberedDocument = doc;
  const nodes = documentRows(doc).map(({ node }) => node), blocks = nodes.map(node => node.attrs), numbers = listNumbers(blocks);
  // 编号向后传播：只有第一个节点变化的块及其之后的编号才可能改动。
  let firstChanged = -1;
  for (let index = 0; index < nodes.length; index++) {
    if (nodes[index] !== numberedNodes[index]) { firstChanged = index; break; }
  }
  const markers = new Map(), markerEls = new Map();
  blocks.forEach((attrs, index) => {
    if (numbers[index] == null) return;
    markers.set(attrs.id, numbers[index]);
    if (firstChanged >= 0 && index < firstChanged) return;
    // 元素与编号都没变就跳过写 DOM（BlockView.update 已直接写真值编号）；
    // 元素重建（新插入或 nodeView 重绘）时即使编号相同也要写回。
    const marker = markerRegistry.get(attrs.id);
    if (!marker) return;
    markerEls.set(attrs.id, marker);
    if (numberedMarkerEls.get(attrs.id) === marker && numberedMarkers.get(attrs.id) === numbers[index]) return;
    marker.textContent = `${numbers[index]}.`;
  });
  numberedNodes = nodes.slice(); numberedMarkers = markers; numberedMarkerEls = markerEls;
}
const toolbar = document.createElement('div'); toolbar.id = 'wf-selection'; toolbar.hidden = true;
document.body.append(toolbar);
// 选区高亮层：WebKit 的 ::selection 绘制在块边界/自绘元素/按钮上行为不一致
// （黑块、两种深浅、白缺口、突出块——修不胜修）。改为自绘：原生选区全部
// 透明，这个绝对定位图层按选区的行矩形 + 块间隙补条画底色，单次绘制、
// 与元素类型无关。图层在 body 里排在 #root 之前，正文压在它上面。
const selectionLayer = document.createElement('div'); selectionLayer.id = 'wf-selection-layer'; selectionLayer.hidden = true;
document.body.prepend(selectionLayer);
function updateSelectionLayer() {
  // 文档选区为空时收起。失焦后仍绘制编辑器保留的选区。
  if (!view || loading || view.state.selection.empty || view.state.selection instanceof NodeSelection) {
    selectionLayer.hidden = true;
    return;
  }
  const { from, to } = view.state.selection;
  const contentLeft = view.dom.firstElementChild.getBoundingClientRect().left;
  // 按块绘制：整块选中的块直接涂块盒（padding 化后相邻块盒相接，覆盖
  // 圆点/序号列与段落间距）；首尾部分选中的块用子范围的行矩形（文字精确，
  // 不给未选中的行首涂色）。不依赖 DOM selection——失焦/无焦点也可绘制。
  const rects = [];
  view.state.doc.nodesBetween(from, to, (node, pos) => {
    if (!node.isTextblock) return true;
    const dom = view.nodeDOM(pos);
    if (!dom?.getBoundingClientRect) return false;
    const blockFrom = Math.max(from, pos + 1), blockTo = Math.min(to, pos + node.nodeSize - 1);
    if (blockFrom > blockTo) return false;
    if (blockFrom === pos + 1 && blockTo === pos + node.nodeSize - 1) {
      rects.push(dom.getBoundingClientRect());
      return false;
    }
    const startLoc = view.domAtPos(blockFrom, 1), endLoc = view.domAtPos(blockTo, -1);
    const sub = document.createRange();
    try { sub.setStart(startLoc.node, startLoc.offset); sub.setEnd(endLoc.node, endLoc.offset); }
    catch { return false; }
    for (const rect of Array.from(sub.getClientRects())) rects.push(rect);
    return false;
  });
  const pieces = selectionPieces(rects, { contentLeft });
  selectionLayer.hidden = pieces.length === 0;
  selectionLayer.replaceChildren(...pieces.map(band => {
    const div = document.createElement('div');
    div.style.left = `${Math.round(band.left)}px`; div.style.top = `${Math.round(band.top)}px`;
    div.style.width = `${Math.max(0, Math.round(band.width))}px`;
    div.style.height = `${Math.max(0, Math.round(band.height))}px`;
    return div;
  }));
}
// 拖动选字期间压住浮条：selectionChanged 在拖动中持续触发，松开鼠标才算选完。
let pointerSelecting = false;
let dismissedToolbarSelection;
function updateToolbar() {
  if (dismissedToolbarSelection && !view?.state.selection.eq(dismissedToolbarSelection)) dismissedToolbarSelection = undefined;
  if (!view || view.state.selection.empty || view.state.selection instanceof NodeSelection ||
      !editable() || !settings.selectionToolbar || view.composing ||
      pointerSelecting || dismissedToolbarSelection) { toolbar.hidden = true; reportRegions(); return; }
  toolbar.replaceChildren();
  for (const [text, name, title] of [['B', 'bold', '加粗'], ['I', 'italic', '斜体'], ['U', 'underline', '下划线'], ['S', 'strikethrough', '删除线'], ['▰', 'highlight', '高亮']]) toolbar.append(button(text, title, () => format(name)));
  for (const item of settings.selectionActions || []) toolbar.append(button(item.title, item.title, () => action('selectionAction', { id: item.id, selection: snapshot() })));
  toolbar.hidden = false;
  const { from, to } = view.state.selection;
  const start = view.domAtPos(from, 1), end = view.domAtPos(to, -1);
  const range = document.createRange();
  range.setStart(start.node, start.offset);
  range.setEnd(end.node, end.offset);
  const rect = range.getBoundingClientRect(), bounds = visibleBounds();
  const topEdge = Math.max(0, bounds.top) + 4, bottomEdge = Math.min(innerHeight, bounds.bottom) - 4;
  const height = toolbar.offsetHeight, above = rect.top - height - 6, below = rect.bottom + 6;
  const top = above >= topEdge ? above : below;
  // 选区两侧都放不下时收起浮条，避免贴着视口边缘盖住选中文字。
  if (rect.bottom <= topEdge || rect.top >= bottomEdge || top < topEdge || top + height > bottomEdge) {
    toolbar.hidden = true;
  } else {
    toolbar.style.left = `${Math.max(4, Math.min(rect.left, innerWidth - toolbar.offsetWidth - 4))}px`;
    toolbar.style.top = `${top}px`;
  }
  reportRegions();
}
function visibleBounds() { return settings.viewport || { top: 0, bottom: innerHeight }; }
function closePopups() {
  if (!popup) return;
  popup = undefined; post({ event: 'popupChanged' });
}
function openMenu(items, anchor, choose, query = '') {
  closePopups(); if (!items.length) return;
  popup = { session: ++popupSession, items, selected: 0, choose, query, anchor };
  paintMenu();
}
function menuState() {
  if (!popup) return null;
  const rect = typeof popup.anchor === 'function' ? popup.anchor() : popup.anchor;
  return { session: popup.session, items: popup.items, selected: popup.selected, query: popup.query,
    anchor: { x: rect.left, y: rect.top ?? rect.bottom, width: Math.max(1, (rect.right ?? rect.left) - rect.left), height: Math.max(1, rect.bottom - (rect.top ?? rect.bottom)) } };
}
function paintMenu() { if (popup) post({ event: 'popupChanged', popup: menuState() }); }
function chooseMenu(index) { const selected = popup?.items[index], choose = popup?.choose; closePopups(); if (selected) choose(selected); }
function popupKey(key) {
  if (!popup) return;
  if (key === 'Escape') { closePopups(); return; }
  if (key === 'Enter') { chooseMenu(popup.selected); return; }
  popup.selected = (popup.selected + (key === 'ArrowDown' ? 1 : -1) + popup.items.length) % popup.items.length; paintMenu();
}
function runMenuCommand(item, range) {
  if (range) view.dispatch(view.state.tr.delete(range.from, range.to));
  if (item.id.startsWith('format.')) format(item.id.slice(7), false);
  else if (item.id === 'shared.divider') command('insertDivider');
  else action('command', { id: item.id });
}
function showBlockMenu(position, handle) {
  if (!editable()) return;
  view.dispatch(view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(position))));
  openMenu(settings.blockCommands || [], () => handle.getBoundingClientRect(), item => runMenuCommand(item));
}
function updateSuggestions() {
  if (!editable() || view.composing || !view.state.selection.empty) { if (popup?.query) closePopups(); return; }
  const selection = view.state.selection, before = selection.$from.parent.textBetween(0, selection.$from.parentOffset, '', '\uFFFC');
  const match = before.match(/(?:^|\s)([/#~@])([^/#~@\n]*)$/);
  if (!match) { if (popup?.query) closePopups(); return; }
  const trigger = match[1], query = match[2], token = trigger + query;
  if (popup?.query === token) return;
  let items;
  if (trigger === '/') items = (settings.commands || []).filter(item => (item.title + ' ' + (item.keywords || '')).toLowerCase().includes(query.toLowerCase()));
  else if (trigger === '@') items = (settings.mentions || []).filter(item => item.title.toLowerCase().includes(query.toLowerCase()));
  else items = (trigger === '#' ? settings.tags || [] : settings.lists || []).filter(item => item.toLowerCase().includes(query.toLowerCase())).map(title => ({ title }));
  const from = selection.from - token.length, to = selection.from;
  openMenu(items, () => view.coordsAtPos(view.state.selection.from), item => {
    if (trigger === '/') runMenuCommand(item, { from, to });
    else if (trigger === '@') {
      // 提及插入为带链接的 run（workfollow://task|note/<id>），触发字符与
      // 标题整体着链，尾随空格不着链。打开浮层的 reverse 面板扫这份链接。
      const tr = view.state.tr.insertText(`${trigger}${item.title} `, from, to);
      tr.addMark(from, from + trigger.length + item.title.length,
        view.state.schema.marks.link.create({ value: `workfollow://${item.kind}/${item.id}` }));
      view.dispatch(tr); view.focus();
    }
    else { view.dispatch(view.state.tr.insertText(`${trigger}${item.title} `, from, to)); action(trigger === '#' ? 'tagInserted' : 'listInserted', { value: item.title }); view.focus(); }
  }, token);
}
function showContextMenu(x, y) {
  const items = [{ id: 'copy', title: '复制' }];
  if (editable()) items.push({ id: 'cut', title: '剪切' }, { id: 'paste', title: '粘贴' }, ...((settings.selectionActions || []).map(item => ({ id: `selection:${item.id}`, title: item.title }))));
  openMenu(items, { left: x, bottom: y }, item => {
    if (item.id.startsWith('selection:')) action('selectionAction', { id: item.id.slice(10), selection: snapshot() });
    else if (item.id === 'paste') action('paste');
    else { action('copy', { doc: selectionDocument(view.state), ...clipboardBoundaries(view.state.selection) }); if (item.id === 'cut') view.dispatch(closeHistory(view.state.tr).deleteSelection()); }
  });
}
function reportRegions() {
  const regions = [toolbar.hidden ? null : toolbar].filter(Boolean).map(element => { const rect = element.getBoundingClientRect(); return { x: rect.x, y: rect.y, width: rect.width, height: rect.height }; });
  post({ event: 'scrollRegionsChanged', regions });
}
function reportHeight() {
  const measured = document.getElementById('root')?.scrollHeight || 56;
  if (Math.abs(measured - height) > 0.5) { height = measured; post({ event: 'heightChanged', height }); }
}
function configure(next) {
  if (Object.keys(next).length === 1 && next.viewport) {
    settings.viewport = next.viewport; updateToolbar(); updateSelectionLayer(); return;
  }
  const readOnlyChanged = Object.hasOwn(next, 'readOnly') && !!next.readOnly !== !!settings.readOnly;
  settings = { ...settings, ...next };
  document.body.classList.toggle('wf-grows', !!settings.grows); document.body.classList.toggle('wf-readonly', !!settings.readOnly);
  const css = document.documentElement.style;
  css.setProperty('--wf-body-size', `${settings.bodyFontSize || 14}px`);
  css.setProperty('--wf-paragraph-spacing', `${settings.paragraphSpacing ?? 10}px`);
  css.setProperty('--wf-marker-left', `${(settings.markerLeft ?? 5) - 5}px`);
  if (settings.textColor) css.setProperty('--wf-text', settings.textColor);
  if (settings.accentColor) css.setProperty('--wf-accent', settings.accentColor);
  // 行内日期提醒的高亮墨色（设置页可选，默认金黄）。
  if (settings.reminderInk) css.setProperty('--wf-reminder-ink', settings.reminderInk);
  document.documentElement.dataset.appearance = settings.dark ? 'dark' : 'light';
  if (view) {
    const props = { editable: () => !settings.readOnly,
      attributes: { ...view.props.attributes, spellcheck: String(!!settings.spellChecking) } };
    if (readOnlyChanged) props.nodeViews = { ...view.props.nodeViews,
      wf_block: (node, owner, getPos) => new BlockView(node, owner, getPos),
      heading: (node, owner, getPos) => new BlockView(node, owner, getPos),
      code_block: (node, owner, getPos) => new BlockView(node, owner, getPos),
      wf_embed: (node, owner, getPos) => new EmbedView(node, owner, getPos) };
    view.setProps(props);
    view.dom.spellcheck = !!settings.spellChecking;
    for (const field of document.querySelectorAll('.wf-embed input, .wf-embed textarea')) {
      field.readOnly = !!settings.readOnly; field.spellcheck = field.tagName === 'TEXTAREA' && !!settings.spellChecking;
    }
    const blocks = new Map(documentRows(view.state.doc).map(({ node }) => [node.attrs.id, node]));
    for (const element of document.querySelectorAll('[data-wf-block]')) {
      const desc = blocks.get(element.dataset.blockId);
      if (desc) {
        element.querySelector('.wf-marker').disabled = !!settings.readOnly;
        element.querySelector('.wf-reminder').hidden = !!settings.readOnly || !settings.checklistReminders || desc.attrs.kind !== 'checklist';
        // 与上面三项一起刷新：漏掉这一项会让首次构造时被 hidden 的删除按钮永远不再出现。
        const deleteButton = element.querySelector('.wf-delete');
        if (deleteButton) deleteButton.hidden = desc.attrs.kind !== 'checklist';
      }
    }
  }
  reportHeight(); scheduleOutline();
}
function command(name, payload = {}) {
  if (!view) return false;
  if (['popupChoose', 'popupHover', 'popupDismiss'].includes(name)) {
    if (!popup || payload.session !== popup.session) return false;
    clearTimeout(hoverTimer);
    if (name === 'popupDismiss') closePopups();
    else if (name === 'popupChoose') chooseMenu(payload.index);
    else if (payload.index >= 0 && payload.index < popup.items.length && payload.index !== popup.selected) { popup.selected = payload.index; paintMenu(); }
    return true;
  }
  if (name === 'focus') { view.focus(); return true; }
  // 标题回车接力：光标落到正文第一行末尾；第一行没字时就是第一行的行首。
  if (name === 'focusFirstLine') {
    const { node, pos } = documentRows(view.state.doc)[0];
    const end = pos + 1 + node.content.size;
    view.dispatch(view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(end))).scrollIntoView());
    view.focus(); if (settings.grows) revealSelection(); return true;
  }
  // 标题右方向键接力：光标落到正文第一行行首。
  if (name === 'focusFirstLineStart') {
    const { pos } = documentRows(view.state.doc)[0];
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos + 1)).scrollIntoView());
    view.focus(); if (settings.grows) revealSelection(); return true;
  }
  // 原生差量缓存缺口时的恢复通道：作废基线并重发全量。
  if (name === 'reloadDocument') { sentBlocks = null; sentOrder = null; commitNow(); return true; }
  if (name === 'focusEnd') { view.dispatch(view.state.tr.setSelection(TextSelection.atEnd(view.state.doc)).scrollIntoView()); view.focus(); if (settings.grows) revealSelection(); return true; }
  if (name === 'select') { view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, payload.from, payload.to ?? payload.from))); return true; }
  if (name === 'selectPlain') {
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc,
      positionForPlainOffset(view.state.doc, payload.from), positionForPlainOffset(view.state.doc, payload.to ?? payload.from)))); return true;
  }
  if (name === 'revealBlock') {
    const rows = documentRows(view.state.doc), { pos } = rows[Math.min(Math.max(0, payload.index ?? 0), rows.length - 1)];
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, pos + 1)).scrollIntoView());
    if (settings.grows) revealSelection(); return true;
  }
  if (name === 'search') {
    const needle = String(payload.query || '').toLowerCase(), index = plainText(view.state.doc).toLowerCase().indexOf(needle);
    if (!needle || index < 0) return false;
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc,
      positionForPlainOffset(view.state.doc, index), positionForPlainOffset(view.state.doc, index + needle.length))).scrollIntoView());
    if (settings.grows) revealSelection(); return true;
  }
  if (!editable()) return false;
  switch (name) {
    case 'hostPointer': {
      if (payload.phase === 'up') { pointerAnchor = undefined; break; }
      closePopups();
      const position = positionNearPoint(payload.x, payload.y), previous = view.state.selection;
      if (payload.phase === 'down') pointerAnchor = payload.shift ? previous.anchor : position;
      let from = pointerAnchor ?? position, to = position;
      if (payload.clickCount >= 3) { const resolved = view.state.doc.resolve(position); from = resolved.start(); to = resolved.end(); }
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, from, to))); break;
    }
    case 'undo': lastOperation = 'undo'; return undo(view.state, view.dispatch);
    case 'redo': lastOperation = 'redo'; return redo(view.state, view.dispatch);
    case 'format': format(payload.id); break;
    case 'indent': adjustIndent(payload.delta); break;
    case 'align': setBlock({ align: payload.value }); break;
    case 'color': setMark('textColor', payload.value); break;
    case 'highlight': setMark('highlightColor', payload.value); break;
    case 'link': setMark('link', payload.value); break;
    case 'clear': {
      const { state } = view;
      const tr = changeBlocks(closeHistory(state.tr), { kind: 'paragraph', level: null, checked: null,
        bodySize: null, align: null, indentLevel: 0, listStart: null }, wholeBlockSelection(state));
      view.dispatch(replaceTypingStyles(tr).scrollIntoView());
      break;
    }
    case 'insertText': insertText(payload.text); break;
    case 'insertDivider': {
      const schema = view.state.schema;
      const nodes = [schema.nodes.wf_block.create({ id: uuid(), kind: 'divider' }, schema.text('\uFFFC')),
        schema.nodes.wf_block.create({ id: uuid(), kind: 'paragraph' })];
      view.dispatch(closeHistory(view.state.tr).replaceSelection(new Slice(Fragment.from(nodes), 0, 0)).scrollIntoView()); break;
    }
    case 'insertFragment': insertFragment(payload.doc, payload); break;
    case 'replaceDocument': insertFragment(payload.doc, { ...payload, whole: true }); break;
    case 'updateEmbed': return updateEmbed(payload.id, payload.value);
    case 'captureStyle': {
      const { state } = view, style = snapshot().style;
      painter = wholeBlockSelection(state).length === selectedBlocks(state).length ? style : { marks: style.marks };
      updateUI();
      return true;
    }
    case 'cancelPainter': painter = undefined; updateUI(); return true;
    case 'applyStyle': {
      const style = payload.style || painter; if (!style) return false;
      const { state } = view;
      const tr = closeHistory(state.tr);
      if (style.blockToken) {
        const level = /^h[1-6]$/.test(style.blockToken) ? Number(style.blockToken.slice(1)) : null;
        const kind = level ? 'heading' : style.blockToken === 'checked' ? 'checklist' : style.blockToken;
        changeBlocks(tr, node => ({ kind, level, checked: kind === 'checklist' ? !!node.attrs.checked : null,
          align: style.align, bodySize: style.bodySize, indentLevel: style.indentLevel || 0 }), wholeBlockSelection(state));
      }
      painter = undefined;
      view.dispatch(replaceTypingStyles(tr, style.marks).scrollIntoView());
      break;
    }
    default: return false;
  }
  view.focus(); return true;
}
window.workfollowEditor = {
  load(packet) {
    if (!view) return false;
    loading = true; pendingCommit = false; closePopups(); painter = undefined; view.dragging = null;
    clearTimeout(ghostTimer); clearGhost(false);
    sentBlocks = null; sentOrder = null; // 基线作废：下一次提交转全量，原生同步重建块缓存
    const same = current?.documentID === packet.documentID;
    pendingHostToken = undefined; lastOperation = undefined;
    compositionInput = undefined;
    if (!same) {
      compositionActive = false; imeCommittedAt = 0;
      syntaxCache.clear(); syntaxDocument = undefined; syntaxDecorations = undefined;
    }
    current = { documentID: packet.documentID, epoch: packet.epoch }; revision = 0; lastCommit = undefined;
    const doc = fromNative(view.state.schema, packet.doc);
    if (same) {
      view.updateState(view.state.apply(synchronizeDocument(view.state, doc)));
    } else view.updateState(EditorState.create({ schema: view.state.schema, doc, plugins: view.state.plugins }));
    configure(packet.settings || {}); loading = false;
    post({ event: 'loaded', revision }); updateUI(); scheduleOutline(); return true;
  },
  configure, command,
  flush() {
    if (pendingCommit) { pendingCommit = false; commitNow(); }
    return { ...lastCommit, documentID: current?.documentID, epoch: current?.epoch, revision, doc: view ? toNative(view.state.doc) : { blocks: [] } };
  },
  getDoc() { return view ? toNative(view.state.doc) : null; },
  getSelection() { return view ? snapshot() : null; },
  getMenu: menuState,
  outline: collectOutline,
  ghostState: () => ({ request: ghostRequest, anchor: view?.state.selection.head ?? -1,
    documentID: current?.documentID, epoch: current?.epoch, text: ghost.text }),
  serializeCount: getSerializeCount,
  highlightCount: () => highlightRuns, highlightAutoCount: () => highlightAutos,
  imeLog: () => imeTrace,
  applyGhost,
  applySelection(payload) {
    if (!editable() || payload.documentID !== current.documentID || payload.epoch !== current.epoch || payload.revision !== revision) return false;
    const { from, to } = payload;
    view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, payload.inserting ? to : from, to)));
    if (payload.doc) insertFragment(payload.doc);
    else command('insertText', { text: (payload.inserting ? '\n' : '') + payload.text }); return true;
  },
};
document.addEventListener('pointerdown', event => {
  if (!event.target.closest('.wf-menu,.wf-block-handle,#wf-selection')) closePopups();
  // 工具条/菜单/块把手自身不算选字起点，否则点击浮条按钮也会压住它。
  if (view && editable() && event.target.closest('.ProseMirror')) pointerSelecting = true;
  if (view && editable() && !event.target.closest('.ProseMirror,button,input,textarea,.wf-menu,#wf-selection')) {
    command('hostPointer', { x: event.clientX, y: event.clientY, phase: 'down', shift: event.shiftKey, clickCount: event.detail });
  }
}, true);
document.addEventListener('click', event => {
  const anchor = event.target.closest('a'); if (anchor) { event.preventDefault(); action('openLink', { url: anchor.getAttribute('href') }); }
});
document.addEventListener('pointerover', event => {
  const date = event.target.closest('.wf-inline-date');
  if (date && view && editable() && !popup?.query) {
    const from = view.posAtDOM(date, 0), to = view.posAtDOM(date, date.childNodes.length);
    const text = date.textContent || '', parent = view.state.doc.resolve(from).parent;
    const blockID = parent.attrs.id, reminderAt = parent.attrs.checklist?.reminderAt;
    const reminderTaskID = parent.attrs.checklist?.reminderTaskID;
    clearTimeout(hoverTimer); hoveredLink = undefined;
    hoverTimer = setTimeout(() => {
      if (!date.isConnected) return;
      const rect = date.getBoundingClientRect();
      // 已设提醒直接回显在条目里，否则看不出这个日期挂了提醒。
      const title = reminderAt != null
        ? `已设提醒 ${formatReminderStamp(reminderAt)}，点击调整`
        : `为「${text}」设置提醒`;
      const items = [{ id: 'setReminder', title }];
      // 关联待办是提醒的可见出口，菜单直达；任务被删后允许从菜单重建。
      if (reminderTaskID) items.push({ id: 'openReminderTask', title: '打开待办任务' });
      else if (reminderAt != null && settings.inlineDateTaskLink) items.push({ id: 'createReminderTask', title: '设置待办任务' });
      openMenu(items, () => date.getBoundingClientRect(), item => {
        if (item.id === 'openReminderTask') {
          action('openLink', { url: `workfollow://task/${reminderTaskID}` });
          return;
        }
        if (item.id === 'createReminderTask') {
          action('inlineDateReminderTask', { text, blockID });
          return;
        }
        action('inlineDateReminder', { text, blockID, from, to,
          rect: { x: rect.x, y: rect.y, width: rect.width, height: rect.height } });
      });
      popup.date = true;
    }, 180);
    return;
  }
  const anchor = event.target.closest('a');
  if (!anchor || anchor === hoveredLink || !view || popup?.query) return;
  clearTimeout(hoverTimer); hoveredLink = anchor;
  hoverTimer = setTimeout(() => {
    if (!anchor.isConnected || hoveredLink !== anchor) return;
    const from = view.posAtDOM(anchor, 0), to = view.posAtDOM(anchor, anchor.childNodes.length), url = anchor.getAttribute('href');
    const items = [{ id: 'copy', title: '复制链接' }];
    if (editable()) items.push({ id: 'edit', title: '编辑链接' }, { id: 'remove', title: '移除链接' });
    openMenu(items, () => anchor.getBoundingClientRect(), item => {
      hoveredLink = undefined;
      if (item.id === 'copy') { action('copyLink', { url }); return; }
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, from, to)));
      if (item.id === 'remove') command('link', { value: null });
      else action('editLink', { selection: snapshot() });
    });
    popup.link = anchor;
  }, 180);
});
document.addEventListener('pointerout', event => {
  if (!hoveredLink || event.relatedTarget?.closest?.('.wf-menu,a')) return;
  clearTimeout(hoverTimer);
  hoverTimer = setTimeout(() => { if (popup?.link || popup?.date) closePopups(); hoveredLink = undefined; }, 200);
});
document.addEventListener('pointerup', () => {
  // 选区完成：松开时浮条才允许出现（拖动中 selectionChanged 已被压住，
  // 最后一帧定型后不再触发 selectionChanged，需要这里显式刷新）。
  if (pointerSelecting) { pointerSelecting = false; updateToolbar(); }
  if (painter && view && !view.state.selection.empty && !(view.state.selection instanceof NodeSelection)) command('applyStyle');
});
window.addEventListener('resize', () => { paintMenu(); updateToolbar(); updateSelectionLayer(); reportHeight(); });
window.addEventListener('scroll', () => {
  if (popup && typeof popup.anchor === 'function') paintMenu(); else closePopups();
  if (view && !view.state.selection.empty) { updateToolbar(); updateSelectionLayer(); }
}, true);
async function boot() {
  try {
    editor = await Editor.make().config(ctx => {
      ctx.set(rootCtx, document.getElementById('root'));
      ctx.set(defaultValueCtx, { type: 'json', value: { type: 'doc', content: [{ type: 'wf_block', attrs: { id: uuid() } }] } });
      ctx.set(editorViewOptionsCtx, {
        attributes: { role: 'textbox', 'aria-label': '正文编辑器', 'aria-multiline': 'true', spellcheck: 'false' },
        dispatchTransaction(transaction) {
          const state = this.state;
          this.updateState(state.apply(normalizeCompositionEdit(state, transaction)));
        },
      });
      configureBlockControls(ctx, showBlockMenu);
      const blockView = (node, owner, getPos) => new BlockView(node, owner, getPos);
      ctx.set(nodeViewCtx, [['wf_block', blockView], ['heading', blockView], ['code_block', blockView],
        ['wf_embed', (node, owner, getPos) => new EmbedView(node, owner, getPos)]]);
    }).use(schemaPlugins()).use([historyProviderConfig, historyProviderPlugin])
      .use(block).use($prose(() => dropCursor({ color: false, class: 'wf-drop-cursor', width: 2 })))
      .use($prose(markdownRules)).use(integration).create();
    view = editor.ctx.get(editorViewCtx); new ResizeObserver(() => { reportHeight(); scheduleOutline(); }).observe(document.getElementById('root'));
    post({ event: 'ready' }); reportHeight();
  } catch (error) { console.error(error); post({ event: 'error', message: String(error) }); }
}
boot();
