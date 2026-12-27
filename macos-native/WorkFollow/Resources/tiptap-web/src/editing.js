import { createChainableState, Extension, InputRule, markInputRule } from '@tiptap/core';
import { Fragment } from '@tiptap/pm/model';
import { NodeSelection, Selection, TextSelection } from '@tiptap/pm/state';
import { Decoration, DecorationSet } from '@tiptap/pm/view';
import { canSplit } from '@tiptap/pm/transform';
import { closeHistory } from '@tiptap/pm/history';
import { liftListItem, sinkListItem } from '@tiptap/pm/schema-list';

export function bodyStart(doc) {
  return doc.firstChild?.type.name === 'noteTitle' ? doc.firstChild.nodeSize : 0;
}

function moveSelection(tr, selection, map) {
  const original = selection.toJSON();
  if ('anchor' in original) original.anchor = map(original.anchor);
  if ('head' in original) original.head = map(original.head);
  return tr.setSelection(Selection.fromJSON(tr.doc, original));
}

function swap(view, start, left, right, selection) {
  const boundary = start + left.nodeSize, end = boundary + right.nodeSize;
  const tr = closeHistory(view.state.tr.replaceWith(start, end, Fragment.fromArray([right, left])));
  const map = pos => pos < start || pos > end ? pos : pos < boundary ? pos + right.nodeSize : pos - left.nodeSize;
  view.dispatch(moveSelection(tr, selection, map).scrollIntoView());
}

export function moveParagraph(view, direction) {
  const { state } = view;
  const { selection } = state;
  let depth = selection.$from.depth;
  while (depth > 1 && !['listItem', 'taskItem'].includes(selection.$from.node(depth).type.name)) depth--;
  const $pos = selection.$from;
  const parent = depth ? $pos.node(depth - 1) : state.doc;
  const index = depth ? $pos.index(depth - 1) : $pos.index(0);
  const minimum = parent === state.doc && bodyStart(state.doc) > 0 ? 1 : 0;
  const next = index + direction;
  if (index < minimum || next < minimum || next >= parent.childCount) return false;
  const current = parent.child(index);
  const other = parent.child(next);
  const position = depth ? $pos.before(depth) : selection.from;
  if (selection.to > position + current.nodeSize) return false;
  if (direction < 0) swap(view, position - other.nodeSize, other, current, selection);
  else swap(view, position, current, other, selection);
  return true;
}

export function reorderBlock(view, from, to) {
  const { state } = view;
  const block = state.doc.nodeAt(from);
  if (!block || from < bodyStart(state.doc) || to === from || to === from + block.nodeSize) return false;
  const tr = closeHistory(state.tr.delete(from, from + block.nodeSize));
  const target = tr.mapping.map(to);
  tr.insert(target, block);
  view.dispatch(moveSelection(tr, state.selection, pos =>
    pos >= from && pos <= from + block.nodeSize ? target + pos - from : tr.mapping.map(pos)).scrollIntoView());
  return true;
}

export function pasteMatchingStyle(view, value) {
  const text = String(value ?? '').replace(/\r\n?/g, '\n');
  if (!text) return false;
  // The editor's plain-text clipboard parser applies the insertion context
  // and stored marks without running the rich Markdown paste handler.
  const { selection, schema, storedMarks } = view.state;
  if (selection.$from.parent.type.spec.code || selection.$from.parent.type.name === 'noteTitle') {
    view.dispatch(closeHistory(view.state.tr.insertText(selection.$from.parent.type.spec.code ? text : text.replaceAll('\n', ' '))).scrollIntoView());
    return true;
  }
  const marks = storedMarks ?? selection.$from.marks();
  const lines = text.split('\n');
  const { state } = view;
  const tr = state.tr;
  if (lines.length === 1) tr.insertText(text);
  else {
    tr.deleteSelection();
    let cursor = tr.selection.from;
    for (const [index, line] of lines.entries()) {
      if (index) {
        if (canSplit(tr.doc, cursor)) { tr.split(cursor); cursor += 2; }
        else if (schema.nodes.hardBreak) { tr.insert(cursor, schema.nodes.hardBreak.create()); cursor++; }
      }
      if (line) { tr.insert(cursor, schema.text(line, marks)); cursor += line.length; }
    }
    tr.setSelection(TextSelection.create(tr.doc, cursor));
  }
  view.dispatch(closeHistory(tr).scrollIntoView());
  return true;
}

const alertRule = /^(?:>\s*)?\[!(note|tip|important|warning|caution)\]\s*$/i;
const dividerRule = /^(?:-{3}|\*{3}|——)\s*$/;
function createShortcutBlock(state, range, marker) {
  const { $from, empty } = state.selection;
  const source = $from.parent;
  if (!empty || !source.isTextblock || source.type.spec.code || source.type.name === 'noteTitle') return null;
  const { schema } = state;
  const paragraph = schema.nodes.paragraph;
  const from = $from.before(), to = $from.after();
  const tail = source.content.cut(Math.min(source.content.size, Math.max(0, range.to - $from.start())));
  const body = paragraph.create(null, tail);
  const found = marker.match(alertRule);
  let node, start = from, end = to, caret = 2;
  if (found) {
    const parent = $from.node(-1), index = $from.index(-1);
    const callout = schema.nodes.callout, kind = found[1].toLowerCase();
    if (parent.type.name === 'blockquote') {
      const children = [];
      parent.forEach((child, _, i) => children.push(i === index ? body : child));
      node = callout.create({ kind }, children);
      start = $from.before(-1); end = $from.after(-1);
      for (let i = 0; i < index; i++) caret += children[i].nodeSize;
    } else if ((source.type === paragraph || marker.startsWith('>')) && parent.canReplaceWith(index, index + 1, callout)) {
      node = callout.create({ kind }, body);
    }
  } else if (marker.trim() === '>>>') node = schema.nodes.toggle.create(null, body);
  else if (/^(?:\[[ x]?\]|【[ 　xｘ]?】)\s*$/i.test(marker)) {
    const item = schema.nodes.taskItem.create({ checked: /^[\[【][xｘ]/i.test(marker) }, body);
    node = schema.nodes.taskList.create(null, item);
    caret = 3;
  } else if (/^\d+、\s*$/.test(marker)) {
    const start = Number.parseInt(marker, 10);
    if (!Number.isSafeInteger(start) || start < 1) return null;
    node = schema.nodes.orderedList.create({ start }, schema.nodes.listItem.create(null, body));
    caret = 3;
  } else if (/^》\s*$/.test(marker)) {
    node = schema.nodes.blockquote.create(null, body);
  } else if (dividerRule.test(marker)) {
    return { start, end, content: [schema.nodes.horizontalRule.create(), body], caret: 2 };
  }
  return node ? { start, end, content: node, caret } : null;
}

function applyShortcut(tr, replacement) {
  const { start, end, content, caret } = replacement;
  tr.replaceWith(start, end, content);
  tr.setSelection(TextSelection.near(tr.doc.resolve(Math.min(start + caret, tr.doc.content.size))));
}

export function noteInputRules(isBusy) {
  return Extension.create({
    name: 'noteInputRules', priority: 120,
    addInputRules() {
      const highlight = markInputRule({ find: /(==([^=\n]+)==)$/, type: this.editor.schema.marks.highlight });
      const wrap = new InputRule({
        find: /^(?:>?\s*\[!(?:note|tip|important|warning|caution)\]|>>>|\[[ x]?\]|【[ 　xｘ]?】|\d+、|》|——|---|\*\*\*)[ 　]$/i,
        handler: ({ state, range, match }) => {
          if (isBusy()) return null;
          const replacement = createShortcutBlock(state, range, match[0]);
          if (!replacement) return null;
          applyShortcut(state.tr, replacement);
        },
      });
      return [new InputRule({
        find: highlight.find,
        handler: args => isBusy() ? null : highlight.handler(args),
      }), wrap];
    },
  });
}

export function noteRuleEnter(view) {
  const { state } = view;
  if (!state.selection.empty) return false;
  const { $from } = state.selection;
  const marker = $from.parent.textContent;
  if ($from.parentOffset !== $from.parent.content.size ||
      (!alertRule.test(marker) && !/^——\s*$/.test(marker))) return false;
  const replacement = createShortcutBlock(state, { to: $from.pos }, marker);
  if (!replacement) return false;
  const tr = closeHistory(state.tr);
  applyShortcut(tr, replacement);
  view.dispatch(tr.scrollIntoView());
  return true;
}

export function noteHeadingEnter(editor, event) {
  if (event.key !== 'Enter' || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return false;
  const { state, view } = editor;
  const { $from, empty } = state.selection;
  const heading = $from.parent;
  if (!empty || heading.type !== state.schema.nodes.heading || $from.parentOffset !== heading.content.size) return false;
  if (!heading.content.size) return setParagraphStyle(view, 'paragraph');

  const after = $from.after();
  const tr = state.tr.insert(after, state.schema.nodes.paragraph.create());
  tr.setSelection(TextSelection.create(tr.doc, after + 1));
  tr.setStoredMarks([]);
  view.dispatch(tr.scrollIntoView());
  return true;
}

const leadBlocks = new Set(['table', 'codeBlock', 'imageBlock', 'toggle', 'columns']);

function leadPosition(doc) {
  const start = bodyStart(doc);
  const first = doc.nodeAt(start);
  return first && leadBlocks.has(first.type.name) ? start : null;
}

function insertLeadParagraph(view) {
  const { state } = view;
  const pos = leadPosition(state.doc);
  if (pos == null) return false;
  const tr = state.tr.insert(pos, state.schema.nodes.paragraph.create());
  tr.setSelection(TextSelection.create(tr.doc, pos + 1));
  view.dispatch(closeHistory(tr).scrollIntoView());
  view.focus();
  return true;
}

export function leadingParagraphKey(view, event) {
  const { doc, selection } = view.state;
  if (event.key !== 'Enter' || !event.metaKey || !event.shiftKey || event.altKey) return false;
  const pos = leadPosition(doc);
  if (pos == null) return false;
  const atLeadingNode = selection instanceof NodeSelection && selection.from === pos;
  const firstCaret = doc.nodeAt(pos)?.isAtom ? null : Selection.findFrom(doc.resolve(pos), 1, true);
  const atLeadingCaret = selection.empty && selection.$from.depth >= 1 && selection.$from.before(1) === pos
    && selection.from === firstCaret?.from;
  return (atLeadingNode || atLeadingCaret) && insertLeadParagraph(view);
}

export function leadingParagraphDecoration(state, busy) {
  const pos = leadPosition(state.doc);
  if (pos == null) return DecorationSet.empty;
  return DecorationSet.create(state.doc, [Decoration.widget(pos, view => {
    const line = document.createElement('div');
    line.className = 'note-lead-insert';
    const button = document.createElement('button');
    button.type = 'button'; button.textContent = '+ 在上方插行';
    button.ariaLabel = '在上方插行（⌘⇧↵）';
    button.onmousedown = event => event.preventDefault();
    button.onclick = () => { if (view.editable && !busy()) insertLeadParagraph(view); };
    line.append(button);
    return line;
  }, { key: 'note-lead-insert', side: -0.5, ignoreSelection: true, stopEvent: () => true })]);
}

const containers = new Set(['blockquote', 'callout', 'toggle']);
const listNames = new Set(['bulletList', 'taskList', 'orderedList']);
const paragraphTypes = new Set(['paragraph', 'heading']);
const itemNames = new Set(['listItem', 'taskItem']);

export function currentBlock(view) {
  const { doc, selection } = view.state;
  const { $from } = selection;
  const pos = $from.depth ? $from.before(1) : selection.from;
  const node = doc.nodeAt(pos);
  return node && pos >= bodyStart(doc) ? { pos, node } : null;
}

export function canConvert(node) {
  return !!node && (node.isTextblock && node.type.name !== 'imageBlock' && node.type.name !== 'noteTitle'
    || containers.has(node.type.name) || listNames.has(node.type.name));
}

export function currentParagraphStyle(selection) {
  const { $from } = selection, { parent: node, depth } = $from;
  if (!paragraphTypes.has(node.type.name) && node.type.name !== 'codeBlock') return null;
  const parent = $from.node(depth - 1);
  const item = itemNames.has(parent.type.name) && $from.index(depth - 1) === 0 ? parent.type : null;
  const format = item ? $from.node(depth - 2).type.name
    : node.type.name === 'heading' ? 'h' + node.attrs.level : node.type.name;
  return { node, pos: $from.before(), item, format };
}

function replaceBlock(tr, block, format) {
  const { schema } = tr.doc.type;
  const { pos, node } = block;
  if (!canConvert(node)) return false;
  const paragraph = schema.nodes.paragraph;
  const rows = [];
  if (listNames.has(node.type.name)) {
    node.forEach(item => item.forEach(child => rows.push(child)));
  } else if (containers.has(node.type.name)) node.forEach(child => rows.push(child));
  else if (node.type.name === 'codeBlock') {
    for (const line of node.textContent.split('\n')) rows.push(paragraph.create(node.attrs, line ? schema.text(line) : null));
  } else rows.push(node);
  const first = rows[0], body = first?.isTextblock ? first.content : Fragment.empty;
  const attrs = { ...first?.attrs, ...node.attrs };
  let output;
  if (format === 'codeBlock') {
    const text = node.textBetween(0, node.content.size, '\n');
    output = [schema.nodes.codeBlock.create(attrs, text ? schema.text(text) : null)];
  } else if (containers.has(format)) output = [schema.nodes[format].create(attrs, rows)];
  else if (listNames.has(format)) {
    const item = schema.nodes[format === 'taskList' ? 'taskItem' : 'listItem'];
    const children = [];
    if (listNames.has(node.type.name)) {
      node.forEach(entry => {
        const first = entry.firstChild;
        const content = first.attrs.nativeIndent
          ? entry.content.replaceChild(0, paragraph.create({ ...first.attrs, nativeIndent: null }, first.content))
          : entry.content;
        children.push(item.create(entry.attrs, content));
      });
    } else {
      for (const row of rows) children.push(item.create(null, row.isTextblock
        ? paragraph.create({ ...row.attrs, nativeIndent: null }, row.content) : [paragraph.create(), row]));
    }
    output = [schema.nodes[format].create(attrs, children)];
  } else {
    const isHeading = /^h[1-6]$/.test(format);
    const type = isHeading ? schema.nodes.heading : paragraph;
    output = [type.create({ ...attrs, level: isHeading ? Number(format[1]) : 1 }, body), ...rows.slice(first?.isTextblock ? 1 : 0)];
  }
  const $pos = tr.doc.resolve(pos), index = $pos.index();
  const content = Fragment.fromArray(output);
  if (content.eq(Fragment.from(node)) || !$pos.parent.canReplace(index, index + 1, content)) return false;
  tr.replaceWith(pos, pos + node.nodeSize, content);
  const target = tr.doc.resolve(Math.min(pos + 1, tr.doc.content.size));
  tr.setSelection(Selection.near(target, 1));
  return true;
}

function commitFormatting(view, tr) {
  view.dispatch(closeHistory(tr).scrollIntoView());
  view.dispatch(closeHistory(view.state.tr).setMeta('addToHistory', false));
  view.focus();
  return true;
}

export function convertBlock(view, block, format) {
  const tr = view.state.tr;
  return replaceBlock(tr, block, format) && commitFormatting(view, tr);
}

export function setParagraphStyle(view, format) {
  const { state } = view;
  let block = currentParagraphStyle(state.selection);
  if (!block || block.format === format) return false;
  const tr = state.tr;
  if (block.item) {
    tr.setSelection(TextSelection.create(tr.doc, state.selection.from));
    // Lift only the current item. The list command takes care of its siblings and boundaries.
    while (block.item) {
      const depth = tr.selection.$from.depth;
      const stateAfterPreviousStep = createChainableState({ state, transaction: tr });
      if (!liftListItem(block.item)(stateAfterPreviousStep, () => {})) return false;
      block = currentParagraphStyle(tr.selection);
      if (!block || tr.selection.$from.depth >= depth) return false;
    }
    if (block.format === format) return commitFormatting(view, tr);
  }
  return replaceBlock(tr, block, format) && commitFormatting(view, tr);
}

export function clearFormatting(view) {
  const { state } = view, { selection } = state;
  const { from, to, empty } = selection;
  const tr = state.tr;
  if (!empty) tr.removeMark(from, to);
  state.doc.nodesBetween(from, to, (node, pos) => {
    if (node.type.name === 'bulletList' || node.type.name === 'orderedList' || node.type.name === 'taskList') {
      if (node.attrs.nativeIndent) {
        tr.setNodeMarkup(pos, undefined, { ...node.attrs, nativeIndent: null });
      }
      return true;
    }
    if (!paragraphTypes.has(node.type.name)) return;
    const { align, nativeIndent, bg } = node.attrs;
    const wholeHeading = node.type.name === 'heading' && !empty && from <= pos + 1 && to >= pos + 1 + node.content.size;
    if (wholeHeading || align || nativeIndent || bg) {
      tr.setNodeMarkup(pos, wholeHeading ? state.schema.nodes.paragraph : undefined,
        { ...node.attrs, align: null, nativeIndent: null, bg: null });
    }
    return false;
  });
  if (empty) tr.setStoredMarks([]);
  return (tr.docChanged || (empty && (state.storedMarks ?? selection.$from.marks()).length > 0)) &&
    commitFormatting(view, tr);
}

export function editorIndent(view, delta) {
  const { state } = view;
  const { $from } = state.selection;
  let itemDepth = -1;
  let outerListDepth = -1;
  let nestedList = false;
  for (let depth = $from.depth; depth > 0; depth--) {
    const name = $from.node(depth).type.name;
    if (itemNames.has(name)) {
      if (itemDepth < 0) itemDepth = depth;
      else nestedList = true;
    } else if (name === 'bulletList' || name === 'orderedList' || name === 'taskList') {
      outerListDepth = depth;
    }
  }
  if (itemDepth > 0) {
    const type = $from.node(itemDepth).type;
    if (delta > 0) {
      if (sinkListItem(type)(state, tr => view.dispatch(tr))) return true;
      if (outerListDepth > 0) return adjustNodeIndent(view, $from.before(outerListDepth), $from.node(outerListDepth), delta);
      return false;
    }
    if (nestedList) {
      return liftListItem(type)(state, tr => view.dispatch(tr));
    }
    if (outerListDepth > 0) {
      const listNode = $from.node(outerListDepth);
      if ((Number(listNode.attrs?.nativeIndent) || 0) > 0) {
        return adjustNodeIndent(view, $from.before(outerListDepth), listNode, delta);
      }
    }
    return liftListItem(type)(state, tr => view.dispatch(tr));
  }
  return adjustBlockIndent(view, delta);
}

function adjustNodeIndent(view, pos, node, delta) {
  const current = Number(node.attrs?.nativeIndent) || 0;
  const next = Math.max(0, Math.min(6, current + delta));
  if (next === current) return false;
  const tr = view.state.tr.setNodeMarkup(pos, undefined, { ...node.attrs, nativeIndent: next || null });
  view.dispatch(closeHistory(tr).scrollIntoView());
  return true;
}

export function indentCode(view, delta) {
  const { state } = view, { $from, $to, empty } = state.selection;
  if (!$from.parent.type.spec.code || !$from.sameParent($to)) return false;
  const indent = '  ';
  const tr = state.tr;
  if (empty && delta > 0) {
    view.dispatch(tr.insertText(indent).scrollIntoView());
    return true;
  }
  const text = $from.parent.textContent;
  const first = text.slice(0, $from.parentOffset).lastIndexOf('\n') + 1;
  const end = empty ? $from.parentOffset + 1 : $to.parentOffset;
  const starts = [first];
  for (let newline = text.indexOf('\n', first); newline !== -1 && newline + 1 < end; newline = text.indexOf('\n', newline + 1)) {
    starts.push(newline + 1);
  }
  for (const offset of starts.reverse()) {
    const pos = $from.start() + offset;
    if (delta > 0) tr.insertText(indent, pos);
    else {
      const whitespace = text.slice(offset).match(/^(?:\t| {1,2})/)?.[0];
      if (whitespace) tr.delete(pos, pos + whitespace.length);
    }
  }
  if (tr.docChanged) view.dispatch(closeHistory(tr).scrollIntoView());
  return true;
}

export function adjustBlockIndent(view, delta) {
  const { state } = view;
  const { doc, selection } = state;
  const targets = [];
  doc.nodesBetween(selection.from, selection.to, (node, pos) => {
    if (node.type.name === 'listItem' || node.type.name === 'taskItem' || node.type.name === 'codeBlock') return false;
    if (node.type.name === 'paragraph' || node.type.name === 'heading') {
      targets.push({ node, pos });
      return false;
    }
    return true;
  });
  if (!targets.length) return false;
  const tr = state.tr;
  for (const { node, pos } of targets) {
    const current = Number(node.attrs.nativeIndent) || 0;
    const next = Math.max(0, Math.min(6, current + delta));
    if (next !== current) tr.setNodeMarkup(pos, undefined, { ...node.attrs, nativeIndent: next || null });
  }
  if (!tr.docChanged) return false;
  view.dispatch(closeHistory(tr).scrollIntoView());
  return true;
}

export function indentableBackspaceOrEnter(view, event) {
  const { state } = view;
  const { selection } = state;
  if (!selection.empty || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return false;
  const { $from } = selection;
  const parent = $from.parent;
  if (event.key === 'Backspace' && $from.parentOffset === 0) {
    let itemDepth = -1;
    let outerListDepth = -1;
    let nestedList = false;
    for (let depth = $from.depth; depth > 0; depth--) {
      const name = $from.node(depth).type.name;
      if (itemNames.has(name)) {
        if (itemDepth < 0) itemDepth = depth;
        else nestedList = true;
      } else if (name === 'bulletList' || name === 'orderedList' || name === 'taskList') {
        outerListDepth = depth;
      }
    }
    if (itemDepth > 0 && !nestedList && outerListDepth > 0 && $from.index(outerListDepth) === 0 && $from.index(itemDepth) === 0) {
      const listNode = $from.node(outerListDepth);
      if ((Number(listNode.attrs?.nativeIndent) || 0) > 0) {
        event.preventDefault();
        return adjustNodeIndent(view, $from.before(outerListDepth), listNode, -1);
      }
    }
  }
  const indent = Number(parent.attrs?.nativeIndent) || 0;
  if (indent <= 0 || (parent.type.name !== 'paragraph' && parent.type.name !== 'heading')) return false;
  if (event.key === 'Backspace' && $from.parentOffset === 0) {
    event.preventDefault();
    return adjustBlockIndent(view, -1);
  }
  if (event.key === 'Enter' && parent.type.name === 'paragraph' && parent.content.size === 0) {
    event.preventDefault();
    return adjustBlockIndent(view, -1);
  }
  return false;
}

export function findMatches(doc, query, exact) {
  if (!query) return [];
  const literal = new RegExp(query.replace(/[.*+?^\${}()|[\]\\]/g, '\\$&'), exact ? 'g' : 'gi');
  const matches = [];
  doc.descendants((node, pos) => {
    if (!node.isTextblock) return true;
    const content = node.textBetween(0, node.content.size, '', '\ufffc');
    for (const hit of content.matchAll(literal)) {
      const from = pos + 1 + hit.index;
      matches.push({ from, to: from + hit[0].length });
    }
    return false;
  });
  return matches;
}

function clipboardLeafText(node, leafText) {
  if (node.type.name === 'hardBreak') return '\n';
  if (node.type.name === 'mathInline') return node.attrs?.latex || '';
  return leafText ? leafText(node) : '';
}

function countTextblocks(fragment) {
  let count = 0;
  fragment.descendants(node => {
    if (node.isTextblock) {
      count++;
      return false;
    }
    return true;
  });
  return count;
}

function openOrderedListStarts(slice, view) {
  if (!view?.state?.selection || slice.openStart < 2) return [];
  const { $from } = view.state.selection;
  const starts = [];
  for (let depth = 1; depth <= $from.depth; depth++) {
    const ancestor = $from.node(depth);
    if (ancestor.type.name === 'orderedList') {
      const base = Number(ancestor.attrs?.start);
      const origin = Number.isInteger(base) && base >= 1 ? base : 1;
      starts.push(origin + $from.index(depth));
    }
  }
  return starts;
}

export function serializeClipboardText(slice, view, leafText) {
  if (!slice || slice.content.size === 0) return '';
  const leaf = node => clipboardLeafText(node, leafText);
  if ((slice.openStart > 0 || slice.openEnd > 0) && countTextblocks(slice.content) === 1) {
    let single = '';
    slice.content.descendants(node => {
      if (node.isTextblock) {
        single = node.textBetween(0, node.content.size, '\n', leaf);
        return false;
      }
      return true;
    });
    return single;
  }

  const openStarts = openOrderedListStarts(slice, view);
  let openStartIndex = 0;
  const lines = [];

  function serializeBlock(node, depth, atStartEdge) {
    const name = node.type.name;
    if (name === 'bulletList' || name === 'orderedList' || name === 'taskList') {
      let order = Number(node.attrs?.start);
      order = Number.isInteger(order) && order >= 1 ? order : 1;
      if (name === 'orderedList' && atStartEdge && openStartIndex < openStarts.length) {
        order = openStarts[openStartIndex++];
      }
      const indent = '  '.repeat(depth);
      for (let i = 0; i < node.childCount; i++) {
        const item = node.child(i);
        const prefix = name === 'orderedList'
          ? `${order + i}. `
          : name === 'taskList'
            ? (item.attrs?.checked ? '- [x] ' : '- [ ] ')
            : '- ';
        const continuation = ' '.repeat(indent.length + prefix.length);
        let usedPrefix = false;
        for (let j = 0; j < item.childCount; j++) {
          const child = item.child(j);
          const childEdge = atStartEdge && i === 0 && j === 0;
          if (listNames.has(child.type.name)) {
            serializeBlock(child, depth + 1, childEdge);
          } else {
            const subLines = [];
            serializeInto(child, subLines);
            for (const subLine of subLines) {
              if (!usedPrefix) {
                lines.push(indent + prefix + subLine);
                usedPrefix = true;
              } else {
                lines.push(continuation + subLine);
              }
            }
          }
        }
      }
      return;
    }
    if (name === 'table') {
      node.forEach(row => {
        const cells = [];
        row.forEach(cell => {
          const cellLines = [];
          cell.forEach(child => serializeInto(child, cellLines));
          cells.push(cellLines.join(' ').trim());
        });
        lines.push(cells.join('\t'));
      });
      return;
    }
    if (name === 'horizontalRule') {
      lines.push('---');
      return;
    }
    if (name === 'mathBlock') {
      if (node.attrs?.latex) lines.push(node.attrs.latex);
      return;
    }
    if (node.isTextblock) {
      lines.push(node.textBetween(0, node.content.size, '\n', leaf));
      return;
    }
    if (node.isAtom) {
      const text = leaf(node);
      if (text) lines.push(text);
      return;
    }
    for (let i = 0; i < node.childCount; i++) {
      serializeBlock(node.child(i), depth, atStartEdge && i === 0);
    }
  }

  function serializeInto(node, target) {
    const before = lines.length;
    serializeBlock(node, 0, false);
    target.push(...lines.splice(before));
  }

  for (let i = 0; i < slice.content.childCount; i++) {
    serializeBlock(slice.content.child(i), 0, i === 0);
  }
  return lines.join('\n');
}

export function listItemMarkerAttrs(node, validTones) {
  if (!node || node.type.name !== 'listItem') return null;
  const first = node.firstChild;
  if (!first || !first.isTextblock || first.content.size === 0) return null;

  let hasVisibleText = false;
  let commonColorKey = null;
  let commonColor = null;
  let allBold = true;

  for (let i = 0; i < first.childCount; i++) {
    const child = first.child(i);
    if (!child.isText || !/\S/.test(child.text)) continue;
    hasVisibleText = true;

    const styleMark = child.marks.find(mark => mark.type.name === 'textStyle');
    const tone = styleMark?.attrs?.tone;
    const rawColor = typeof styleMark?.attrs?.color === 'string' ? styleMark.attrs.color.trim() : '';
    let key = '';
    let value = null;
    if (tone && (!validTones || Object.hasOwn(validTones, tone))) {
      key = 'tone:' + tone;
      value = { tone };
    } else if (rawColor && (typeof CSS === 'undefined' || CSS.supports('color', rawColor))) {
      key = 'color:' + rawColor.toLowerCase();
      value = { color: rawColor };
    }

    if (commonColorKey === null) {
      commonColorKey = key;
      commonColor = value;
    } else if (key !== commonColorKey) {
      commonColorKey = '';
      commonColor = null;
    }

    if (!child.marks.some(mark => mark.type.name === 'bold')) allBold = false;
  }

  if (!hasVisibleText) return null;
  const attrs = {};
  if (commonColor?.tone) attrs['data-marker-tone'] = commonColor.tone;
  else if (commonColor?.color) {
    attrs['data-marker-color'] = 'true';
    attrs.style = '--marker-color:' + commonColor.color;
  }
  if (allBold) attrs['data-marker-bold'] = 'true';
  return Object.keys(attrs).length ? attrs : null;
}

const VALID_TABLE_ALIGNS = new Set(['left', 'center', 'right', 'justify']);

function extractCellAlign(cell) {
  const direct = (cell.getAttribute?.('data-align') || cell.getAttribute?.('align') || '').trim().toLowerCase();
  if (VALID_TABLE_ALIGNS.has(direct)) return direct;
  const style = cell.getAttribute?.('style') || '';
  const match = style.match(/(?:^|;)\s*text-align\s*:\s*(left|center|right|justify)\b/i);
  if (match) return match[1].toLowerCase();
  const child = cell.firstElementChild;
  if (child) {
    const childAlign = (child.getAttribute?.('data-align') || child.getAttribute?.('align') || '').trim().toLowerCase();
    if (VALID_TABLE_ALIGNS.has(childAlign)) return childAlign;
    const childStyle = child.getAttribute?.('style') || '';
    const childMatch = childStyle.match(/(?:^|;)\s*text-align\s*:\s*(left|center|right|justify)\b/i);
    if (childMatch) return childMatch[1].toLowerCase();
  }
  return '';
}

export function normalizePastedTableHTML(html, doc = typeof document !== 'undefined' ? document : null) {
  if (!html || !/<table\b/i.test(html) || !doc) return html;
  const root = doc.createElement('div');
  root.innerHTML = html;
  const tables = [...root.querySelectorAll('table')];
  if (!tables.length) return html;
  for (const table of tables) {
    for (const col of [...table.querySelectorAll('colgroup, col')]) col.remove();
    for (const attr of ['style', 'width', 'height', 'class', 'border', 'cellpadding', 'cellspacing', 'bgcolor']) {
      table.removeAttribute(attr);
    }
    const rows = [...table.querySelectorAll('tr')];
    const hasHeader = Boolean(table.querySelector('th'));
    const promoteFirstRow = !hasHeader && rows.length >= 2;
    rows.forEach((row, rowIndex) => {
      for (const attr of ['style', 'height', 'class', 'bgcolor', 'valign']) row.removeAttribute(attr);
      const cells = [...row.children].filter(el => el.tagName === 'TD' || el.tagName === 'TH');
      for (const cell of cells) {
        const align = extractCellAlign(cell);
        const target = promoteFirstRow && rowIndex === 0 && cell.tagName === 'TD'
          ? doc.createElement('th') : cell;
        if (target !== cell) {
          for (const keep of ['colspan', 'rowspan']) {
            const val = cell.getAttribute(keep);
            if (val && Number(val) > 1) target.setAttribute(keep, val);
          }
          while (cell.firstChild) target.append(cell.firstChild);
          cell.replaceWith(target);
        } else {
          for (const attr of ['style', 'width', 'height', 'class', 'bgcolor', 'valign', 'align', 'nowrap']) {
            target.removeAttribute(attr);
          }
        }
        if (align) target.setAttribute('data-align', align);
      }
    });
  }
  return root.innerHTML;
}

export function tsvToMarkdownTable(text) {
  if (!text || typeof text !== 'string' || !text.includes('\t')) return null;
  const rawLines = text.replace(/\r\n?/g, '\n').split('\n');
  while (rawLines.length && !rawLines[0].trim()) rawLines.shift();
  while (rawLines.length && !rawLines[rawLines.length - 1].trim()) rawLines.pop();
  if (rawLines.length < 2) return null;
  // Require every line to look tabular (contain at least one tab) to avoid turning
  // indented code or prose with an accidental tab into a table.
  const rows = rawLines.map(line => line.split('\t'));
  if (!rows.every(cells => cells.length >= 2)) return null;
  const maxCols = rows.reduce((max, cells) => Math.max(max, cells.length), 0);
  if (maxCols < 2 || maxCols > 20) return null;
  const hasVisibleContent = rows.some(cells => cells.some(cell => cell.trim().length > 0));
  if (!hasVisibleContent) return null;
  const escapeCell = value => value.trim().replace(/\|/g, '\\|');
  const formatRow = cells => {
    const padded = [];
    for (let i = 0; i < maxCols; i++) padded.push(escapeCell(cells[i] ?? ''));
    return '| ' + padded.join(' | ') + ' |';
  };
  const header = formatRow(rows[0]);
  const separator = '| ' + Array.from({ length: maxCols }, () => '---').join(' | ') + ' |';
  const body = rows.slice(1).map(formatRow);
  return [header, separator, ...body].join('\n');
}
