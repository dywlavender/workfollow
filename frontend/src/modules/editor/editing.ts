import { createChainableState, Extension, InputRule, markInputRule, type Editor } from '@tiptap/core'
import { Fragment, type Node as ProseMirrorNode, type Slice } from '@tiptap/pm/model'
import { liftListItem, sinkListItem } from '@tiptap/pm/schema-list'
import { NodeSelection, Plugin, PluginKey, Selection, TextSelection, type EditorState, type Transaction } from '@tiptap/pm/state'
import { findTable } from '@tiptap/pm/tables'
import { canSplit } from '@tiptap/pm/transform'
import { Decoration, DecorationSet, type EditorView } from '@tiptap/pm/view'
import DOMPurify from 'dompurify'

const MAX_INDENT_LEVEL = 6

export function createImeGuard() {
  let composing = false
  let settling = false
  let settleTimer: number | undefined
  let composingHeading: { pos: number; node: ProseMirrorNode } | undefined

  return {
    isBusy(view?: EditorView | null) {
      return composing || settling || Boolean(view?.composing)
    },
    onBeforeInput(view: EditorView, event: InputEvent): boolean {
      if (!view.editable || event.target !== view.dom) return false
      if (event.inputType === 'deleteCompositionText' && composing) {
        const { $from } = view.state.selection
        if ($from.parent.type.name === 'heading') {
          composingHeading = { pos: $from.before(), node: $from.parent }
        }
      }
      if (
        !event.cancelable
        || (event.inputType !== 'insertParagraph' && event.inputType !== 'insertLineBreak')
        || !(event.isComposing || composing || settling || view.composing)
      ) {
        return false
      }
      event.preventDefault()
      return true
    },
    onCompositionStart() {
      composingHeading = undefined
      composing = true
      if (settleTimer !== undefined) window.clearTimeout(settleTimer)
      settleTimer = undefined
    },
    onCompositionEnd(onSettled?: () => void, view?: EditorView | null) {
      const heading = composingHeading
      composingHeading = undefined
      composing = false
      settling = true
      if (settleTimer !== undefined) window.clearTimeout(settleTimer)
      settleTimer = window.setTimeout(() => {
        settling = false
        settleTimer = undefined
        if (heading && view && view.editable && !composing && !view.composing) {
          const { $from } = view.state.selection
          if ($from.parent.type.name === 'paragraph' && $from.before() === heading.pos) {
            view.dispatch(
              view.state.tr
                .setNodeMarkup(heading.pos, heading.node.type, heading.node.attrs)
                .setMeta('addToHistory', false),
            )
          }
        }
        onSettled?.()
      }, 25)
    },
    destroy() {
      if (settleTimer !== undefined) window.clearTimeout(settleTimer)
      settleTimer = undefined
      composingHeading = undefined
      composing = false
      settling = false
    },
  }
}

export function leafNodeText(node: ProseMirrorNode): string {
  if (node.type.name === 'hardBreak') return '\n'
  if (node.type.name === 'inlineTag') return `#${String(node.attrs.name ?? '')}`
  if (node.type.name === 'mathInline') return String(node.attrs.latex ?? '')
  if (node.type.name === 'dateChip') return String(node.attrs.date ?? '')
  if (node.type.name === 'wikiLink') return String(node.attrs.title ?? '')
  if (node.type.name === 'fileCard') return String(node.attrs.name ?? '')
  if (node.type.name === 'bookmark') return String(node.attrs.title || node.attrs.href || '')
  return String(node.attrs.title || node.attrs.name || node.attrs.date || '')
}

function moveSelection(tr: Transaction, selection: Selection, map: (pos: number) => number): Transaction {
  const original = selection.toJSON() as Record<string, unknown>
  if (typeof original.anchor === 'number') original.anchor = map(original.anchor)
  if (typeof original.head === 'number') original.head = map(original.head)
  try {
    return tr.setSelection(Selection.fromJSON(tr.doc, original))
  } catch {
    return tr
  }
}

function swapSiblings(view: EditorView, start: number, left: ProseMirrorNode, right: ProseMirrorNode, selection: Selection) {
  const boundary = start + left.nodeSize
  const end = boundary + right.nodeSize
  const tr = view.state.tr.replaceWith(start, end, Fragment.fromArray([right, left]))
  const map = (pos: number) => (pos < start || pos > end ? pos : pos < boundary ? pos + right.nodeSize : pos - left.nodeSize)
  view.dispatch(moveSelection(tr, selection, map).scrollIntoView())
}

export function moveParagraph(view: EditorView, direction: -1 | 1): boolean {
  const { state } = view
  const { selection } = state
  let depth = selection.$from.depth
  while (depth > 1 && !['listItem', 'taskItem'].includes(selection.$from.node(depth).type.name)) depth -= 1
  const $pos = selection.$from
  const parent = depth ? $pos.node(depth - 1) : state.doc
  const index = depth ? $pos.index(depth - 1) : $pos.index(0)
  const next = index + direction
  if (index < 0 || next < 0 || next >= parent.childCount) return false
  const current = parent.child(index)
  const other = parent.child(next)
  const position = depth ? $pos.before(depth) : selection.from
  if (selection.to > position + current.nodeSize) return false
  if (direction < 0) swapSiblings(view, position - other.nodeSize, other, current, selection)
  else swapSiblings(view, position, current, other, selection)
  return true
}

export function changedDocRange(tr: Transaction): { from: number; to: number } | null {
  if (!tr.docChanged) return null
  let min = Number.POSITIVE_INFINITY
  let max = -1
  const totalMaps = tr.mapping.maps.length
  for (let i = 0; i < totalMaps; i += 1) {
    const tail = tr.mapping.slice(i + 1)
    tr.mapping.maps[i].forEach((_oldStart, _oldEnd, newStart, newEnd) => {
      const mappedFrom = tail.map(newStart, -1)
      const mappedTo = tail.map(newEnd, 1)
      if (mappedFrom < min) min = mappedFrom
      if (mappedTo > max) max = mappedTo
    })
  }
  if (!Number.isFinite(min) || max < 0) {
    return { from: 0, to: tr.doc.content.size }
  }
  const size = tr.doc.content.size
  const clampedFrom = Math.max(0, Math.min(min, size))
  const clampedTo = Math.max(clampedFrom, Math.min(max, size))
  const $from = tr.doc.resolve(clampedFrom)
  const $to = tr.doc.resolve(clampedTo)
  const blockFrom = $from.depth > 0 ? $from.before(1) : clampedFrom
  const blockTo = $to.depth > 0 ? $to.after(1) : clampedTo
  return { from: Math.max(0, blockFrom), to: Math.min(size, blockTo) }
}

export function reorderBlock(view: EditorView, from: number, to: number): boolean {
  const { state } = view
  const block = state.doc.nodeAt(from)
  if (!block || from < 0 || to === from || to === from + block.nodeSize) return false
  const tr = state.tr.delete(from, from + block.nodeSize)
  const target = tr.mapping.map(to)
  tr.insert(target, block)
  view.dispatch(
    moveSelection(tr, state.selection, (pos) =>
      pos >= from && pos <= from + block.nodeSize ? target + pos - from : tr.mapping.map(pos),
    ).scrollIntoView().setMeta('uiEvent', 'drop'),
  )
  return true
}

export function pasteMatchingStyle(view: EditorView, value: string): boolean {
  const text = String(value ?? '').replace(/\r\n?/g, '\n')
  if (!text) return false
  const { selection, schema, storedMarks } = view.state
  if (selection.$from.parent.type.spec.code) {
    view.dispatch(view.state.tr.insertText(text).scrollIntoView())
    return true
  }
  const marks = storedMarks ?? selection.$from.marks()
  const lines = text.split('\n')
  const tr = view.state.tr
  if (lines.length === 1) {
    tr.insertText(text)
  } else {
    tr.deleteSelection()
    let cursor = tr.selection.from
    lines.forEach((line, index) => {
      if (index > 0) {
        if (canSplit(tr.doc, cursor)) {
          tr.split(cursor)
          cursor += 2
        } else if (schema.nodes.hardBreak) {
          tr.insert(cursor, schema.nodes.hardBreak.create())
          cursor += 1
        }
      }
      if (line) {
        tr.insert(cursor, schema.text(line, marks))
        cursor += line.length
      }
    })
    tr.setSelection(TextSelection.create(tr.doc, cursor))
  }
  view.dispatch(tr.scrollIntoView().setMeta('uiEvent', 'paste'))
  return true
}

/**
 * Tracks Shift+Cmd/Ctrl+V so the immediately following paste event bypasses
 * HTML/Markdown rich-paste handlers and inserts plain text matching style.
 */
export function createPlainPasteTracker() {
  let active = false
  let resetTimer: ReturnType<typeof globalThis.setTimeout> | undefined

  return {
    onKeyDown(event: KeyboardEvent) {
      if ((event.metaKey || event.ctrlKey) && event.shiftKey && !event.altKey && event.key.toLowerCase() === 'v') {
        active = true
        if (resetTimer !== undefined) globalThis.clearTimeout(resetTimer)
        resetTimer = globalThis.setTimeout(() => {
          active = false
          resetTimer = undefined
        }, 450)
      }
    },
    consume(): boolean {
      if (!active) return false
      active = false
      if (resetTimer !== undefined) globalThis.clearTimeout(resetTimer)
      resetTimer = undefined
      return true
    },
    destroy() {
      active = false
      if (resetTimer !== undefined) globalThis.clearTimeout(resetTimer)
      resetTimer = undefined
    },
  }
}

const alertRule = /^(?:>\s*)?\[!(note|tip|important|warning|caution)\]\s*$/i
const dividerRule = /^(?:-{3}|\*{3}|——)\s*$/

function createShortcutBlock(state: EditorState, range: { to: number }, marker: string) {
  const { $from, empty } = state.selection
  const source = $from.parent
  if (!empty || !source.isTextblock || source.type.spec.code) return null
  const { schema } = state
  const paragraph = schema.nodes.paragraph
  const from = $from.before()
  const to = $from.after()
  const tail = source.content.cut(Math.min(source.content.size, Math.max(0, range.to - $from.start())))
  const body = paragraph.create(null, tail)
  const found = marker.match(alertRule)
  let node: ProseMirrorNode | null = null
  let start = from
  let end = to
  let caret = 2

  if (found && schema.nodes.callout) {
    const parent = $from.node(-1)
    const index = $from.index(-1)
    const callout = schema.nodes.callout
    const kind = found[1].toLowerCase()
    if (parent.type.name === 'blockquote') {
      const children: ProseMirrorNode[] = []
      parent.forEach((child, _, i) => children.push(i === index ? body : child))
      node = callout.create({ kind }, children)
      start = $from.before(-1)
      end = $from.after(-1)
      for (let i = 0; i < index; i += 1) caret += children[i].nodeSize
    } else if ((source.type === paragraph || marker.startsWith('>')) && parent.canReplaceWith(index, index + 1, callout)) {
      node = callout.create({ kind }, body)
    }
  } else if (marker.trim() === '>>>' && schema.nodes.toggle) {
    node = schema.nodes.toggle.create(null, body)
  } else if (/^(?:\[[ x]?\]|【[ 　xｘ]?】)\s*$/i.test(marker) && schema.nodes.taskList && schema.nodes.taskItem) {
    const item = schema.nodes.taskItem.create({ checked: /^[\[【][xｘ]/i.test(marker) }, body)
    node = schema.nodes.taskList.create(null, item)
    caret = 3
  } else if (/^\d+、\s*$/.test(marker) && schema.nodes.orderedList && schema.nodes.listItem) {
    const listStart = Number.parseInt(marker, 10)
    if (!Number.isSafeInteger(listStart) || listStart < 1) return null
    node = schema.nodes.orderedList.create({ start: listStart }, schema.nodes.listItem.create(null, body))
    caret = 3
  } else if (/^》\s*$/.test(marker) && schema.nodes.blockquote) {
    node = schema.nodes.blockquote.create(null, body)
  } else if (dividerRule.test(marker) && schema.nodes.horizontalRule) {
    return { start, end, content: [schema.nodes.horizontalRule.create(), body], caret: 2 }
  }

  return node ? { start, end, content: node, caret } : null
}

function applyShortcut(tr: Transaction, replacement: { start: number; end: number; content: ProseMirrorNode | ProseMirrorNode[]; caret: number }) {
  const { start, end, content, caret } = replacement
  tr.replaceWith(start, end, content)
  tr.setSelection(TextSelection.near(tr.doc.resolve(Math.min(start + caret, tr.doc.content.size))))
}

export function createNoteInputRulesExtension(isBusy: () => boolean = () => false) {
  return Extension.create({
    name: 'workFollowNoteInputRules',
    priority: 120,
    addInputRules() {
      const highlight = markInputRule({
        find: /(==([^=\n]+)==)$/,
        type: this.editor.schema.marks.highlight,
      })
      const wrap = new InputRule({
        find: /^(?:>?\s*\[!(?:note|tip|important|warning|caution)\]|>>>|\[[ x]?\]|【[ 　xｘ]?】|\d+、|》|——|---|\*\*\*)[ 　]$/i,
        handler: ({ state, range, match }) => {
          if (isBusy()) return null
          const replacement = createShortcutBlock(state, range, match[0])
          if (!replacement) return null
          applyShortcut(state.tr, replacement)
        },
      })
      return [
        new InputRule({
          find: highlight.find,
          handler: (args) => (isBusy() ? null : highlight.handler(args)),
        }),
        wrap,
      ]
    },
  })
}

export function noteRuleEnter(view: EditorView): boolean {
  const { state } = view
  if (!state.selection.empty) return false
  const { $from } = state.selection
  const marker = $from.parent.textContent
  if (
    $from.parentOffset !== $from.parent.content.size
    || (!alertRule.test(marker) && !/^——\s*$/.test(marker))
  ) return false
  const replacement = createShortcutBlock(state, { to: $from.pos }, marker)
  if (!replacement) return false
  const tr = state.tr
  applyShortcut(tr, replacement)
  view.dispatch(tr.scrollIntoView())
  return true
}

export function noteHeadingEnter(editor: Editor, event: KeyboardEvent): boolean {
  if (event.key !== 'Enter' || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return false
  const { state, view } = editor
  const { $from, empty } = state.selection
  const heading = $from.parent
  if (!empty || heading.type !== state.schema.nodes.heading || $from.parentOffset !== heading.content.size) return false
  if (!heading.content.size) return setParagraphStyle(view, 'paragraph')

  const after = $from.after()
  const tr = state.tr.insert(after, state.schema.nodes.paragraph.create())
  tr.setSelection(TextSelection.create(tr.doc, after + 1))
  tr.setStoredMarks([])
  view.dispatch(tr.scrollIntoView())
  return true
}

const LEAD_BLOCKS = new Set(['table', 'codeBlock', 'image', 'diagramBlock', 'toggle', 'columns', 'fileCard', 'bookmark', 'mathBlock'])

function leadBlockPosition(doc: ProseMirrorNode): number | null {
  const first = doc.firstChild
  return first && LEAD_BLOCKS.has(first.type.name) ? 0 : null
}

function insertLeadParagraph(view: EditorView): boolean {
  const { state } = view
  const pos = leadBlockPosition(state.doc)
  if (pos === null) return false
  const tr = state.tr.insert(pos, state.schema.nodes.paragraph.create())
  tr.setSelection(TextSelection.create(tr.doc, pos + 1))
  view.dispatch(tr.scrollIntoView())
  view.focus()
  return true
}

export function leadingParagraphKey(view: EditorView, event: KeyboardEvent): boolean {
  const { doc, selection } = view.state
  if (event.key !== 'Enter' || !(event.metaKey || event.ctrlKey) || !event.shiftKey || event.altKey) return false
  const pos = leadBlockPosition(doc)
  if (pos === null) return false
  const atLeadingNode = selection instanceof NodeSelection && selection.from === pos
  const firstCaret = doc.nodeAt(pos)?.isAtom ? null : Selection.findFrom(doc.resolve(pos), 1, true)
  const atLeadingCaret = selection.empty && selection.$from.depth >= 1 && selection.$from.before(1) === pos
    && selection.from === firstCaret?.from
  return (atLeadingNode || atLeadingCaret) && insertLeadParagraph(view)
}

const leadingParagraphKeyPlugin = new PluginKey('workFollowLeadingParagraph')

export function createLeadingParagraphPlugin(isBusy: () => boolean = () => false): Plugin {
  return new Plugin({
    key: leadingParagraphKeyPlugin,
    props: {
      decorations(state) {
        const pos = leadBlockPosition(state.doc)
        if (pos === null) return DecorationSet.empty
        return DecorationSet.create(state.doc, [
          Decoration.widget(
            pos,
            (view) => {
              const line = document.createElement('div')
              line.className = 'wf-lead-insert'
              const button = document.createElement('button')
              button.type = 'button'
              button.textContent = '+ 在上方插行'
              button.setAttribute('aria-label', '在上方插行 (⌘/Ctrl+Shift+Enter)')
              button.onmousedown = (e) => e.preventDefault()
              button.onclick = () => {
                if (view.editable && !isBusy()) insertLeadParagraph(view)
              }
              line.append(button)
              return line
            },
            { key: 'wf-lead-insert', side: -1, ignoreSelection: true, stopEvent: () => true },
          ),
        ])
      },
    },
  })
}

export function indentCode(view: EditorView, delta: 1 | -1): boolean {
  const { state } = view
  const { $from, $to, empty } = state.selection
  if (!$from.parent.type.spec.code || !$from.sameParent($to)) return false
  const indent = '  '
  const tr = state.tr
  if (empty && delta > 0) {
    view.dispatch(tr.insertText(indent).scrollIntoView())
    return true
  }
  const text = $from.parent.textContent
  const first = text.slice(0, $from.parentOffset).lastIndexOf('\n') + 1
  const end = empty ? $from.parentOffset + 1 : $to.parentOffset
  const starts = [first]
  for (let nl = text.indexOf('\n', first); nl !== -1 && nl + 1 < end; nl = text.indexOf('\n', nl + 1)) {
    starts.push(nl + 1)
  }
  for (const offset of starts.reverse()) {
    const pos = $from.start() + offset
    if (delta > 0) {
      tr.insertText(indent, pos)
    } else {
      const ws = text.slice(offset).match(/^(?:\t| {1,2})/)?.[0]
      if (ws) tr.delete(pos, pos + ws.length)
    }
  }
  if (tr.docChanged) view.dispatch(tr.scrollIntoView())
  return true
}

const ITEM_NAMES = new Set(['listItem', 'taskItem'])
const LIST_NAMES = new Set(['bulletList', 'orderedList', 'taskList'])
const CONTAINERS = new Set(['blockquote', 'callout', 'toggle'])
const PARAGRAPH_TYPES = new Set(['paragraph', 'heading'])

export function adjustBlockIndent(view: EditorView, delta: 1 | -1): boolean {
  const { state } = view
  const { doc, selection } = state
  const targets: Array<{ node: ProseMirrorNode; pos: number }> = []
  doc.nodesBetween(selection.from, selection.to, (node, pos) => {
    if (node.type.name === 'listItem' || node.type.name === 'taskItem' || node.type.name === 'codeBlock') return false
    if (node.type.name === 'paragraph' || node.type.name === 'heading') {
      targets.push({ node, pos })
      return false
    }
    return true
  })
  if (!targets.length) return false
  const tr = state.tr
  for (const { node, pos } of targets) {
    const current = Number(node.attrs.indent) || 0
    const next = Math.max(0, Math.min(MAX_INDENT_LEVEL, current + delta))
    if (next !== current) tr.setNodeMarkup(pos, undefined, { ...node.attrs, indent: next || null })
  }
  if (!tr.docChanged) return false
  view.dispatch(tr.scrollIntoView())
  return true
}

function adjustNodeIndent(view: EditorView, pos: number, node: ProseMirrorNode, delta: 1 | -1): boolean {
  const current = Number(node.attrs?.indent) || 0
  const next = Math.max(0, Math.min(MAX_INDENT_LEVEL, current + delta))
  if (next === current) return false
  const tr = view.state.tr.setNodeMarkup(pos, undefined, { ...node.attrs, indent: next || null })
  view.dispatch(tr.scrollIntoView())
  return true
}

export function editorIndent(view: EditorView, delta: 1 | -1): boolean {
  const { state } = view
  const { $from } = state.selection
  if ($from.parent.type.spec.code) return indentCode(view, delta)
  let itemDepth = -1
  let outerListDepth = -1
  let nestedList = false
  for (let depth = $from.depth; depth > 0; depth -= 1) {
    const name = $from.node(depth).type.name
    if (ITEM_NAMES.has(name)) {
      if (itemDepth < 0) itemDepth = depth
      else nestedList = true
    } else if (LIST_NAMES.has(name)) {
      outerListDepth = depth
    }
  }
  if (itemDepth > 0) {
    const type = $from.node(itemDepth).type
    if (delta > 0) {
      if (sinkListItem(type)(state, (tr) => view.dispatch(tr.scrollIntoView()))) return true
      if (outerListDepth > 0) {
        return adjustNodeIndent(view, $from.before(outerListDepth), $from.node(outerListDepth), delta)
      }
      return false
    }
    if (nestedList) {
      return liftListItem(type)(state, (tr) => view.dispatch(tr.scrollIntoView()))
    }
    if (outerListDepth > 0) {
      const listNode = $from.node(outerListDepth)
      if ((Number(listNode.attrs?.indent) || 0) > 0) {
        return adjustNodeIndent(view, $from.before(outerListDepth), listNode, delta)
      }
    }
    return liftListItem(type)(state, (tr) => view.dispatch(tr.scrollIntoView()))
  }
  return adjustBlockIndent(view, delta)
}

export function tabIndentKey(editor: Editor, view: EditorView, event: KeyboardEvent): boolean {
  if (event.key !== 'Tab' || event.metaKey || event.ctrlKey || event.altKey || !editor.isEditable) return false
  const { $from } = view.state.selection
  if ($from.parent.type.spec.code) {
    event.preventDefault()
    indentCode(view, event.shiftKey ? -1 : 1)
    return true
  }
  if (findTable($from)) {
    if (!event.shiftKey) return false
    event.preventDefault()
    editor.commands.goToPreviousCell()
    return true
  }
  event.preventDefault()
  editorIndent(view, event.shiftKey ? -1 : 1)
  return true
}

export function indentableBackspaceOrEnter(view: EditorView, event: KeyboardEvent): boolean {
  const { state } = view
  const { selection } = state
  if (!selection.empty || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return false
  const { $from } = selection
  const parent = $from.parent
  if (event.key === 'Backspace' && $from.parentOffset === 0) {
    let itemDepth = -1
    let outerListDepth = -1
    let nestedList = false
    for (let depth = $from.depth; depth > 0; depth -= 1) {
      const name = $from.node(depth).type.name
      if (ITEM_NAMES.has(name)) {
        if (itemDepth < 0) itemDepth = depth
        else nestedList = true
      } else if (LIST_NAMES.has(name)) {
        outerListDepth = depth
      }
    }
    if (
      itemDepth > 0
      && !nestedList
      && outerListDepth > 0
      && $from.index(outerListDepth) === 0
      && $from.index(itemDepth) === 0
    ) {
      const listNode = $from.node(outerListDepth)
      if ((Number(listNode.attrs?.indent) || 0) > 0) {
        event.preventDefault()
        return adjustNodeIndent(view, $from.before(outerListDepth), listNode, -1)
      }
    }
  }
  const indent = Number(parent.attrs?.indent) || 0
  if (indent <= 0 || !PARAGRAPH_TYPES.has(parent.type.name)) return false
  if (event.key === 'Backspace' && $from.parentOffset === 0) {
    event.preventDefault()
    return adjustBlockIndent(view, -1)
  }
  if (event.key === 'Enter' && parent.type.name === 'paragraph' && parent.content.size === 0) {
    event.preventDefault()
    return adjustBlockIndent(view, -1)
  }
  return false
}

export interface ContainerKeyCallbacks {
  onFind?: (replace: boolean) => void
  onToggleSource?: () => void
  onDuplicateBlock?: () => void
  onToggleHighlight?: () => void
  onOpenLink?: () => void
  onCreateTask?: () => void
}

export function handleContainerKeys(
  editor: Editor,
  event: KeyboardEvent,
  callbacks: ContainerKeyCallbacks = {},
): boolean {
  const { view } = editor
  const { state } = view
  const { $from, empty } = state.selection
  const mod = event.metaKey || event.ctrlKey
  const key = event.key.toLowerCase()

  if (mod && !event.shiftKey && key === 'f') {
    event.preventDefault()
    callbacks.onFind?.(event.altKey)
    return true
  }
  if (mod && !event.shiftKey && !event.altKey && key === 'h' && callbacks.onFind) {
    event.preventDefault()
    callbacks.onFind(true)
    return true
  }
  if (mod && !event.shiftKey && !event.altKey && event.key === '/' && callbacks.onToggleSource) {
    event.preventDefault()
    callbacks.onToggleSource()
    return true
  }
  if (mod && event.altKey && !event.shiftKey && (event.key === 'ArrowUp' || event.key === 'ArrowDown')) {
    if (!editor.isEditable) return false
    event.preventDefault()
    return moveParagraph(view, event.key === 'ArrowUp' ? -1 : 1)
  }
  if (mod && event.shiftKey && !event.altKey && key === 'x' && editor.isEditable) {
    event.preventDefault()
    return editor.chain().focus().toggleStrike().run()
  }
  if (mod && event.altKey && !event.shiftKey && (key === 'h' || event.code === 'KeyH') && editor.isEditable && callbacks.onToggleHighlight) {
    event.preventDefault()
    callbacks.onToggleHighlight()
    return true
  }
  if (mod && event.altKey && !event.shiftKey && (key === 'k' || event.code === 'KeyK') && editor.isEditable && callbacks.onOpenLink) {
    event.preventDefault()
    callbacks.onOpenLink()
    return true
  }
  if (mod && event.altKey && !event.shiftKey && (key === 't' || event.code === 'KeyT') && editor.isEditable && callbacks.onCreateTask) {
    event.preventDefault()
    callbacks.onCreateTask()
    return true
  }
  if (mod && !event.altKey && !event.shiftKey && key === 'd' && editor.isEditable && callbacks.onDuplicateBlock) {
    event.preventDefault()
    callbacks.onDuplicateBlock()
    return true
  }

  if (!editor.isEditable) return false

  if (event.key === 'Tab' && !mod && !event.altKey) {
    if ($from.parent.type.spec.code) {
      event.preventDefault()
      return indentCode(view, event.shiftKey ? -1 : 1)
    }
    if (findTable($from)) {
      if (!event.shiftKey) return false
      event.preventDefault()
      return editor.commands.goToPreviousCell()
    }
  }

  if (!empty) return false

  // Cmd/Ctrl+Enter exits codeBlock / callout / toggle / blockquote / table / columns into a paragraph below.
  if (mod && event.key === 'Enter' && $from.depth >= 1) {
    const top = $from.node(1)
    if (['codeBlock', 'callout', 'toggle', 'blockquote', 'table', 'columns'].includes(top.type.name)) {
      event.preventDefault()
      const after = $from.after(1)
      const tr = state.tr.insert(after, state.schema.nodes.paragraph.create())
      view.dispatch(tr.setSelection(TextSelection.create(tr.doc, after + 1)).scrollIntoView())
      return true
    }
  }

  // ArrowDown at the end of a trailing non-paragraph block inserts a fresh paragraph below.
  if (event.key === 'ArrowDown' && !event.shiftKey && !mod && !event.altKey) {
    if (state.selection instanceof NodeSelection && state.selection.to === state.doc.content.size && state.selection.node.type.name !== 'paragraph') {
      event.preventDefault()
      const endPos = state.doc.content.size
      const tr = state.tr.insert(endPos, state.schema.nodes.paragraph.create())
      view.dispatch(tr.setSelection(TextSelection.create(tr.doc, endPos + 1)).scrollIntoView())
      return true
    }
    if ($from.depth >= 1 && $from.after(1) === state.doc.content.size) {
      const top = $from.node(1)
      if (['codeBlock', 'table', 'blockquote', 'callout', 'toggle', 'columns'].includes(top.type.name)) {
        const atLastLine = top.type.name === 'codeBlock' && $from.parent === top
          ? !top.textContent.slice($from.parentOffset).includes('\n')
          : view.endOfTextblock('down') && !Selection.findFrom(state.doc.resolve($from.after()), 1, true)
        if (atLastLine) {
          event.preventDefault()
          const after = $from.after(1)
          const tr = state.tr.insert(after, state.schema.nodes.paragraph.create())
          view.dispatch(tr.setSelection(TextSelection.create(tr.doc, after + 1)).scrollIntoView())
          return true
        }
      }
    }
  }

  // Enter on a trailing empty paragraph inside Callout / Toggle exits cleanly.
  if (event.key === 'Enter' && !event.shiftKey && !mod && !event.altKey && $from.depth >= 2) {
    const container = $from.node(1)
    if (
      (container.type.name === 'callout' || container.type.name === 'toggle')
      && $from.parent.type.name === 'paragraph'
      && $from.parent.content.size === 0
      && container.childCount >= 2
      && $from.index(1) === container.childCount - 1
    ) {
      event.preventDefault()
      const blockStart = $from.before($from.depth)
      const blockEnd = $from.after($from.depth)
      const tr = state.tr.delete(blockStart, blockEnd)
      const after = tr.mapping.map($from.after(1))
      tr.insert(after, state.schema.nodes.paragraph.create())
      view.dispatch(tr.setSelection(TextSelection.create(tr.doc, after + 1)).scrollIntoView())
      return true
    }
  }

  // Backspace at offset 0 of a single empty paragraph inside Callout / Toggle unwraps it.
  if (event.key === 'Backspace' && !mod && !event.altKey && $from.parentOffset === 0 && $from.depth >= 2) {
    const container = $from.node(1)
    if (
      (container.type.name === 'callout' || container.type.name === 'toggle')
      && container.childCount === 1
      && $from.parent.type.name === 'paragraph'
      && $from.parent.content.size === 0
    ) {
      event.preventDefault()
      const start = $from.before(1)
      const end = $from.after(1)
      const tr = state.tr.replaceWith(start, end, state.schema.nodes.paragraph.create())
      view.dispatch(tr.setSelection(TextSelection.create(tr.doc, start + 1)).scrollIntoView())
      return true
    }
  }

  return false
}

export interface BlockRef {
  pos: number
  node: ProseMirrorNode
}

export function currentBlock(view: EditorView): BlockRef | null {
  const { doc, selection } = view.state
  const { $from } = selection
  const pos = $from.depth ? $from.before(1) : selection.from
  const node = doc.nodeAt(pos)
  return node ? { pos, node } : null
}

export function canConvertBlock(node: ProseMirrorNode | null | undefined): boolean {
  if (!node) return false
  return (node.isTextblock && node.type.name !== 'image') || CONTAINERS.has(node.type.name) || LIST_NAMES.has(node.type.name)
}

export function currentParagraphStyle(selection: Selection) {
  const { $from } = selection
  const { parent: node, depth } = $from
  if (!PARAGRAPH_TYPES.has(node.type.name) && node.type.name !== 'codeBlock') return null
  const parent = depth > 0 ? $from.node(depth - 1) : null
  const item = parent && ITEM_NAMES.has(parent.type.name) && $from.index(depth - 1) === 0 ? parent.type : null
  const format = item
    ? $from.node(depth - 2).type.name
    : node.type.name === 'heading'
      ? `h${node.attrs.level}`
      : node.type.name
  return { node, pos: $from.before(), item, format }
}

function replaceBlockInTr(tr: Transaction, block: BlockRef, format: string): boolean {
  const { schema } = tr.doc.type
  const { pos, node } = block
  if (!canConvertBlock(node)) return false
  const paragraph = schema.nodes.paragraph
  const rows: ProseMirrorNode[] = []

  if (LIST_NAMES.has(node.type.name)) {
    node.forEach((item) => item.forEach((child) => rows.push(child)))
  } else if (CONTAINERS.has(node.type.name)) {
    node.forEach((child) => rows.push(child))
  } else if (node.type.name === 'codeBlock') {
    for (const line of node.textContent.split('\n')) {
      rows.push(paragraph.create(null, line ? schema.text(line) : null))
    }
  } else {
    rows.push(node)
  }

  const first = rows[0]
  const body = first?.isTextblock ? first.content : Fragment.empty
  const sharedAttrs = { ...(first?.attrs ?? {}), ...(node.attrs ?? {}) }
  let output: ProseMirrorNode[]

  if (format === 'codeBlock') {
    const text = node.textBetween(0, node.content.size, '\n')
    output = [schema.nodes.codeBlock.create(null, text ? schema.text(text) : null)]
  } else if (CONTAINERS.has(format) && schema.nodes[format]) {
    output = [schema.nodes[format].create(null, rows.length ? rows : [paragraph.create()])]
  } else if (LIST_NAMES.has(format) && schema.nodes[format]) {
    const itemType = schema.nodes[format === 'taskList' ? 'taskItem' : 'listItem']
    const children: ProseMirrorNode[] = []
    if (LIST_NAMES.has(node.type.name)) {
      node.forEach((entry) => {
        const firstChild = entry.firstChild
        const content = firstChild?.attrs?.indent
          ? entry.content.replaceChild(0, paragraph.create({ ...firstChild.attrs, indent: null }, firstChild.content))
          : entry.content
        children.push(itemType.create(entry.attrs, content))
      })
    } else {
      for (const row of rows) {
        children.push(
          itemType.create(
            null,
            row.isTextblock
              ? paragraph.create({ ...row.attrs, indent: null }, row.content)
              : [paragraph.create(), row],
          ),
        )
      }
    }
    output = [schema.nodes[format].create(null, children)]
  } else {
    const isHeading = /^h[1-6]$/.test(format)
    const targetType = isHeading ? schema.nodes.heading : paragraph
    const attrs = isHeading
      ? { textAlign: sharedAttrs.textAlign ?? null, indent: sharedAttrs.indent ?? null, bg: sharedAttrs.bg ?? null, level: Number(format[1]) }
      : { textAlign: sharedAttrs.textAlign ?? null, indent: sharedAttrs.indent ?? null, bg: sharedAttrs.bg ?? null }
    output = [targetType.create(attrs, body), ...rows.slice(first?.isTextblock ? 1 : 0)]
  }

  const $pos = tr.doc.resolve(pos)
  const index = $pos.index()
  const content = Fragment.fromArray(output)
  if (content.eq(Fragment.from(node)) || !$pos.parent.canReplace(index, index + 1, content)) return false
  tr.replaceWith(pos, pos + node.nodeSize, content)
  const target = tr.doc.resolve(Math.min(pos + 1, tr.doc.content.size))
  tr.setSelection(Selection.near(target, 1))
  return true
}

export function convertBlock(view: EditorView, block: BlockRef, format: string): boolean {
  const tr = view.state.tr
  if (!replaceBlockInTr(tr, block, format)) return false
  view.dispatch(tr.scrollIntoView())
  view.focus()
  return true
}

export function setParagraphStyle(view: EditorView, format: string): boolean {
  const { state } = view
  let block = currentParagraphStyle(state.selection)
  if (!block || block.format === format) return false
  const tr = state.tr
  if (block.item) {
    tr.setSelection(TextSelection.create(tr.doc, state.selection.from))
    while (block?.item) {
      const depth = tr.selection.$from.depth
      const chainable = createChainableState({ state, transaction: tr })
      if (!liftListItem(block.item)(chainable, () => undefined)) return false
      block = currentParagraphStyle(tr.selection)
      if (!block || tr.selection.$from.depth >= depth) return false
    }
    if (block?.format === format) {
      view.dispatch(tr.scrollIntoView())
      view.focus()
      return true
    }
  }
  if (!block || !replaceBlockInTr(tr, block, format)) return false
  view.dispatch(tr.scrollIntoView())
  view.focus()
  return true
}

export function clearBlockFormatting(view: EditorView): boolean {
  const { state } = view
  const { from, to, empty } = state.selection
  const tr = state.tr
  if (!empty) tr.removeMark(from, to)
  state.doc.nodesBetween(from, to, (node, pos) => {
    if (LIST_NAMES.has(node.type.name)) {
      if (node.attrs.indent || node.attrs.bg) {
        tr.setNodeMarkup(pos, undefined, { ...node.attrs, indent: null, bg: null })
      }
      return true
    }
    if (!PARAGRAPH_TYPES.has(node.type.name)) return true
    const { textAlign, indent, bg } = node.attrs
    const wholeHeading = node.type.name === 'heading' && !empty && from <= pos + 1 && to >= pos + 1 + node.content.size
    if (wholeHeading || textAlign || indent || bg) {
      tr.setNodeMarkup(
        pos,
        wholeHeading ? state.schema.nodes.paragraph : undefined,
        { ...node.attrs, textAlign: null, indent: null, bg: null },
      )
    }
    return false
  })
  if (empty) tr.setStoredMarks([])
  if (!tr.docChanged && !(empty && (state.storedMarks ?? state.selection.$from.marks()).length > 0)) return false
  view.dispatch(tr.scrollIntoView())
  view.focus()
  return true
}

function countTextblocks(fragment: Fragment): number {
  let count = 0
  fragment.descendants((node) => {
    if (node.isTextblock) {
      count += 1
      return false
    }
    return true
  })
  return count
}

function openOrderedListStarts(slice: Slice, view?: EditorView): number[] {
  if (!view?.state?.selection || slice.openStart < 2) return []
  const { $from } = view.state.selection
  const starts: number[] = []
  for (let depth = 1; depth <= $from.depth; depth += 1) {
    const ancestor = $from.node(depth)
    if (ancestor.type.name === 'orderedList') {
      const base = Number(ancestor.attrs?.start)
      const origin = Number.isInteger(base) && base >= 1 ? base : 1
      starts.push(origin + $from.index(depth))
    }
  }
  return starts
}

export function serializeClipboardText(slice: Slice, view?: EditorView): string {
  if (!slice || slice.content.size === 0) return ''
  if ((slice.openStart > 0 || slice.openEnd > 0) && countTextblocks(slice.content) === 1) {
    let single = ''
    slice.content.descendants((node) => {
      if (node.isTextblock) {
        single = node.textBetween(0, node.content.size, '\n', leafNodeText)
        return false
      }
      return true
    })
    return single
  }

  const openStarts = openOrderedListStarts(slice, view)
  let openStartIndex = 0
  const lines: string[] = []

  const serializeBlock = (node: ProseMirrorNode, depth: number, atStartEdge: boolean) => {
    const name = node.type.name
    if (name === 'bulletList' || name === 'orderedList' || name === 'taskList') {
      let order = Number(node.attrs?.start)
      order = Number.isInteger(order) && order >= 1 ? order : 1
      if (name === 'orderedList' && atStartEdge && openStartIndex < openStarts.length) {
        order = openStarts[openStartIndex]
        openStartIndex += 1
      }
      const indent = '  '.repeat(depth)
      for (let i = 0; i < node.childCount; i += 1) {
        const item = node.child(i)
        const prefix = name === 'orderedList'
          ? `${order + i}. `
          : name === 'taskList'
            ? (item.attrs?.checked ? '- [x] ' : '- [ ] ')
            : '- '
        const continuation = ' '.repeat(indent.length + prefix.length)
        let usedPrefix = false
        for (let j = 0; j < item.childCount; j += 1) {
          const child = item.child(j)
          const childEdge = atStartEdge && i === 0 && j === 0
          if (LIST_NAMES.has(child.type.name)) {
            serializeBlock(child, depth + 1, childEdge)
          } else {
            const subLines: string[] = []
            serializeInto(child, subLines)
            for (const subLine of subLines) {
              if (!usedPrefix) {
                lines.push(indent + prefix + subLine)
                usedPrefix = true
              } else {
                lines.push(continuation + subLine)
              }
            }
          }
        }
      }
      return
    }
    if (name === 'table') {
      node.forEach((row) => {
        const cells: string[] = []
        row.forEach((cell) => {
          const cellLines: string[] = []
          cell.forEach((child) => serializeInto(child, cellLines))
          cells.push(cellLines.join(' ').trim())
        })
        lines.push(cells.join('\t'))
      })
      return
    }
    if (name === 'horizontalRule') {
      lines.push('---')
      return
    }
    if (name === 'mathBlock') {
      if (node.attrs?.latex) lines.push(String(node.attrs.latex))
      return
    }
    if (node.isTextblock) {
      lines.push(node.textBetween(0, node.content.size, '\n', leafNodeText))
      return
    }
    if (node.isAtom) {
      const text = leafNodeText(node)
      if (text) lines.push(text)
      return
    }
    for (let i = 0; i < node.childCount; i += 1) {
      serializeBlock(node.child(i), depth, atStartEdge && i === 0)
    }
  }

  const serializeInto = (node: ProseMirrorNode, target: string[]) => {
    const before = lines.length
    serializeBlock(node, 0, false)
    target.push(...lines.splice(before))
  }

  for (let i = 0; i < slice.content.childCount; i += 1) {
    serializeBlock(slice.content.child(i), 0, i === 0)
  }
  return lines.join('\n')
}

export function countWords(text: string): { count: number; minutes: number } {
  const han = (text.match(/\p{Script=Han}/gu) ?? []).length
  const words = (text.replace(/\p{Script=Han}/gu, ' ').match(/[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*/gu) ?? []).length
  const total = han + words
  const minutes = total > 0 ? Math.max(1, Math.ceil(han / 420 + words / 230)) : 0
  return { count: total, minutes }
}

const VALID_TABLE_ALIGNS = new Set(['left', 'center', 'right', 'justify'])

function extractCellAlign(cell: Element): string {
  const direct = (cell.getAttribute('data-align') || cell.getAttribute('align') || '').trim().toLowerCase()
  if (VALID_TABLE_ALIGNS.has(direct)) return direct
  const style = cell.getAttribute('style') || ''
  const match = style.match(/(?:^|;)\s*text-align\s*:\s*(left|center|right|justify)\b/i)
  if (match) return match[1].toLowerCase()
  const child = cell.firstElementChild
  if (child) {
    const childAlign = (child.getAttribute('data-align') || child.getAttribute('align') || '').trim().toLowerCase()
    if (VALID_TABLE_ALIGNS.has(childAlign)) return childAlign
    const childStyle = child.getAttribute('style') || ''
    const childMatch = childStyle.match(/(?:^|;)\s*text-align\s*:\s*(left|center|right|justify)\b/i)
    if (childMatch) return childMatch[1].toLowerCase()
  }
  return ''
}

/**
 * Strip noisy inline widths/styles/colgroups from pasted HTML tables while
 * preserving spans, alignments, and promoting a header row when none exists.
 */
export function normalizePastedTableHTML(html: string, doc: Document | null = typeof document !== 'undefined' ? document : null): string {
  if (!html || !/<table\b/i.test(html) || !doc) return html
  const sanitized = DOMPurify.sanitize(html, {
    USE_PROFILES: { html: true },
    ADD_ATTR: ['data-pm-slice', 'data-align', 'colspan', 'rowspan'],
  })
  const root = doc.createElement('div')
  root.innerHTML = sanitized
  const tables = Array.from(root.querySelectorAll('table'))
  if (!tables.length) return sanitized
  for (const table of tables) {
    for (const col of Array.from(table.querySelectorAll('colgroup, col'))) col.remove()
    for (const attr of ['style', 'width', 'height', 'class', 'border', 'cellpadding', 'cellspacing', 'bgcolor']) {
      table.removeAttribute(attr)
    }
    const rows = Array.from(table.querySelectorAll('tr'))
    const hasHeader = Boolean(table.querySelector('th'))
    const promoteFirstRow = !hasHeader && rows.length >= 2
    rows.forEach((row, rowIndex) => {
      for (const attr of ['style', 'height', 'class', 'bgcolor', 'valign']) row.removeAttribute(attr)
      const cells = Array.from(row.children).filter((el) => el.tagName === 'TD' || el.tagName === 'TH')
      for (const cell of cells) {
        const align = extractCellAlign(cell)
        const target = promoteFirstRow && rowIndex === 0 && cell.tagName === 'TD'
          ? doc.createElement('th')
          : cell
        if (target !== cell) {
          for (const keep of ['colspan', 'rowspan']) {
            const val = cell.getAttribute(keep)
            if (val && Number(val) > 1) target.setAttribute(keep, val)
          }
          while (cell.firstChild) target.append(cell.firstChild)
          cell.replaceWith(target)
        } else {
          for (const attr of ['style', 'width', 'height', 'class', 'bgcolor', 'valign', 'align', 'nowrap']) {
            target.removeAttribute(attr)
          }
        }
        if (align) target.setAttribute('data-align', align)
      }
    })
  }
  return root.innerHTML
}
