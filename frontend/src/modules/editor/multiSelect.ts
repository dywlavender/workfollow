import { Fragment, type Node as ProseMirrorNode } from '@tiptap/pm/model'
import { Plugin, PluginKey, Selection, type EditorState, type Transaction } from '@tiptap/pm/state'
import { Decoration, DecorationSet, type EditorView } from '@tiptap/pm/view'

export interface SelectedBlock {
  node: ProseMirrorNode
  pos: number
}

interface MultiBlockState {
  blocks: SelectedBlock[]
  decorations: DecorationSet
}

const multiBlockKey = new PluginKey<MultiBlockState>('workFollowMultiSelect')
const emptyMulti: MultiBlockState = { blocks: [], decorations: DecorationSet.empty }

function topLevelBlocks(doc: ProseMirrorNode): SelectedBlock[] {
  const blocks: SelectedBlock[] = []
  doc.forEach((node, pos) => blocks.push({ node, pos }))
  return blocks
}

export function selectedBlocks(state: EditorState): SelectedBlock[] {
  return multiBlockKey.getState(state)?.blocks ?? []
}

export const multiBlockPlugin = new Plugin<MultiBlockState>({
  key: multiBlockKey,
  state: {
    init: () => emptyMulti,
    apply(tr, prev) {
      const positions = tr.getMeta(multiBlockKey) as Set<number> | undefined
      if (!positions) return tr.docChanged ? emptyMulti : prev
      if (!positions.size) return emptyMulti
      const blocks = topLevelBlocks(tr.doc).filter((b) => positions.has(b.pos))
      return {
        blocks,
        decorations: DecorationSet.create(
          tr.doc,
          blocks.map(({ node, pos }) => Decoration.node(pos, pos + node.nodeSize, { class: 'wf-multi-selected' })),
        ),
      }
    },
  },
  props: {
    decorations: (state) => multiBlockKey.getState(state)?.decorations ?? DecorationSet.empty,
  },
})

export function selectBlocks(view: EditorView, positions: Set<number>): boolean {
  const current = selectedBlocks(view.state)
  if (current.length === positions.size && current.every((b) => positions.has(b.pos))) return false
  view.dispatch(view.state.tr.setMeta(multiBlockKey, positions).setMeta('addToHistory', false))
  return true
}

export function toggleBlockSelection(view: EditorView, pos: number): boolean {
  const next = new Set(selectedBlocks(view.state).map((b) => b.pos))
  if (next.has(pos)) next.delete(pos)
  else next.add(pos)
  return selectBlocks(view, next)
}

function deleteSelectedBlocks(tr: Transaction, blocks: SelectedBlock[]): Transaction {
  for (const { node, pos } of [...blocks].reverse()) {
    tr.delete(pos, pos + node.nodeSize)
  }
  return tr
}

export function applyBlockBatch(
  view: EditorView,
  action: 'background' | 'delete' | 'toggle' | 'callout' | 'blockquote',
  value?: string | null,
): boolean {
  const { state } = view
  const blocks = selectedBlocks(state)
  if (!view.editable || !blocks.length) return false
  const tr = state.tr

  if (action === 'background') {
    for (const { node, pos } of blocks) {
      if (Object.prototype.hasOwnProperty.call(node.attrs, 'bg') && node.attrs.bg !== value) {
        tr.setNodeMarkup(pos, undefined, { ...node.attrs, bg: value ?? null })
      }
    }
    if (!tr.docChanged) return false
    view.dispatch(tr.setMeta('uiEvent', 'overlay'))
    view.focus()
    return true
  }

  if (action === 'delete') {
    deleteSelectedBlocks(tr, blocks)
    if (tr.doc.childCount === 0) {
      tr.insert(0, state.schema.nodes.paragraph.create())
    }
    if (!tr.docChanged) return false
    view.dispatch(tr.setMeta('uiEvent', 'overlay'))
    view.focus()
    return true
  }

  const wrapperType = state.schema.nodes[action]
  if (!wrapperType) return false
  const wrapper = wrapperType.create(null, blocks.map((b) => b.node))
  deleteSelectedBlocks(tr, blocks.slice(1))
  const first = blocks[0]
  tr.replaceWith(first.pos, first.pos + first.node.nodeSize, wrapper)
  tr.setSelection(Selection.near(tr.doc.resolve(first.pos), 1))
  if (!tr.docChanged) return false
  view.dispatch(tr.setMeta('uiEvent', 'overlay'))
  view.focus()
  return true
}

export function moveSelectedBlocks(view: EditorView, dropPos: number, draggedDoc: ProseMirrorNode): boolean {
  const { state } = view
  if (state.doc !== draggedDoc) return false
  const blocks = selectedBlocks(state)
  if (!blocks.length) return false
  const positions = new Set(blocks.map((b) => b.pos))
  const original = topLevelBlocks(state.doc)
  const remaining = original.filter((b) => !positions.has(b.pos))
  const beforeCount = remaining.filter((b) => b.pos < dropPos).length
  const next = [...remaining.slice(0, beforeCount), ...blocks, ...remaining.slice(beforeCount)]
  let from = 0
  let to = original.length
  while (from < to && original[from].pos === next[from].pos) from += 1
  if (from === to) return false
  while (to > from && original[to - 1].pos === next[to - 1].pos) to -= 1
  const start = original[from].pos
  const end = original[to]?.pos ?? state.doc.content.size
  const tr = state.tr.replaceWith(start, end, Fragment.fromArray(next.slice(from, to).map((b) => b.node)))
  if (!tr.docChanged) return false
  view.dispatch(tr.setMeta('uiEvent', 'overlay'))
  view.focus()
  return true
}

export function attachBlockMarquee(options: {
  scroller: HTMLElement
  getView: () => EditorView | null
  isBusy?: () => boolean
  onChange: () => void
}): () => void {
  const { scroller, getView, isBusy = () => false, onChange } = options
  const marquee = document.createElement('div')
  marquee.className = 'wf-block-marquee'
  marquee.hidden = true
  document.body.append(marquee)

  let drag: {
    id: number
    view: EditorView
    originY: number
    startX: number
    curY: number
    curX: number
    moved: boolean
    blocks: Array<{ pos: number; top: number; bottom: number }>
  } | undefined
  let rafId = 0

  const update = () => {
    if (!drag || !drag.moved) return
    const { top, bottom, left, right } = scroller.getBoundingClientRect()
    const direction = drag.curY < top + 24 ? -1 : drag.curY > bottom - 24 ? 1 : 0
    if (direction) scroller.scrollTop += 12 * direction
    const scroll = scroller.scrollTop
    const y = Math.max(top, Math.min(bottom, drag.curY))
    const originViewport = drag.originY - scroll + top
    const start = Math.min(drag.originY, y - top + scroll)
    const end = Math.max(drag.originY, y - top + scroll)
    const positions = new Set(
      drag.blocks.filter((b) => b.bottom > start && b.top < end).map((b) => b.pos),
    )
    if (selectBlocks(drag.view, positions)) onChange()

    const x = Math.max(left, Math.min(right, Math.min(drag.startX, drag.curX)))
    marquee.hidden = false
    marquee.style.left = `${x}px`
    marquee.style.top = `${Math.max(top, Math.min(originViewport, y))}px`
    marquee.style.width = `${Math.min(right - x, Math.max(8, Math.abs(drag.startX - drag.curX)))}px`
    marquee.style.height = `${Math.max(1, Math.min(bottom, Math.max(originViewport, y)) - Math.max(top, Math.min(originViewport, y)))}px`

    if (direction) rafId = requestAnimationFrame(update)
  }

  const onPointerDown = (event: PointerEvent) => {
    const view = getView()
    if (
      event.button !== 0
      || !view?.editable
      || isBusy()
      || (event.target as HTMLElement | null)?.closest('a,button,input,textarea,[contenteditable="true"]')
    ) return
    const editorRect = view.dom.getBoundingClientRect()
    const scrollRect = scroller.getBoundingClientRect()
    if (event.clientX >= editorRect.left || event.clientX < scrollRect.left) return
    event.preventDefault()
    const offset = scroller.scrollTop - scrollRect.top
    const blocks = topLevelBlocks(view.state.doc).flatMap(({ pos }) => {
      const dom = view.nodeDOM(pos) as HTMLElement | null
      const bounds = dom?.getBoundingClientRect()
      return bounds?.height ? [{ pos, top: bounds.top + offset, bottom: bounds.bottom + offset }] : []
    })
    drag = {
      id: event.pointerId,
      view,
      originY: event.clientY + offset,
      startX: event.clientX,
      curY: event.clientY,
      curX: event.clientX,
      moved: false,
      blocks,
    }
    scroller.setPointerCapture(event.pointerId)
  }

  const onPointerMove = (event: PointerEvent) => {
    if (!drag || drag.id !== event.pointerId) return
    drag.curY = event.clientY
    drag.curX = event.clientX
    const scrollRect = scroller.getBoundingClientRect()
    drag.moved ||= Math.abs(drag.originY - (drag.curY - scrollRect.top + scroller.scrollTop)) > 3
    cancelAnimationFrame(rafId)
    if (drag.moved) rafId = requestAnimationFrame(update)
  }

  const onFinish = (event: PointerEvent) => {
    if (!drag || drag.id !== event.pointerId) return
    if (event.type === 'pointerup' && drag.moved) {
      drag.curY = event.clientY
      drag.curX = event.clientX
      cancelAnimationFrame(rafId)
      update()
    }
    if (drag.moved && selectedBlocks(drag.view.state).length) drag.view.focus()
    drag = undefined
    cancelAnimationFrame(rafId)
    marquee.hidden = true
  }

  scroller.addEventListener('pointerdown', onPointerDown, true)
  scroller.addEventListener('pointermove', onPointerMove)
  scroller.addEventListener('pointerup', onFinish)
  scroller.addEventListener('pointercancel', onFinish)
  scroller.addEventListener('lostpointercapture', onFinish)

  return () => {
    cancelAnimationFrame(rafId)
    marquee.remove()
    scroller.removeEventListener('pointerdown', onPointerDown, true)
    scroller.removeEventListener('pointermove', onPointerMove)
    scroller.removeEventListener('pointerup', onFinish)
    scroller.removeEventListener('pointercancel', onFinish)
    scroller.removeEventListener('lostpointercapture', onFinish)
  }
}
