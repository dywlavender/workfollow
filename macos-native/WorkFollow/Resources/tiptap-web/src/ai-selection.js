import { closeHistory } from '@tiptap/pm/history';
import { DOMParser, Fragment, Slice } from '@tiptap/pm/model';
import { Selection } from '@tiptap/pm/state';
import { markdownDOM, toMarkdown } from './markdown.js';
import { bodyStart } from './editing.js';

const intents = new Set(['polish', 'shorten', 'expand', 'translate', 'extract']);
const readText = (doc, from, to) => doc.textBetween(from, to, '\n', node => node.attrs.title || node.attrs.alt || ' ');

function parseBody(schema, container) {
  return DOMParser.fromSchema(schema).parseSlice(container).content;
}

export function createAIWriting({ getEditor, getSession, getRevision, canWrite, post, onCapture }) {
  let lastWrite;

  function writable(expected) {
    const editor = getEditor(), session = getSession();
    if (!editor?.isEditable || !session || !canWrite()) return null;
    if (expected && (expected.token !== session.token || expected.noteID !== session.id ||
      expected.revision !== getRevision())) return null;
    return editor;
  }

  function version() {
    const { id: noteID, token } = getSession();
    return { token, noteID, revision: getRevision() };
  }

  function selectionSnapshot() {
    const editor = writable();
    if (!editor) return null;
    const { doc, selection: { from, to, $from, $to } } = editor.state;
    const text = readText(doc, from, to);
    if (from === to || !text.trim()) return null;
    const previousBlockSize = doc.maybeChild($from.index(0) - 1)?.nodeSize ?? 0;
    const nextBlockSize = doc.maybeChild($to.indexAfter(0))?.nodeSize ?? 0;
    const start = ($from.depth ? $from.before(1) : from) - previousBlockSize;
    const end = ($to.depth ? $to.after(1) : to) + nextBlockSize;
    const context = [
      ['选区前', readText(doc, start, from).trim()],
      ['选区后', readText(doc, to, end).trim()],
    ].filter(([, body]) => body).map(([label, body]) => label + '：\n' + body).join('\n\n');
    return { ...version(), from, to, text, title: getSession().title ?? doc.firstChild.textContent, context };
  }

  function capture(intent) {
    if (!intents.has(intent)) return;
    const selection = selectionSnapshot();
    const request = selection && onCapture(selection, intent);
    if (request != null) post({ type: 'aiSelection', intent, request, ...selection });
  }

  function write(editor, transaction) {
    if (!transaction.docChanged || transaction.doc.eq(editor.state.doc)) return null;
    editor.view.dispatch(closeHistory(transaction).scrollIntoView());
    // Isolate the write from both earlier and later typing in the native undo history.
    editor.view.dispatch(closeHistory(editor.state.tr).setMeta('addToHistory', false));
    lastWrite = version();
    return lastWrite.revision;
  }

  function writeSelection(packet) {
    const editor = writable(packet);
    if (!editor) return null;
    const { from, to, original, text, inserting } = packet;
    const { doc, schema, tr } = editor.state;
    if (!Number.isInteger(from) || !Number.isInteger(to) || from < 0 || to <= from ||
        to > doc.content.size || typeof text !== 'string' || !text.trim() ||
        readText(doc, from, to) !== original) return null;
    const $from = doc.resolve(from), $to = doc.resolve(to);
    if (!inserting && $from.sameParent($to) && $from.parent.type.spec.code) {
      return write(editor, tr.insertText(text, from, to));
    }
    if ($from.sameParent($to) && $from.parent.type.name === 'noteTitle' && !inserting) {
      return write(editor, tr.insertText(text.replace(/\s*\n\s*/g, ' '), from, to));
    }
    const body = parseBody(schema, markdownDOM(text));
    if (inserting) {
      for (let depth = $to.depth; depth > 0; depth--) {
        const index = $to.indexAfter(depth - 1);
        if ($to.node(depth - 1).canReplace(index, index, body)) return write(editor, tr.insert($to.after(depth), body));
      }
      return write(editor, tr.insert(Math.max(to, bodyStart(doc)), body));
    }
    const openStart = body.firstChild?.type.name === 'paragraph' ? 1 : 0;
    const openEnd = body.lastChild?.type.name === 'paragraph' ? 1 : 0;
    const slice = new Slice(body, openStart, openEnd);
    return slice.size ? write(editor, tr.replaceRange(from, to, slice)) : null;
  }

  function bodySnapshot() {
    const editor = writable();
    if (!editor) return null;
    const { doc } = editor.state;
    const hasTitle = bodyStart(doc) > 0;
    const content = hasTitle ? Fragment.from(doc.firstChild.type.create()).append(doc.content.cutByIndex(1, doc.childCount)) : doc.content;
    return { ...version(), title: getSession().title ?? doc.firstChild.textContent, content: toMarkdown(doc.copy(content)) };
  }

  function writeBody(packet) {
    const editor = writable(packet);
    if (!editor || typeof packet.text !== 'string' || !packet.text.trim()) return null;
    const { doc, schema, tr } = editor.state;
    const container = markdownDOM(packet.text);
    const heading = container.firstElementChild;
    const start = bodyStart(doc);
    if (start && heading?.tagName === 'H1' && heading.textContent.trim() === doc.firstChild.textContent.trim()) heading.remove();
    if (!container.firstElementChild) return null;
    tr.replaceWith(start, doc.content.size, parseBody(schema, container));
    tr.setSelection(Selection.near(tr.doc.resolve(start)));
    return write(editor, tr);
  }

  function undoWrite(packet) {
    const editor = writable(packet);
    if (!editor || lastWrite?.token !== packet.token || lastWrite.revision !== packet.revision) return false;
    if (!editor.commands.undo()) return false;
    lastWrite = undefined;
    return true;
  }

  return { capture, bridge: {
    aiSelectionSnapshot: selectionSnapshot, aiWriteSelection: writeSelection,
    aiBodySnapshot: bodySnapshot, aiWriteBody: writeBody, aiUndoWrite: undoWrite,
  } };
}
