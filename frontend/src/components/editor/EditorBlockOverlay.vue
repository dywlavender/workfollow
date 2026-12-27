<script setup lang="ts">
import type { Editor as CoreEditor } from '@tiptap/core'
import { Fragment, Slice, type Node as ProseMirrorNode } from '@tiptap/pm/model'
import { NodeSelection, TextSelection } from '@tiptap/pm/state'
import {
  IconBookmark,
  IconCalendar,
  IconCheck,
  IconChevronRight,
  IconClearFormatting,
  IconColorSwatch,
  IconCopy,
  IconFileText,
  IconFolder,
  IconGripVertical,
  IconHash,
  IconHighlight,
  IconLink,
  IconListCheck,
  IconMarkdown,
  IconNote,
  IconQuote,
  IconRefresh,
  IconTrash,
} from '@tabler/icons-vue'
import { nextTick, onBeforeUnmount, ref, watch } from 'vue'

import EditorColorPalette from '@/components/editor/EditorColorPalette.vue'
import { isEditorTone, type ColorChoice, type EditorToneId } from '@/modules/editor/colors'
import {
  canConvertBlock,
  clearBlockFormatting,
  convertBlock,
  currentBlock,
  pasteMatchingStyle,
  reorderBlock,
  serializeClipboardText,
  type BlockRef,
} from '@/modules/editor/editing'
import {
  applyBlockBatch,
  attachBlockMarquee,
  moveSelectedBlocks,
  selectBlocks,
  selectedBlocks,
} from '@/modules/editor/multiSelect'
import { placeFloatingPanel, type AnchorRect } from '@/modules/editor/popoverPosition'
import {
  formatLocalIsoDate,
  normalizeTagName,
  parseLocalIsoDate,
  quickDateChoices,
} from '@/modules/editor/richBlocks'
import {
  fetchBookmarkPreview,
  fetchNotePreview,
  fetchSearch,
  fetchTaskBriefs,
  fetchTodos,
  type NoteLinkPreview,
} from '@/services/api'

const props = withDefaults(defineProps<{
  editor: CoreEditor | null
  scrollContainer?: HTMLElement | null
  noteId?: string | null
  allowCreateTask?: boolean
  availableTags?: string[]
}>(), {
  scrollContainer: null,
  noteId: null,
  allowCreateTask: false,
  availableTags: () => [],
})

const emit = defineEmits<{
  openNote: [noteId: string, blockId?: string | null, kind?: 'note' | 'knowledge']
  openTask: [taskId: string]
  openLink: [anchor?: AnchorRect]
  createTaskFromSelection: []
  feedback: [message: string]
}>()

const CONVERT_OPTIONS = [
  { value: 'paragraph', label: '正文' },
  { value: 'h1', label: '一级标题' },
  { value: 'h2', label: '二级标题' },
  { value: 'h3', label: '三级标题' },
  { value: 'bulletList', label: '无序列表' },
  { value: 'orderedList', label: '有序列表' },
  { value: 'taskList', label: '检查清单' },
  { value: 'blockquote', label: '引用' },
  { value: 'codeBlock', label: '代码块' },
  { value: 'callout', label: '提示卡片' },
  { value: 'toggle', label: '折叠块' },
]

// Drag indicator
const dropIndicatorStyle = ref<Record<string, string> | null>(null)
let dragPosition: number | null = null
let dropPosition: number | null = null
let dragDoc: ProseMirrorNode | null = null

// Multi-select batch toolbar
const batchCount = ref(0)
const batchStyle = ref<Record<string, string> | null>(null)
const batchSubmenu = ref<'color' | 'wrap' | null>(null)
const batchPanelRef = ref<HTMLElement | null>(null)

// Right-click context menu
const contextOpen = ref(false)
const contextMode = ref<'selection' | 'block'>('block')
const contextRef = ref<HTMLElement | null>(null)
const contextSubmenu = ref<'convert' | 'color' | 'highlight' | null>(null)
const contextBlock = ref<(BlockRef & { element: HTMLElement }) | null>(null)
let contextAnchor: AnchorRect = { left: 0, top: 0, bottom: 0 }

// Inline trigger autocomplete ([[, @, #)
type TriggerKind = 'wiki' | 'date' | 'tag'
interface TriggerItem {
  id: string
  kind: 'note' | 'task' | 'knowledge' | 'date' | 'tag'
  title: string
  subtitle?: string
  date?: string
  tagName?: string
  isNew?: boolean
}
const triggerOpen = ref(false)
const triggerKind = ref<TriggerKind>('wiki')
const triggerItems = ref<TriggerItem[]>([])
const triggerIndex = ref(0)
const triggerPanelRef = ref<HTMLElement | null>(null)
const customDateInput = ref(formatLocalIsoDate())
let triggerRange: { from: number; to: number; key: string } | null = null
let triggerDismissedKey: string | null = null
let triggerSearchTimer: number | undefined
let triggerRequestId = 0

// Bookmark paste offer
const bookmarkOffer = ref<{ pos: number; raw: string; blockId: string | null } | null>(null)
const bookmarkBarRef = ref<HTMLElement | null>(null)
let bookmarkOfferTimer: number | undefined

// Hover link preview card
const previewCard = ref<NoteLinkPreview | null>(null)
const previewCardRef = ref<HTMLElement | null>(null)
let previewShowTimer: number | undefined
let previewHideTimer: number | undefined
let previewActiveEl: HTMLElement | null = null
let previewReqId = 0

let cleanupMarquee: (() => void) | null = null
let rafReposition = 0

function topLevelBlockDom(target: EventTarget | null): HTMLElement | null {
  const ed = props.editor
  if (!ed || ed.isDestroyed || !(target instanceof HTMLElement)) return null
  if (!ed.view.dom.contains(target)) return null
  let el: HTMLElement | null = target
  while (el?.parentElement && el.parentElement !== ed.view.dom) el = el.parentElement
  return el && el.parentElement === ed.view.dom ? el : null
}

function blockAtElement(target: EventTarget | null): (BlockRef & { element: HTMLElement }) | null {
  const ed = props.editor
  if (!ed || ed.isDestroyed) return null
  const el = topLevelBlockDom(target)
  if (!el) return null
  try {
    const pos = ed.view.posAtDOM(el, 0, -1)
    const $pos = ed.state.doc.resolve(pos)
    const start = $pos.depth ? $pos.before(1) : pos
    const node = ed.state.doc.nodeAt(start)
    if (node && ed.view.nodeDOM(start) === el) return { pos: start, node, element: el }
  } catch {
    return null
  }
  return null
}

function duplicateBlock(block: BlockRef) {
  const ed = props.editor
  if (!ed || !ed.isEditable) return
  const clone = JSON.parse(JSON.stringify(block.node.toJSON()), (k, v) => (k === 'blockId' ? undefined : v))
  ed.chain().focus().insertContentAt(block.pos + block.node.nodeSize, clone).run()
}

function duplicateCurrentBlock(): boolean {
  const ed = props.editor
  if (!ed || !ed.isEditable) return false
  const target = currentBlock(ed.view)
  if (!target) return false
  duplicateBlock(target)
  return true
}

function deleteBlock(block: BlockRef) {
  const ed = props.editor
  if (!ed || !ed.isEditable) return
  ed.chain().focus().deleteRange({ from: block.pos, to: block.pos + block.node.nodeSize }).run()
}

function copyBlockLink(block: BlockRef) {
  const blockId = typeof block.node.attrs.blockId === 'string' ? block.node.attrs.blockId : ''
  if (!props.noteId) return
  const url = new URL(window.location.href)
  url.pathname = '/notes'
  url.searchParams.set('note', props.noteId)
  if (blockId) url.searchParams.set('block', blockId)
  void navigator.clipboard.writeText(url.toString()).then(() => {
    emit('feedback', '已复制块链接')
  }).catch(() => undefined)
}

async function copyBlocksAsMarkdown(nodes?: ProseMirrorNode[]) {
  const ed = props.editor
  if (!ed) return
  const { doc, selection } = ed.state
  const content = nodes
    ? Fragment.fromArray(nodes)
    : selection.empty
      ? doc.content
      : selection.content().content
  const { documentToMarkdown } = await import('@/modules/editor/markdownCodec')
  const md = documentToMarkdown(doc.copy(content), { sourceMode: false })
  void navigator.clipboard.writeText(md).then(() => {
    emit('feedback', '已复制为 Markdown')
  }).catch(() => undefined)
}

async function pastePlainFromClipboard() {
  const ed = props.editor
  if (!ed || !ed.isEditable) return
  try {
    const text = await navigator.clipboard.readText()
    if (text) pasteMatchingStyle(ed.view, text)
  } catch {
    emit('feedback', '浏览器限制了剪贴板读取，请使用 Shift+⌘/Ctrl+V')
  }
}

function convertMenuBlock(format: string) {
  const ed = props.editor
  const target = contextBlock.value
  if (!ed || !target) return
  convertBlock(ed.view, target, format)
  contextOpen.value = false
  contextSubmenu.value = null
}

function setMenuBlockBg(choice: ColorChoice | null) {
  const ed = props.editor
  const target = contextBlock.value
  if (!ed || !target) return
  const current = ed.state.doc.nodeAt(target.pos)
  if (current && Object.prototype.hasOwnProperty.call(current.attrs, 'bg')) {
    ed.view.dispatch(
      ed.state.tr
        .setNodeMarkup(target.pos, undefined, { ...current.attrs, bg: choice?.tone ?? null })
        .setMeta('uiEvent', 'overlay'),
    )
  }
  contextOpen.value = false
  contextSubmenu.value = null
}

function applySelectionHighlight(choice: ColorChoice | null) {
  const ed = props.editor
  if (!ed || !ed.isEditable) return
  const chain = ed.chain().focus()
  if (!choice) chain.unsetHighlight().run()
  else if (choice.tone) chain.setHighlight({ color: null as any, tone: choice.tone } as any).run()
  else if (choice.hex) chain.setHighlight({ color: choice.hex, tone: null } as any).run()
  contextOpen.value = false
  contextSubmenu.value = null
}

/* ---------- Drag & Drop Block Reordering ---------- */
function startBlockDrag(event: DragEvent, block: BlockRef & { element: HTMLElement }) {
  const ed = props.editor
  if (!ed || !block || !event.dataTransfer) return
  const blocks = selectedBlocks(ed.state)
  const isGroup = blocks.some((b) => b.pos === block.pos)
  if (isGroup) {
    dragDoc = ed.state.doc
    const slice = new Slice(Fragment.fromArray(blocks.map((b) => b.node)), 0, 0)
    const { dom, text } = ed.view.serializeForClipboard(slice)
    event.dataTransfer.setData('text/html', dom.innerHTML)
    event.dataTransfer.setData('text/plain', text)
    event.dataTransfer.effectAllowed = 'move'
  } else {
    selectBlocks(ed.view, new Set())
    const sel = NodeSelection.create(ed.state.doc, block.pos)
    ed.view.dispatch(ed.state.tr.setSelection(sel))
    const { slice, dom, text } = ed.view.serializeForClipboard(sel.content())
    event.dataTransfer.setData('text/html', dom.innerHTML)
    event.dataTransfer.setData('text/plain', text)
    event.dataTransfer.effectAllowed = 'move'
    ;(ed.view as any).dragging = { slice, move: true, node: sel }
  }
  event.dataTransfer.setDragImage(block.element, 20, 14)
  dragPosition = block.pos
}

function endBlockDrag() {
  dragPosition = null
  dropPosition = null
  dragDoc = null
  dropIndicatorStyle.value = null
  const ed = props.editor
  if (ed) window.setTimeout(() => { (ed.view as any).dragging = null }, 0)
}

function onContainerDragOver(event: DragEvent) {
  const ed = props.editor
  if (dragPosition === null || !ed || !ed.isEditable) return
  const bounds = ed.view.dom.getBoundingClientRect()
  const clampedX = Math.max(bounds.left + 1, Math.min(bounds.right - 1, event.clientX))
  let targetBlock = blockAtElement(event.target)
  if (!targetBlock) {
    const coords = ed.view.posAtCoords({ left: clampedX, top: event.clientY })
    if (coords) {
      const resolved = ed.state.doc.resolve(coords.pos)
      const topPos = resolved.depth ? resolved.before(1) : coords.pos
      const dom = ed.view.nodeDOM(topPos) as HTMLElement | null
      if (dom) targetBlock = blockAtElement(dom)
    } else if (event.clientY >= bounds.bottom) {
      targetBlock = blockAtElement(ed.view.dom.lastElementChild)
    }
  }
  if (!targetBlock) {
    dropIndicatorStyle.value = null
    dropPosition = null
    return
  }
  event.preventDefault()
  const rect = targetBlock.element.getBoundingClientRect()
  const above = event.clientY < (rect.top + rect.bottom) / 2
  dropPosition = above ? targetBlock.pos : targetBlock.pos + targetBlock.node.nodeSize
  const draggingNode = ed.state.doc.nodeAt(dragPosition)
  const isNoOp = !dragDoc && (dropPosition === dragPosition || dropPosition === dragPosition + (draggingNode?.nodeSize ?? 0))
  dropIndicatorStyle.value = isNoOp
    ? null
    : {
        left: `${Math.round(rect.left)}px`,
        width: `${Math.round(rect.width)}px`,
        top: `${Math.round(above ? rect.top - 2 : rect.bottom + 2)}px`,
      }
}

function onContainerDrop(event: DragEvent) {
  const ed = props.editor
  if (dragPosition === null || dropPosition === null || !ed) {
    endBlockDrag()
    return
  }
  event.preventDefault()
  event.stopPropagation()
  if (dragDoc) moveSelectedBlocks(ed.view, dropPosition, dragDoc)
  else reorderBlock(ed.view, dragPosition, dropPosition)
  endBlockDrag()
  syncBatchToolbar()
}

/* ---------- Multi-block Batch Toolbar ---------- */
function syncBatchToolbar() {
  const ed = props.editor
  if (!ed || ed.isDestroyed || !ed.isEditable) {
    batchCount.value = 0
    batchStyle.value = null
    return
  }
  const blocks = selectedBlocks(ed.state)
  batchCount.value = blocks.length
  if (!blocks.length) {
    batchStyle.value = null
    batchSubmenu.value = null
    return
  }
  const firstDom = ed.view.nodeDOM(blocks[0].pos) as HTMLElement | null
  if (!firstDom) {
    batchStyle.value = null
    return
  }
  const rect = firstDom.getBoundingClientRect()
  batchStyle.value = {
    left: `${Math.max(12, Math.min(window.innerWidth - 260, Math.round(rect.left)))}px`,
    top: `${Math.max(48, Math.round(rect.top - 42))}px`,
  }
}

function runBatchAction(action: 'background' | 'delete' | 'toggle' | 'callout' | 'blockquote', value?: string | null) {
  const ed = props.editor
  if (!ed) return
  applyBlockBatch(ed.view, action, value)
  batchSubmenu.value = null
  syncBatchToolbar()
}

function startBatchDrag(event: DragEvent) {
  const ed = props.editor
  if (!ed) return
  const first = selectedBlocks(ed.state)[0]
  if (!first) return
  const el = ed.view.nodeDOM(first.pos) as HTMLElement | null
  if (el) startBlockDrag(event, { ...first, element: el })
}

/* ---------- Custom Context Menu ---------- */
async function showContextMenu(event: MouseEvent): Promise<boolean> {
  const ed = props.editor
  contextOpen.value = false
  contextSubmenu.value = null
  if (!ed || !ed.isEditable || event.altKey || !ed.view.dom.contains(event.target as Node)) return false

  contextAnchor = { left: event.clientX, top: event.clientY, bottom: event.clientY }
  const sel = ed.state.selection
  if (sel instanceof TextSelection && !sel.empty) {
    contextMode.value = 'selection'
    contextBlock.value = null
  } else {
    const block = blockAtElement(event.target)
    if (!block) return false
    contextMode.value = 'block'
    contextBlock.value = block
  }
  event.preventDefault()
  closeTrigger()
  contextOpen.value = true
  await nextTick()
  if (contextRef.value) placeFloatingPanel(contextRef.value, contextAnchor)
  return true
}

function copyCurrentSelectionText() {
  const ed = props.editor
  if (!ed) return
  const { selection } = ed.state
  const text = serializeClipboardText(selection.content(), ed.view)
  if (text) void navigator.clipboard.writeText(text).catch(() => undefined)
  contextOpen.value = false
}

/* ---------- Inline Autocomplete ([[, @, #) ---------- */
function closeTrigger(remember = false) {
  if (remember && triggerRange) triggerDismissedKey = triggerRange.key
  window.clearTimeout(triggerSearchTimer)
  triggerOpen.value = false
  triggerItems.value = []
  triggerRange = null
}

async function detectInlineTrigger() {
  const ed = props.editor
  if (!ed || ed.isDestroyed || !ed.isEditable || !ed.view.hasFocus()) {
    closeTrigger()
    return
  }
  const { selection } = ed.state
  const { $from } = selection
  if (!selection.empty || !$from.parent.isTextblock || $from.parent.type.spec.code) {
    closeTrigger()
    return
  }
  const prefix = $from.parent.textBetween(0, $from.parentOffset, '', '\ufffc')
  const wikiMatch = prefix.match(/(?:\[\[|【【)([^\[\]【】\n]{0,48})$/u)
  const dateMatch = !wikiMatch ? prefix.match(/(?:^|\s)(@[\p{Script=Han}\d-]{0,10})$/u) : null
  const tagMatch = !wikiMatch && !dateMatch ? prefix.match(/(?:^|\s)(#[\p{L}\p{M}\p{N}_/-]{1,30})$/u) : null

  const token = wikiMatch?.[0] ?? dateMatch?.[1] ?? tagMatch?.[1]
  if (!token) {
    triggerDismissedKey = null
    closeTrigger()
    return
  }

  const from = selection.from - token.length
  if (!wikiMatch && (ed.state.doc.rangeHasMark(from, selection.from, ed.schema.marks.link)
    || ed.state.doc.rangeHasMark(from, selection.from, ed.schema.marks.code))) {
    closeTrigger()
    return
  }

  const key = `${selection.from}:${token}`
  if (triggerDismissedKey === key) return
  if (triggerRange?.key === key && triggerOpen.value) return

  triggerRange = { from, to: selection.from, key }

  if (dateMatch) {
    const q = dateMatch[1].slice(1).trim()
    const matches = quickDateChoices().filter((c) => !q || c.title.includes(q) || c.date.includes(q))
    triggerKind.value = 'date'
    triggerItems.value = matches.map((c) => ({ id: c.date, kind: 'date', title: c.title, subtitle: c.date, date: c.date }))
    triggerIndex.value = 0
    customDateInput.value = matches[0]?.date ?? formatLocalIsoDate()
    triggerOpen.value = true
    await nextTick()
    if (triggerPanelRef.value) placeFloatingPanel(triggerPanelRef.value, ed.view.coordsAtPos(selection.from))
    return
  }

  if (tagMatch) {
    const q = normalizeTagName(tagMatch[1].slice(1))
    if (!q) { closeTrigger(); return }
    const existing = props.availableTags
      .filter((t) => t.toLowerCase().includes(q.toLowerCase()))
      .slice(0, 6)
      .map<TriggerItem>((t) => ({ id: t, kind: 'tag', title: `#${t}`, tagName: t }))
    if (!existing.some((t) => t.tagName?.toLowerCase() === q.toLowerCase())) {
      existing.push({ id: `new:${q}`, kind: 'tag', title: `#${q}`, subtitle: '新建标签', tagName: q, isNew: true })
    }
    triggerKind.value = 'tag'
    triggerItems.value = existing
    triggerIndex.value = 0
    triggerOpen.value = true
    await nextTick()
    if (triggerPanelRef.value) placeFloatingPanel(triggerPanelRef.value, ed.view.coordsAtPos(selection.from))
    return
  }

  // Wiki link search ([[)
  const query = (wikiMatch?.[1] ?? '').trim()
  triggerKind.value = 'wiki'
  window.clearTimeout(triggerSearchTimer)
  const reqId = ++triggerRequestId
  triggerSearchTimer = window.setTimeout(async () => {
    try {
      const [searchResp, todos] = await Promise.all([
        query
          ? fetchSearch({ q: query, scope: 'all', limit: 6 }).catch(() => ({ items: [] }))
          : fetchSearch({ q: '', scope: 'personal', limit: 6 }).catch(() => ({ items: [] })),
        fetchTodos('linkable', query || undefined).catch(() => []),
      ])
      if (reqId !== triggerRequestId || !triggerRange) return
      const noteItems: TriggerItem[] = (searchResp.items ?? [])
        .filter((item) => item.id !== props.noteId)
        .slice(0, 6)
        .map((item) => ({
          id: item.id,
          kind: item.source === 'knowledge' ? 'knowledge' : 'note',
          title: item.title || '未命名笔记',
          subtitle: item.source === 'knowledge' ? '团队知识' : '个人笔记',
        }))
      const taskItems: TriggerItem[] = (todos ?? [])
        .slice(0, 5)
        .map((todo) => ({
          id: todo.id,
          kind: 'task',
          title: todo.title || '未命名待办',
          subtitle: todo.status === 'DONE' ? '待办 · 已完成' : '待办任务',
        }))
      triggerItems.value = [...noteItems, ...taskItems]
      triggerIndex.value = 0
      triggerOpen.value = true
      await nextTick()
      if (triggerPanelRef.value && props.editor) {
        placeFloatingPanel(triggerPanelRef.value, props.editor.view.coordsAtPos(props.editor.state.selection.from))
      }
    } catch {
      // Ignore search failure.
    }
  }, 80)
}

function insertTriggerItem(item: TriggerItem) {
  const ed = props.editor
  if (!ed || !ed.isEditable || !triggerRange) return
  const { from, to } = triggerRange
  closeTrigger()

  if (item.kind === 'date' && item.date && parseLocalIsoDate(item.date)) {
    ed.chain().focus().insertContentAt({ from, to }, { type: 'dateChip', attrs: { date: item.date } }).run()
    return
  }
  if (item.kind === 'tag' && item.tagName) {
    ed.chain().focus().insertContentAt({ from, to }, { type: 'inlineTag', attrs: { name: item.tagName } }).run()
    return
  }
  if (item.kind === 'note' || item.kind === 'task' || item.kind === 'knowledge') {
    const href = item.kind === 'task' ? `/todos?task=${item.id}` : `/notes?note=${item.id}`
    ed.chain().focus().insertContentAt({ from, to }, {
      type: 'wikiLink',
      attrs: { kind: item.kind, targetId: item.id, title: item.title, href },
    }).run()
  }
}

function insertCustomDate() {
  if (!parseLocalIsoDate(customDateInput.value)) return
  insertTriggerItem({ id: customDateInput.value, kind: 'date', title: customDateInput.value, date: customDateInput.value })
}

/* ---------- Standalone URL Bookmark Offer ---------- */
async function offerBookmarkForPaste(rawUrl: string): Promise<boolean> {
  const ed = props.editor
  if (!ed || !ed.isEditable) return false
  const trimmed = rawUrl.trim()
  if (!/^https?:\/\/[^\s]+$/i.test(trimmed)) return false
  const { $from, empty } = ed.state.selection
  if (!empty || $from.parent.type.name !== 'paragraph' || $from.parent.content.size > 0) return false

  const pos = $from.before()
  const blockId = typeof $from.parent.attrs.blockId === 'string' ? $from.parent.attrs.blockId : null
  const { schema } = ed.state
  ed.view.dispatch(ed.state.tr.replaceSelectionWith(schema.text(trimmed, [schema.marks.link.create({ href: trimmed })])))
  bookmarkOffer.value = { pos, raw: trimmed, blockId }
  window.clearTimeout(bookmarkOfferTimer)
  bookmarkOfferTimer = window.setTimeout(() => { bookmarkOffer.value = null }, 7000)

  await nextTick()
  if (bookmarkBarRef.value) {
    try {
      placeFloatingPanel(bookmarkBarRef.value, ed.view.coordsAtPos(pos + 1))
    } catch { /* ignore */ }
  }
  return true
}

function convertOfferToBookmark() {
  const ed = props.editor
  const offer = bookmarkOffer.value
  bookmarkOffer.value = null
  if (!ed || !ed.isEditable || !offer) return
  const node = ed.state.doc.nodeAt(offer.pos)
  if (!node || node.textContent !== offer.raw) return
  const bookmarkNode = ed.schema.nodes.bookmark.create({ href: offer.raw })
  ed.view.dispatch(
    ed.state.tr.replaceWith(offer.pos, offer.pos + node.nodeSize, bookmarkNode).setMeta('uiEvent', 'overlay'),
  )

  // Fetch metadata asynchronously and patch bookmark node.
  void fetchBookmarkPreview(offer.raw).then((meta) => {
    const currentEd = props.editor
    if (!currentEd || currentEd.isDestroyed || !currentEd.isEditable) return
    let foundPos: number | null = null
    currentEd.state.doc.descendants((n, p) => {
      if (foundPos === null && n.type.name === 'bookmark' && n.attrs.href === offer.raw) foundPos = p
    })
    if (foundPos === null) return
    const target = currentEd.state.doc.nodeAt(foundPos)
    if (!target) return
    currentEd.view.dispatch(currentEd.state.tr.setNodeMarkup(foundPos, undefined, {
      ...target.attrs,
      title: meta.title || target.attrs.title,
      description: meta.description || target.attrs.description,
      favicon: meta.favicon || target.attrs.favicon,
    }).setMeta('uiEvent', 'overlay'))
  }).catch(() => undefined)
}

/* ---------- Hover Link Preview Card ---------- */
function closePreviewCard() {
  window.clearTimeout(previewShowTimer)
  window.clearTimeout(previewHideTimer)
  previewActiveEl = null
  previewCard.value = null
}

function scheduleClosePreview() {
  window.clearTimeout(previewHideTimer)
  previewHideTimer = window.setTimeout(closePreviewCard, 180)
}

function keepPreviewOpen() {
  window.clearTimeout(previewHideTimer)
}

function onEditorMouseOver(event: MouseEvent) {
  const target = (event.target as HTMLElement | null)?.closest<HTMLElement>(
    '[data-wiki-link], [data-note-link], [data-task-link], [data-task-reference]',
  )
  if (!target || !props.editor?.view.dom.contains(target)) return
  if (target === previewActiveEl && previewCard.value) {
    keepPreviewOpen()
    return
  }
  window.clearTimeout(previewShowTimer)
  window.clearTimeout(previewHideTimer)
  previewActiveEl = target
  const reqId = ++previewReqId
  previewShowTimer = window.setTimeout(async () => {
    if (previewActiveEl !== target || !target.isConnected) return
    const isTask = target.matches('[data-task-link], [data-task-reference]') || target.dataset.kind === 'task'
    const taskId = target.dataset.taskId || (isTask ? target.dataset.targetId : '')
    const noteId = target.dataset.noteId || (!isTask ? target.dataset.targetId : '')
    try {
      let data: NoteLinkPreview | null = null
      if (isTask && taskId) {
        const briefs = await fetchTaskBriefs([taskId])
        const brief = briefs[0]
        if (brief && brief.accessible) {
          data = {
            kind: 'task',
            id: brief.id,
            title: brief.title || '未命名待办',
            location: '待办任务',
            status: brief.status === 'DONE' ? '已完成' : '进行中',
            completed: brief.status === 'DONE',
            excerpt: brief.dueAt ? `截止：${new Date(brief.dueAt).toLocaleDateString('zh-CN')}` : '',
          }
        }
      } else if (noteId) {
        data = await fetchNotePreview(noteId)
      }
      if (reqId !== previewReqId || previewActiveEl !== target || !target.isConnected || !data) return
      previewCard.value = data
      await nextTick()
      if (previewCardRef.value) placeFloatingPanel(previewCardRef.value, target.getBoundingClientRect())
    } catch {
      // Ignore inaccessible/missing target.
    }
  }, 260)
}

function onEditorMouseOut(event: MouseEvent) {
  const target = (event.target as HTMLElement | null)?.closest<HTMLElement>(
    '[data-wiki-link], [data-note-link], [data-task-link], [data-task-reference]',
  )
  if (!target || target !== previewActiveEl) return
  const related = event.relatedTarget as Node | null
  if (related && (target.contains(related) || previewCardRef.value?.contains(related))) return
  window.clearTimeout(previewShowTimer)
  if (previewCard.value) scheduleClosePreview()
  else previewActiveEl = null
}

function openPreviewTarget() {
  const card = previewCard.value
  if (!card) return
  closePreviewCard()
  if (card.kind === 'task') emit('openTask', card.id)
  else emit('openNote', card.id, null, card.kind === 'knowledge' ? 'knowledge' : 'note')
}

/* ---------- Keyboard Hook for Host Editor ---------- */
function handleKeyDown(event: KeyboardEvent): boolean {
  const ed = props.editor
  if (!ed) return false

  if (triggerOpen.value) {
    if (event.key === 'Escape') {
      event.preventDefault()
      closeTrigger(true)
      return true
    }
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      if (triggerItems.value.length) {
        event.preventDefault()
        triggerIndex.value = (triggerIndex.value + (event.key === 'ArrowDown' ? 1 : -1) + triggerItems.value.length) % triggerItems.value.length
        return true
      }
    }
    if (event.key === 'Enter' && triggerItems.value.length) {
      event.preventDefault()
      insertTriggerItem(triggerItems.value[triggerIndex.value])
      return true
    }
  }

  const blocks = selectedBlocks(ed.state)
  if (blocks.length) {
    if (event.key === 'Escape') {
      event.preventDefault()
      selectBlocks(ed.view, new Set())
      syncBatchToolbar()
      return true
    }
    if (!event.metaKey && !event.ctrlKey && !event.altKey && (event.key === 'Backspace' || event.key === 'Delete')) {
      event.preventDefault()
      runBatchAction('delete')
      return true
    }
    if ((event.metaKey || event.ctrlKey) && !event.altKey && event.key.toLowerCase() === 'c') {
      event.preventDefault()
      copyBlocksAsMarkdown(blocks.map((b) => b.node))
      return true
    }
  }

  if (contextOpen.value && event.key === 'Escape') {
    event.preventDefault()
    contextOpen.value = false
    return true
  }
  return false
}

/* ---------- Global Pointer & Scroll Listeners ---------- */
function onDocPointerDown(event: PointerEvent) {
  const target = event.target as Node | null
  if (contextOpen.value && !contextRef.value?.contains(target)) {
    contextOpen.value = false
    contextSubmenu.value = null
  }
  if (triggerOpen.value && !triggerPanelRef.value?.contains(target)) closeTrigger()
  if (bookmarkOffer.value && !bookmarkBarRef.value?.contains(target)) bookmarkOffer.value = null
  if (previewCard.value && !previewCardRef.value?.contains(target)) closePreviewCard()

  const ed = props.editor
  if (ed && event.button === 0 && !batchPanelRef.value?.contains(target)) {
    if (selectBlocks(ed.view, new Set())) syncBatchToolbar()
  }
}

function onScrollOrResize() {
  cancelAnimationFrame(rafReposition)
  rafReposition = requestAnimationFrame(() => {
    syncBatchToolbar()
    closePreviewCard()
  })
}

watch(() => props.editor, (nextEd, prevEd) => {
  prevEd?.off('update', detectInlineTrigger)
  prevEd?.off('selectionUpdate', detectInlineTrigger)
  prevEd?.off('transaction', syncBatchToolbar)
  if (nextEd && !nextEd.isDestroyed) {
    nextEd.on('update', detectInlineTrigger)
    nextEd.on('selectionUpdate', detectInlineTrigger)
    nextEd.on('transaction', syncBatchToolbar)
  } else {
    contextOpen.value = false
    closeTrigger()
    closePreviewCard()
  }
}, { immediate: true })

watch(() => props.scrollContainer, (nextEl, prevEl) => {
  cleanupMarquee?.()
  cleanupMarquee = null
  prevEl?.removeEventListener('scroll', onScrollOrResize)
  prevEl?.removeEventListener('dragover', onContainerDragOver)
  prevEl?.removeEventListener('drop', onContainerDrop, true)
  prevEl?.removeEventListener('mouseover', onEditorMouseOver)
  prevEl?.removeEventListener('mouseout', onEditorMouseOut)
  if (nextEl) {
    nextEl.addEventListener('scroll', onScrollOrResize, { passive: true })
    nextEl.addEventListener('dragover', onContainerDragOver)
    nextEl.addEventListener('drop', onContainerDrop, true)
    nextEl.addEventListener('mouseover', onEditorMouseOver)
    nextEl.addEventListener('mouseout', onEditorMouseOut)
    cleanupMarquee = attachBlockMarquee({
      scroller: nextEl,
      getView: () => props.editor?.view ?? null,
      onChange: syncBatchToolbar,
    })
  }
}, { immediate: true })

document.addEventListener('pointerdown', onDocPointerDown, true)
window.addEventListener('resize', onScrollOrResize, { passive: true })

onBeforeUnmount(() => {
  cancelAnimationFrame(rafReposition)
  window.clearTimeout(triggerSearchTimer)
  window.clearTimeout(bookmarkOfferTimer)
  closePreviewCard()
  cleanupMarquee?.()
  props.editor?.off('update', detectInlineTrigger)
  props.editor?.off('selectionUpdate', detectInlineTrigger)
  props.editor?.off('transaction', syncBatchToolbar)
  props.scrollContainer?.removeEventListener('scroll', onScrollOrResize)
  props.scrollContainer?.removeEventListener('dragover', onContainerDragOver)
  props.scrollContainer?.removeEventListener('drop', onContainerDrop, true)
  props.scrollContainer?.removeEventListener('mouseover', onEditorMouseOver)
  props.scrollContainer?.removeEventListener('mouseout', onEditorMouseOut)
  document.removeEventListener('pointerdown', onDocPointerDown, true)
  window.removeEventListener('resize', onScrollOrResize)
})

defineExpose({
  handleKeyDown,
  showContextMenu,
  duplicateCurrentBlock,
  offerBookmarkForPaste,
  copyBlocksAsMarkdown,
  closeAll: () => {
    closeTrigger()
    closePreviewCard()
    contextOpen.value = false
    contextSubmenu.value = null
    bookmarkOffer.value = null
  },
})
</script>

<template>
  <Teleport to="body">
    <!-- Drag drop indicator line -->
    <div v-if="dropIndicatorStyle" class="wf-block-drop-indicator" :style="dropIndicatorStyle" aria-hidden="true" />

    <!-- Multi-block batch toolbar -->
    <div
      v-if="batchCount > 0 && batchStyle"
      ref="batchPanelRef"
      class="wf-floating-panel wf-batch-tools"
      :style="batchStyle"
      role="toolbar"
      aria-label="多块批量操作"
      @mousedown.prevent
    >
      <button
        type="button"
        class="wf-batch-btn"
        draggable="true"
        title="拖动所选块"
        @dragstart="startBatchDrag"
        @dragend="endBlockDrag"
      >
        <IconGripVertical :size="14" />
      </button>
      <span class="wf-batch-count">{{ batchCount }} 块</span>
      <span class="wf-floating-sep" aria-hidden="true" />
      <button type="button" class="wf-batch-btn" title="批量设置块背景色" @click="batchSubmenu = batchSubmenu === 'color' ? null : 'color'">
        <IconColorSwatch :size="14" />
      </button>
      <button type="button" class="wf-batch-btn is-labeled" title="收进容器块" @click="batchSubmenu = batchSubmenu === 'wrap' ? null : 'wrap'">
        <IconFolder :size="14" /><span>收进</span>
      </button>
      <button type="button" class="wf-batch-btn" title="复制为 Markdown" @click="editor && copyBlocksAsMarkdown(selectedBlocks(editor.state).map((b) => b.node))">
        <IconCopy :size="14" />
      </button>
      <button type="button" class="wf-batch-btn is-danger" title="删除所选块 (⌫)" @click="runBatchAction('delete')">
        <IconTrash :size="14" />
      </button>

      <div v-if="batchSubmenu === 'color'" class="wf-floating-panel wf-batch-dropdown">
        <EditorColorPalette axis="background" label="批量背景色" @select="runBatchAction('background', $event?.tone ?? null)" />
      </div>
      <div v-if="batchSubmenu === 'wrap'" class="wf-floating-panel wf-batch-dropdown">
        <button type="button" class="wf-floating-menu-item" @click="runBatchAction('toggle')"><IconChevronRight :size="14" /><span>折叠块</span></button>
        <button type="button" class="wf-floating-menu-item" @click="runBatchAction('callout')"><IconNote :size="14" /><span>提示卡片</span></button>
        <button type="button" class="wf-floating-menu-item" @click="runBatchAction('blockquote')"><IconQuote :size="14" /><span>引用</span></button>
      </div>
    </div>

    <!-- Custom right-click context menu -->
    <div
      v-if="contextOpen"
      ref="contextRef"
      class="wf-floating-panel wf-block-menu wf-context-menu"
      role="menu"
      aria-label="编辑操作"
      @mousedown.prevent
    >
      <template v-if="contextMode === 'selection'">
        <button type="button" role="menuitem" class="wf-floating-menu-item" @click="copyCurrentSelectionText">
          <IconCopy :size="14" /><span>复制</span>
        </button>
        <button type="button" role="menuitem" class="wf-floating-menu-item" @click="copyBlocksAsMarkdown(); contextOpen = false">
          <IconMarkdown :size="14" /><span>复制为 Markdown</span>
        </button>
        <button type="button" role="menuitem" class="wf-floating-menu-item" @click="pastePlainFromClipboard(); contextOpen = false">
          <IconFileText :size="14" /><span>粘贴为纯文本</span>
        </button>
        <span class="wf-menu-divider" aria-hidden="true" />
        <button v-if="allowCreateTask" type="button" role="menuitem" class="wf-floating-menu-item" @click="emit('createTaskFromSelection'); contextOpen = false">
          <IconListCheck :size="14" /><span>转为待办</span><kbd class="wf-menu-kbd">⌥⌘T</kbd>
        </button>
        <button type="button" role="menuitem" class="wf-floating-menu-item" @click="contextSubmenu = contextSubmenu === 'highlight' ? null : 'highlight'">
          <IconHighlight :size="14" /><span>高亮</span><IconChevronRight :size="12" class="wf-menu-tail" />
        </button>
        <div v-if="contextSubmenu === 'highlight'" class="wf-inline-submenu-palette">
          <EditorColorPalette axis="highlight" label="高亮" allow-hex recent-actions @select="applySelectionHighlight" />
        </div>
        <button type="button" role="menuitem" class="wf-floating-menu-item" @click="emit('openLink', contextAnchor); contextOpen = false">
          <IconLink :size="14" /><span>添加链接</span>
        </button>
        <button type="button" role="menuitem" class="wf-floating-menu-item" @click="editor && clearBlockFormatting(editor.view); contextOpen = false">
          <IconClearFormatting :size="14" /><span>清除格式</span>
        </button>
      </template>

      <template v-else-if="contextBlock">
        <button type="button" role="menuitem" class="wf-floating-menu-item" @click="copyBlocksAsMarkdown([contextBlock.node]); contextOpen = false">
          <IconMarkdown :size="14" /><span>复制为 Markdown</span>
        </button>
        <button type="button" role="menuitem" class="wf-floating-menu-item" @click="pastePlainFromClipboard(); contextOpen = false">
          <IconFileText :size="14" /><span>粘贴为纯文本</span>
        </button>
        <span class="wf-menu-divider" aria-hidden="true" />
        <button
          v-if="canConvertBlock(contextBlock.node)"
          type="button"
          role="menuitem"
          class="wf-floating-menu-item"
          @click="contextSubmenu = contextSubmenu === 'convert' ? null : 'convert'"
        >
          <IconRefresh :size="14" /><span>转换为</span><IconChevronRight :size="12" class="wf-menu-tail" />
        </button>
        <div v-if="contextSubmenu === 'convert'" class="wf-inline-submenu">
          <button v-for="opt in CONVERT_OPTIONS" :key="opt.value" type="button" class="wf-floating-menu-item" @click="convertMenuBlock(opt.value)">
            <span>{{ opt.label }}</span>
          </button>
        </div>
        <button
          v-if="Object.prototype.hasOwnProperty.call(contextBlock.node.attrs, 'bg')"
          type="button"
          role="menuitem"
          class="wf-floating-menu-item"
          @click="contextSubmenu = contextSubmenu === 'color' ? null : 'color'"
        >
          <IconColorSwatch :size="14" /><span>块背景色</span><IconChevronRight :size="12" class="wf-menu-tail" />
        </button>
        <div v-if="contextSubmenu === 'color'" class="wf-inline-submenu-palette">
          <EditorColorPalette
            axis="background"
            label="块背景色"
            :current-tone="isEditorTone(contextBlock.node.attrs.bg) ? (contextBlock.node.attrs.bg as EditorToneId) : null"
            @select="setMenuBlockBg($event)"
          />
        </div>
        <button v-if="noteId" type="button" role="menuitem" class="wf-floating-menu-item" @click="copyBlockLink(contextBlock); contextOpen = false">
          <IconLink :size="14" /><span>复制块链接</span>
        </button>
        <button type="button" role="menuitem" class="wf-floating-menu-item" @click="duplicateBlock(contextBlock); contextOpen = false">
          <IconCopy :size="14" /><span>复制块</span><kbd class="wf-menu-kbd">⌘D</kbd>
        </button>
        <span class="wf-menu-divider" aria-hidden="true" />
        <button type="button" role="menuitem" class="wf-floating-menu-item is-danger" @click="deleteBlock(contextBlock); contextOpen = false">
          <IconTrash :size="14" /><span>删除块</span><kbd class="wf-menu-kbd">⌫</kbd>
        </button>
      </template>
    </div>

    <!-- Inline autocomplete popover ([[, @, #) -->
    <div
      v-if="triggerOpen"
      ref="triggerPanelRef"
      class="wf-floating-panel wf-trigger-menu"
      role="listbox"
      :aria-label="triggerKind === 'wiki' ? '链接笔记或待办' : triggerKind === 'date' ? '选择日期' : '选择标签'"
      @mousedown.prevent
    >
      <button
        v-for="(item, idx) in triggerItems"
        :key="item.id"
        type="button"
        role="option"
        class="wf-floating-menu-item wf-trigger-row"
        :class="{ 'is-selected': idx === triggerIndex }"
        :aria-selected="idx === triggerIndex"
        @pointerenter="triggerIndex = idx"
        @click="insertTriggerItem(item)"
      >
        <IconCalendar v-if="item.kind === 'date'" :size="14" />
        <IconHash v-else-if="item.kind === 'tag'" :size="14" />
        <IconCheck v-else-if="item.kind === 'task'" :size="14" />
        <IconFileText v-else :size="14" />
        <span class="wf-trigger-title">{{ item.title }}</span>
        <small v-if="item.subtitle" class="wf-trigger-sub">{{ item.subtitle }}</small>
      </button>
      <p v-if="!triggerItems.length && triggerKind === 'wiki'" class="wf-code-lang-empty">找不到相关笔记或待办</p>
      <div v-if="triggerKind === 'date'" class="wf-date-picker-row">
        <input v-model="customDateInput" type="date" class="wf-date-picker-input" aria-label="选择自定义日期" @mousedown.stop />
        <button type="button" class="wf-date-picker-apply" @click="insertCustomDate">插入</button>
      </div>
    </div>

    <!-- Standalone URL bookmark offer -->
    <div v-if="bookmarkOffer" ref="bookmarkBarRef" class="wf-floating-panel wf-bookmark-offer" @mousedown.prevent>
      <IconBookmark :size="14" />
      <button type="button" class="wf-offer-quiet" @click="bookmarkOffer = null">保持链接</button>
      <button type="button" class="wf-offer-primary" @click="convertOfferToBookmark">转为书签卡片</button>
    </div>

    <!-- Hover link preview card -->
    <div
      v-if="previewCard"
      ref="previewCardRef"
      class="wf-floating-panel wf-link-preview-card"
      role="dialog"
      :aria-label="previewCard.title"
      @mouseenter="keepPreviewOpen"
      @mouseleave="scheduleClosePreview"
    >
      <div class="wf-preview-head">
        <span class="wf-preview-loc">{{ previewCard.location }}</span>
        <span v-if="previewCard.status" class="wf-preview-status" :class="{ 'is-done': previewCard.completed }">{{ previewCard.status }}</span>
      </div>
      <div class="wf-preview-title" :class="{ 'is-done': previewCard.completed }">
        <span v-if="previewCard.isFavorite" class="wf-preview-star">★</span>
        <span>{{ previewCard.title }}</span>
      </div>
      <p class="wf-preview-excerpt" :class="{ 'is-empty': !previewCard.excerpt }">
        {{ previewCard.excerpt || '暂无正文预览' }}
      </p>
      <div v-if="previewCard.tags?.length" class="wf-preview-tags">
        <span v-for="t in previewCard.tags.slice(0, 3)" :key="t" class="wf-preview-tag">#{{ t }}</span>
      </div>
      <div class="wf-preview-actions">
        <button type="button" class="wf-offer-primary" @click="openPreviewTarget">打开</button>
      </div>
    </div>
  </Teleport>
</template>
