<script setup lang="ts">
import { BubbleMenu, Editor as TiptapEditor, EditorContent } from '@tiptap/vue-3'
import Collaboration, { isChangeOrigin } from '@tiptap/extension-collaboration'
import type { Editor as CoreEditor } from '@tiptap/core'
import { TextSelection } from '@tiptap/pm/state'
import {
  IconArrowsMinimize,
  IconBook,
  IconBookmark,
  IconChevronDown,
  IconChevronLeft,
  IconChevronRight,
  IconCode,
  IconCopy,
  IconDots,
  IconDownload,
  IconFile,
  IconFileCode,
  IconFileText,
  IconFolder,
  IconHighlight,
  IconInbox,
  IconLink,
  IconListCheck,
  IconMarkdown,
  IconNotebook,
  IconPlus,
  IconPrinter,
  IconSearch,
  IconShare,
  IconStar,
  IconStarFilled,
  IconTrash,
  IconTypography,
} from '@tabler/icons-vue'
import * as Y from 'yjs'
import { computed, defineAsyncComponent, nextTick, onBeforeUnmount, onMounted, reactive, ref, shallowRef, watch } from 'vue'

import {
  fetchNote, fetchNoteBacklinks, fetchTaskBriefs, postTodo,
  type Attachment, type Folder, type Note, type NoteBacklinkItem, type TaskBrief, type TeamMember, type Todo, type TodoPayload,
} from '@/services/api'
import EditorBlockOverlay from '@/components/editor/EditorBlockOverlay.vue'
import EditorColorPalette from '@/components/editor/EditorColorPalette.vue'
import EditorFindReplaceBar from '@/components/editor/EditorFindReplaceBar.vue'
import EditorLinkPopover from '@/components/editor/EditorLinkPopover.vue'
import EditorSheetPickerDialog from '@/components/editor/EditorSheetPickerDialog.vue'
import EditorTableFloatingMenu from '@/components/editor/EditorTableFloatingMenu.vue'
import DiagramConflictConfirm from '@/components/editor/DiagramConflictConfirm.vue'
import DrawioEditorModal from '@/components/editor/DrawioEditorModal.vue'
import EditorSlashMenu from '@/components/editor/EditorSlashMenu.vue'
import RichTextDocument from '@/components/RichTextDocument.vue'
import RichTextToolbar from '@/components/RichTextToolbar.vue'
import TaskSearchDialog from '@/components/notes/TaskSearchDialog.vue'
import TodoDialog from '@/components/todo/TodoDialog.vue'
import { EDITOR_TONES, isEditorTone, latestRecentColor, normalizeHex, type ColorChoice, type EditorToneId } from '@/modules/editor/colors'
import { createDiagramEditorHandler } from '@/modules/editor/diagramEditor'
import { createDiagramPresenceBridge, type DiagramPresenceBridge } from '@/modules/editor/diagramPresence'
import {
  countWords,
  createImeGuard,
  createPlainPasteTracker,
  handleContainerKeys,
  indentableBackspaceOrEnter,
  leadingParagraphKey,
  normalizePastedTableHTML,
  noteHeadingEnter,
  noteRuleEnter,
  pasteMatchingStyle,
  serializeClipboardText,
} from '@/modules/editor/editing'
import {
  isSpreadsheetFile,
  isSpreadsheetName,
  readSpreadsheet,
  readSpreadsheetBuffer,
  spreadsheetTable,
  type SpreadsheetData,
  type SpreadsheetSheetMeta,
} from '@/modules/editor/excelImport'
import { filterStandaloneAttachments } from '@/modules/editor/attachmentReferences'
import { looksLikeMarkdown } from '@/modules/editor/markdownDetect'
import { formatLastSavedAt } from '@/modules/editor/saveStatus'
import { createNoteCollaboration, type DocumentCollaborationSession, type DocumentCollaborationStatus } from '@/modules/editor/documentCollaboration'
import { CollaborationInitializationError, initializeCollaborativeField } from '@/modules/editor/collaborationInitialization'
import { revealSection, setParagraphFocusMode } from '@/modules/editor/sectionFolding'
import { createWorkFollowEditorExtensions, collapseAllEmptyParagraphs } from '@/modules/editor/tiptap'
import { contentJsonSemanticallyEqual } from '@/modules/editor/contentProjection'
import { importedTableTruncated, tableFromHtml, tableFromTsv, type ImportedTable } from '@/modules/editor/tablePaste'
import { applyCommonSlashCommand, workFollowSlashCommands, type WorkFollowSlashCommand } from '@/modules/editor/slashCommands'
import { useSlashMenu } from '@/modules/editor/slashMenu'
import { useClickOutside } from '@/composables/useClickOutside'
import { useRealtimeStore } from '@/stores/realtime'


const props = defineProps<{
  note: Note | null
  folders: Folder[]
  attachments: Attachment[]
  uploadFile: (file: File) => Promise<Attachment>
  collaboration?: boolean
  knowledgeState?: 'none' | 'published' | 'update-draft' | 'update-pending' | 'update-needs-revision'
  knowledgeTargetTitle?: string | null
  taskMembers?: TeamMember[]
  taskTeamId?: string | null
  currentUserId?: string
  canAssignTasks?: boolean
  immersive?: boolean
  focusBlockId?: string | null
}>()
const realtime = useRealtimeStore()
const emit = defineEmits<{
  moveFolder: [folderId: string | null]
  deleteAttachment: [attachment: Attachment]
  openTask: [taskId: string]
  openNote: [noteId: string, blockId?: string | null, kind?: 'note' | 'knowledge']
  toggleImmersive: []
  share: []
  publish: []
  favorite: [value: boolean]
  duplicate: [note: Note]
  export: [note: Note]
  change: [payload: { title: string; contentJson: Record<string, unknown>; plainText: string }]
  saveAsTemplate: [payload: { note: Note; title: string; folderId: string | null; contentJson: Record<string, unknown>; plainText: string }]
  remove: []
}>()

const title = ref('')
const folderId = ref<string | null>(null)
const lastSavedAt = ref<string | null>(props.note?.updatedAt ?? props.note?.createdAt ?? null)
const fileInput = ref<HTMLInputElement | null>(null)
const linkDialog = ref<InstanceType<typeof EditorLinkPopover> | null>(null)
const findBar = ref<InstanceType<typeof EditorFindReplaceBar> | null>(null)
const blockOverlay = ref<InstanceType<typeof EditorBlockOverlay> | null>(null)
const EditorSourceMode = defineAsyncComponent(() => import('@/components/editor/EditorSourceMode.vue'))
const sourceModeRef = ref<{ commit: () => boolean } | null>(null)
const sourceModeApi = shallowRef<{ commit: () => boolean; loadFromEditor: () => void } | null>(null)

function registerSourceModeApi(api: { commit: () => boolean; loadFromEditor: () => void } | null) {
  sourceModeApi.value = api
}
const drawioModal = ref<InstanceType<typeof DrawioEditorModal> | null>(null)
const diagramConflict = ref<InstanceType<typeof DiagramConflictConfirm> | null>(null)
const sourceModeActive = ref(false)
const bubbleColorMenu = ref<'ink' | 'highlight' | null>(null)
const backlinks = ref<NoteBacklinkItem[]>([])
const backlinksOpen = ref(false)
const imeGuard = createImeGuard()
const plainPaste = createPlainPasteTracker()
let pendingImageReplace: ((next: { src: string; alt: string; attachmentId: string }) => void) | null = null
let typewriterFrame = 0
let outlineScrollFrame = 0
let outlineJumpTimer: number | undefined
// 流程图编辑存在感：bridge 写入这个响应式对象，NodeView 经 storage 读取。
const diagramEditingPresence = reactive<Record<string, { userName: string }>>({})
const diagramPresenceBridge = shallowRef<DiagramPresenceBridge | null>(null)
const slash = useSlashMenu({
  commands: () => workFollowSlashCommands,
  idPrefix: 'note-slash-command',
})
const moreOpen = ref(false)
const moreHost = ref<HTMLElement | null>(null)
useClickOutside(moreHost, moreOpen, () => { moreOpen.value = false })
const taskDialogOpen = ref(false)
const taskSearchOpen = ref(false)
const taskInitialTitle = ref('')
const taskActionMode = ref<'selection' | 'insert'>('selection')
const pendingTaskContext = ref<{ from: number; to: number; position: number; blockId: string | null; excerpt: string } | null>(null)
const taskFeedback = ref('')
const scrollAreaRef = ref<HTMLElement | null>(null)
const attachmentPanelOpen = ref(false)
const fileUploadMode = ref<'embedded' | 'standalone' | 'excel' | 'fileCard' | 'replaceImage'>('embedded')
const embeddedFileAccept = '.png,.jpg,.jpeg,.webp,.pdf,.docx,.xlsx,.md,.txt'
const standaloneFileAccept = '.pdf,.docx,.xlsx,.md,.txt'
const excelFileAccept = '.xlsx,.xls,.csv'
const imageOnlyAccept = '.png,.jpg,.jpeg,.webp,.gif'
const fileAccept = computed(() => {
  if (fileUploadMode.value === 'excel') return excelFileAccept
  if (fileUploadMode.value === 'replaceImage') return imageOnlyAccept
  return fileUploadMode.value === 'standalone' ? standaloneFileAccept : embeddedFileAccept
})
const sheetPickerOpen = ref(false)
const sheetPickerSheets = ref<SpreadsheetSheetMeta[]>([])
let sheetPickerResolve: ((sheetName: string | null) => void) | null = null
const editorContent = ref<Record<string, unknown> | null>(props.note?.contentJson ?? null)
const collaborationSession = shallowRef<DocumentCollaborationSession | null>(null)
const collaborationStatus = ref<DocumentCollaborationStatus>('connecting')
const collaborationPendingChanges = ref(0)
type NoteEditorActionSnapshot = {
  note: Note
  title: string
  contentJson: Record<string, unknown>
  plainText: string
}
let collaborationSeedTimer: number | undefined
let collaborationConnectTimer: number | undefined
let hydratingEditor = false
let collaborationInitializationAuthFailed = false
let projectionConfirmTimer: number | undefined
let titleHydrationComplete = false
const collaborationContentReady = ref(false)
// A provider having no queued WebSocket updates is not the same thing as the
// SQL projection having caught up. Track edits made by this editor so opening
// an untouched note can stay responsive while a real local edit still gets a
// projection barrier before navigation/actions.
let localEditGeneration = 0
let projectedEditGeneration = 0
let projectionLifecycle = 0
let collaborationLifecycle = 0
let projectionFlushPromise: Promise<NoteEditorActionSnapshot> | null = null
const editorMountKey = ref(0)
const visibleAttachments = computed(() => filterStandaloneAttachments(
  props.attachments,
  editorContent.value ?? props.note?.contentJson,
))
const collaborationStatusLabel = computed(() => {
  if (!collaborationSession.value) return ''
  if (collaborationStatus.value === 'error') return '协同认证失败'
  if (collaborationStatus.value === 'disconnected') return '协同离线，正在重连…'
  if (collaborationStatus.value === 'connecting') return '连接协同…'
  if (!collaborationContentReady.value) return '正文同步中…'
  if (collaborationPendingChanges.value > 0) return '协同保存中…'
  return '协同已连接'
})
let contentSnapshotTimer: number | undefined
let slashDetectTimer: number | undefined
let taskHydrateTimer: number | undefined
let taskHydrateRequest = 0
const OFFLINE_SEED_DELAY_MS = 10000
let taskIdsKey = ''
let taskBriefCache = new Map<string, TaskBrief>()
const taskBriefVersion = ref(0)
let titleObserverCleanup: (() => void) | undefined

const bubbleMenuOptions = {
  duration: 120,
  maxWidth: 'none' as const,
  // Keep the interactive menu next to its reference in DOM order. This
  // avoids Tippy's keyboard-accessibility warning and makes Tab traversal
  // predictable for the selection actions.
  appendTo: 'parent' as const,
  onHide: () => { bubbleColorMenu.value = null },
}

const editor = shallowRef<TiptapEditor | null>(null)

function toggleQuickHighlight() {
  const ed = editor.value
  if (!ed || !ed.isEditable) return
  if (ed.isActive('highlight')) {
    ed.chain().focus().unsetHighlight().run()
    return
  }
  const recent = latestRecentColor('highlight')
  if (recent?.hex) ed.chain().focus().setHighlight({ color: recent.hex, tone: null } as any).run()
  else {
    const tone = recent?.tone ?? 'amber'
    ed.chain().focus().setHighlight({ color: EDITOR_TONES[tone].fill, tone } as any).run()
  }
}

function toggleSourceMode() {
  if (!editor.value || !collaborationContentReady.value) return
  if (sourceModeActive.value) {
    const api = sourceModeApi.value ?? (typeof sourceModeRef.value?.commit === 'function' ? sourceModeRef.value : null)
    if (api && !api.commit()) return
    sourceModeActive.value = false
    void nextTick(() => editor.value?.view.focus())
    return
  }
  findBar.value?.close(false)
  slash.close()
  blockOverlay.value?.closeAll()
  sourceModeActive.value = true
}

function centerTypingLine() {
  if (!readingTypewriter.value || sourceModeActive.value || !editor.value?.isEditable) return
  const ed = editor.value
  const scroller = scrollAreaRef.value
  if (!scroller || !ed.view.hasFocus() || !ed.state.selection.empty || imeGuard.isBusy(ed.view)) return
  cancelAnimationFrame(typewriterFrame)
  typewriterFrame = requestAnimationFrame(() => {
    if (!ed.view.hasFocus() || imeGuard.isBusy(ed.view)) return
    try {
      const caret = ed.view.coordsAtPos(ed.state.selection.head)
      const delta = caret.top - (scroller.getBoundingClientRect().top + scroller.clientHeight * 0.42)
      if (Math.abs(delta) >= 12) {
        scroller.scrollTo({
          top: scroller.scrollTop + delta,
          behavior: window.matchMedia('(prefers-reduced-motion: reduce)').matches ? 'auto' : 'smooth',
        })
      }
    } catch { /* ignore */ }
  })
}

function focusBodyStart() {
  commitCollaborativeTitle()
  const ed = editor.value
  if (!ed || !collaborationContentReady.value) return
  ed.commands.focus('start')
}

function onScrollAreaMouseDown(event: MouseEvent) {
  if (event.button !== 0 || sourceModeActive.value) return
  const ed = editor.value
  if (!ed || !ed.isEditable || !collaborationContentReady.value) return
  const editorDom = ed.view.dom
  const lastEl = editorDom.lastElementChild
  const belowLastBlock = lastEl ? event.clientY > lastEl.getBoundingClientRect().bottom : false
  const target = event.target as HTMLElement | null
  const clickedEmpty = target === scrollAreaRef.value
    || target?.classList.contains('note-native-canvas')
    || (target === editorDom && belowLastBlock)
  if (!clickedEmpty || !belowLastBlock) return
  event.preventDefault()
  const { doc } = ed.state
  const last = doc.lastChild
  if (last && last.type.name !== 'paragraph') {
    const endPos = doc.content.size
    const tr = ed.state.tr.insert(endPos, ed.state.schema.nodes.paragraph.create())
    ed.view.dispatch(tr.setSelection(TextSelection.create(tr.doc, endPos + 1)).scrollIntoView())
    ed.view.focus()
  } else {
    ed.commands.focus('end')
  }
}

function createNoteEditor(document: Y.Doc) {
  if (editor.value || document !== collaborationSession.value?.document) return
  const isBusy = () => imeGuard.isBusy(editor.value?.view)
  const instance: TiptapEditor = new TiptapEditor({
    extensions: [
      ...createWorkFollowEditorExtensions('输入内容，或输入 / 插入格式', { collaboration: true, isBusy }),
      Collaboration.configure({ document, field: 'default' }),
    ],
    editorProps: {
      attributes: { role: 'textbox', 'aria-label': '笔记正文', 'aria-multiline': 'true' },
      clipboardTextSerializer: (slice, view) => serializeClipboardText(slice, view),
      handleKeyDown: (view, event): boolean => {
        if (event.isComposing || event.keyCode === 229 || imeGuard.isBusy(view)) return false
        plainPaste.onKeyDown(event)
        if (blockOverlay.value?.handleKeyDown(event)) return true
        if (slash.open.value) {
          if (event.key === 'ArrowDown') { event.preventDefault(); slash.moveSelection(1); return true }
          if (event.key === 'ArrowUp') { event.preventDefault(); slash.moveSelection(-1); return true }
          if (event.key === 'Enter' && !event.shiftKey) {
            event.preventDefault()
            const cmd = slash.activeCommand()
            if (cmd) insertSlashBlock(cmd.type)
            return true
          }
          if (event.key === 'Escape') { event.preventDefault(); slash.close(true); return true }
        }
        if (instance.isEditable && indentableBackspaceOrEnter(view, event)) return true
        if (instance.isEditable && leadingParagraphKey(view, event)) return true
        if (instance.isEditable && event.key === 'Enter' && !event.metaKey && !event.ctrlKey && !event.shiftKey && noteRuleEnter(view)) return true
        if (instance.isEditable && noteHeadingEnter(instance, event)) return true

        return handleContainerKeys(instance, event, {
          onFind: (replace) => { void findBar.value?.open(replace) },
          onToggleSource: toggleSourceMode,
          onDuplicateBlock: () => { blockOverlay.value?.duplicateCurrentBlock() },
          onOpenLink: () => setLink(),
          onToggleHighlight: toggleQuickHighlight,
          onCreateTask: createTodoFromSelection,
        })
      },
      handleDOMEvents: {
        contextmenu: (_view, event) => {
          void blockOverlay.value?.showContextMenu(event)
          return false
        },
        beforeinput: (view, event) => imeGuard.onBeforeInput(view, event),
        compositionstart: () => {
          imeGuard.onCompositionStart()
          slash.close()
          return false
        },
        compositionend: (view) => {
          imeGuard.onCompositionEnd(() => {
            if (editor.value) {
              slash.detect(editor.value)
              centerTypingLine()
            }
          }, view)
          return false
        },
      },
      transformPastedHTML: (html) => normalizePastedTableHTML(html),
      handlePaste: (view, event) => {
        if (!collaborationContentReady.value) return false
        const clipboard = event.clipboardData
        if (!clipboard) return false
        if (plainPaste.consume()) {
          const text = clipboard.getData('text/plain')
          if (text) {
            event.preventDefault()
            return pasteMatchingStyle(view, text)
          }
        }
        const files = Array.from(clipboard.files ?? [])
        const images = files.filter((file) => file.type.startsWith('image/'))
        const spreadsheets = files.filter((file) => isSpreadsheetFile(file))
        if (images.length || spreadsheets.length) {
          event.preventDefault()
          for (const file of images) uploadAndInsertImage(file)
          for (const file of spreadsheets) importSpreadsheetFile(file)
          return true
        }
        const html = clipboard.getData('text/html')
        if (html) {
          const table = tableFromHtml(html)
          if (table) {
            event.preventDefault()
            insertPastedTable(table)
            return true
          }
        }
        const plainText = clipboard.getData('text/plain')
        const textTable = tableFromTsv(plainText)
        if (textTable) {
          event.preventDefault()
          insertPastedTable(textTable)
          return true
        }
        if (plainText && !view.state.selection.$from.parent.type.spec.code) {
          if (/^https?:\/\/[^\s]+$/i.test(plainText.trim()) && view.state.selection.empty && view.state.selection.$from.parent.content.size === 0) {
            event.preventDefault()
            void blockOverlay.value?.offerBookmarkForPaste(plainText)
            return true
          }
          if (looksLikeMarkdown(plainText)) {
            event.preventDefault()
            void import('@/modules/editor/markdownCodec').then(({ pasteMarkdownIntoView }) => {
              if (!instance.isDestroyed && instance.isEditable) pasteMarkdownIntoView(instance.view, plainText)
            })
            return true
          }
        }
        return false
      },
      handleDrop: (_view, event, _slice, moved) => {
        if (moved || !collaborationContentReady.value) return false
        const files = Array.from(event.dataTransfer?.files ?? [])
        const images = files.filter((file) => file.type.startsWith('image/'))
        const spreadsheets = files.filter((file) => isSpreadsheetFile(file))
        if (!images.length && !spreadsheets.length) return false
        event.preventDefault()
        for (const file of images) uploadAndInsertImage(file)
        for (const file of spreadsheets) importSpreadsheetFile(file)
        return true
      },
      handleClick: (_view, _position, event) => {
        const target = event.target as HTMLElement | null
        const wikiLink = target?.closest<HTMLElement>('[data-wiki-link]')
        if (wikiLink) {
          event.preventDefault()
          const targetId = wikiLink.dataset.targetId
          if (targetId) {
            if (wikiLink.dataset.kind === 'task') emit('openTask', targetId)
            else emit('openNote', targetId, null, wikiLink.dataset.kind === 'knowledge' ? 'knowledge' : 'note')
          }
          return true
        }
        const noteLink = target?.closest<HTMLElement>('[data-note-link]')
        const noteId = noteLink?.dataset.noteId
        if (noteId) {
          emit('openNote', noteId)
          return true
        }
        const relation = target?.closest<HTMLElement>('[data-task-link], [data-task-reference]')
        const taskId = relation?.dataset.taskId
        if (taskId) {
          emit('openTask', taskId)
          return true
        }
        const anchor = target?.closest<HTMLAnchorElement>('a[href]:not([data-note-file]):not([data-note-bookmark])')
        if (anchor) {
          if (event.metaKey || event.ctrlKey || !instance.isEditable) {
            window.open(anchor.href, '_blank', 'noopener,noreferrer')
            return true
          }
          if (instance.state.selection.empty) {
            event.preventDefault()
            void linkDialog.value?.showBar(anchor)
            return true
          }
        }
        return false
      },
    },
    onUpdate: ({ editor: currentEditor, transaction }) => {
      if (hydratingEditor || imeGuard.isBusy(currentEditor.view)) return
      const userEdit = transaction.docChanged && (currentEditor.isFocused || transaction.getMeta('uiEvent') != null)
      if (collaborationContentReady.value && userEdit && !isChangeOrigin(transaction)) markLocalEdit()
      scheduleContentSnapshot(currentEditor)
      scheduleTaskHydration()
      centerTypingLine()
      window.clearTimeout(slashDetectTimer)
      slashDetectTimer = window.setTimeout(() => slash.detect(currentEditor), 0)
    },
  })
  instance.setEditable(collaborationContentReady.value)
  instance.storage.diagramBlock.openEditor = openDiagramEditor
  instance.storage.diagramBlock.editingPresence = diagramEditingPresence
  instance.storage.image.replaceImage = (apply: (next: { src: string; alt: string; attachmentId: string }) => void) => {
    pendingImageReplace = apply
    openFilePicker('replaceImage')
  }
  setParagraphFocusMode(instance.view, readingFocusMode.value)
  editorMountKey.value += 1
  editor.value = instance
}

function hasReliableLocalBody(document: Y.Doc): boolean {
  const config = document.getMap('config')
  const initialized = config.get('bodyInitialized') === true
    || config.get('initialContentLoaded') === true
  // An initialized empty body is valid, but it must still wait for the server
  // snapshot before mounting. A non-empty, marked document is safe to render
  // from IndexedDB while the provider reconnects because mounting it cannot
  // create the first default paragraph.
  return initialized && document.getXmlFragment('default').length > 0
}

function mountNoteEditor(document: Y.Doc): boolean {
  if (document !== collaborationSession.value?.document) return false
  if (!editor.value) createNoteEditor(document)
  return editor.value != null
}

function replaceCollaborativeTitle(value: string) {
  const session = collaborationSession.value
  if (!session) return
  const target = session.document.getText('title')
  const current = target.toString()
  if (current === value) return
  let start = 0
  while (start < current.length && start < value.length && current[start] === value[start]) start += 1
  let currentEnd = current.length
  let nextEnd = value.length
  while (currentEnd > start && nextEnd > start && current[currentEnd - 1] === value[nextEnd - 1]) {
    currentEnd -= 1
    nextEnd -= 1
  }
  session.document.transact(() => {
    if (currentEnd > start) target.delete(start, currentEnd - start)
    if (nextEnd > start) target.insert(start, value.slice(start, nextEnd))
  }, 'workfollow-note-title')
  markLocalEdit()
}

function bindNoteTitle(document: Y.Doc) {
  titleObserverCleanup?.()
  const target = document.getText('title')
  const apply = () => {
    if (document !== collaborationSession.value?.document) return
    const nextTitle = target.toString()
    if (nextTitle || collaborationContentReady.value) {
      title.value = nextTitle
      if (titleHydrationComplete) emitCurrentNoteChange()
    }
  }
  target.observe(apply)
  titleObserverCleanup = () => {
    target.unobserve(apply)
    titleObserverCleanup = undefined
  }
  apply()
}

function seedNoteDocument(note: Note, document: Y.Doc, initial?: Partial<Note>) {
  const config = document.getMap('config')
  const titleText = document.getText('title')
  const fragment = document.getXmlFragment('default')
  const currentEditor = editor.value
  if (!currentEditor) return
  if (config.get('bodyInitialized') === true || config.get('initialContentLoaded') === true) return
  // 编辑器挂载即向空协同文档写入一个默认空段落；若不清理，它会与种子内容
  // 合并成两个空段落——首行吞掉占位符、投影出多余空行。种子必须以 SQL 快照
  // 为准：只含空段落时整段清掉再写；已有真实内容则仍然短路。
  const doc = currentEditor.state.doc
  const onlyEmptyParagraphs = doc.childCount > 0
    && Array.from(doc.children).every((node) => node.type.name === 'paragraph' && node.content.size === 0)
  if (fragment.length > 0 && !onlyEmptyParagraphs) return
  const source = initial && typeof initial === 'object' ? { ...note, ...initial } : note
  if (!titleText.length && source.title) titleText.insert(0, source.title)
  hydratingEditor = true
  try {
    if (fragment.length > 0) fragment.delete(0, fragment.length)
    currentEditor.commands.setContent(source.contentJson ?? note.contentJson, false)
    // Set the markers only after the editor accepted the SQL snapshot. If a
    // malformed legacy document is rejected, a later initialization attempt
    // must still be allowed to retry instead of treating an empty fragment as
    // successfully seeded.
    config.set('initialContentLoaded', true)
    config.set('bodyInitialized', true)
  }
  finally { hydratingEditor = false }
}

async function initializeNoteBody(note: Note, session: DocumentCollaborationSession): Promise<boolean> {
  const config = session.document.getMap('config')
  const fragment = session.document.getXmlFragment('default')
  if (config.get('bodyInitialized') === true || config.get('initialContentLoaded') === true || fragment.length > 0) return true
  if (collaborationInitializationAuthFailed) return false
  let claimedInitialization = false
  let claimedInitial: Record<string, unknown> | undefined
  try {
    await initializeCollaborativeField(
      `note:${note.id}`,
      'body',
      (initial) => {
        // Do not seed from the initialization callback until the Y.Doc has a
        // Tiptap editor. The callback can run before the editor is mounted;
        // queue the authoritative SQL snapshot and mount only after the
        // provider has finished its initial sync.
        claimedInitialization = true
        claimedInitial = initial
      },
    )
    if (claimedInitialization) {
      if (props.note?.id !== note.id || collaborationSession.value !== session) return false
      if (!mountNoteEditor(session.document)) return false
      seedNoteDocument(note, session.document, claimedInitial as Partial<Note> | undefined)
    }
    return true
  } catch (error) {
    if (error instanceof CollaborationInitializationError && error.kind === 'auth') collaborationInitializationAuthFailed = true
    if (props.note?.id === note.id) {
      collaborationStatus.value = 'error'
      taskFeedback.value = error instanceof Error ? error.message : '协同初始化失败'
    }
    return false
  }
}

function scheduleOfflineNoteSeed(note: Note, expectedSession: DocumentCollaborationSession) {
  window.clearTimeout(collaborationSeedTimer)
  collaborationSeedTimer = window.setTimeout(() => {
    const session = collaborationSession.value
    if (
      props.note?.id === note.id
      && session === expectedSession
      && !session.provider.isSynced
      && (collaborationStatus.value === 'disconnected' || collaborationStatus.value === 'error')
    ) {
      void initializeNoteBody(note, session).then((ready) => {
        if (!ready || props.note?.id !== note.id || collaborationSession.value !== session) return
        if (!mountNoteEditor(session.document)) return
        if (editor.value) collapseAllEmptyParagraphs(editor.value)
        titleHydrationComplete = true
        collaborationContentReady.value = true
        editor.value?.setEditable(true)
      })
    }
  }, OFFLINE_SEED_DELAY_MS)
}

function scheduleCollaborationConnectWatchdog(note: Note, expectedSession: DocumentCollaborationSession) {
  window.clearTimeout(collaborationConnectTimer)
  collaborationConnectTimer = window.setTimeout(() => {
    if (props.note?.id !== note.id || collaborationSession.value !== expectedSession || collaborationStatus.value !== 'connecting') return
    if (expectedSession.provider.isSynced) {
      collaborationStatus.value = 'connected'
      void initializeNoteBody(note, expectedSession).then((ready) => {
        if (!ready || props.note?.id !== note.id || collaborationSession.value !== expectedSession) return
        if (!mountNoteEditor(expectedSession.document)) return
        if (editor.value) collapseAllEmptyParagraphs(editor.value)
        titleHydrationComplete = true
        collaborationContentReady.value = true
        editor.value?.setEditable(true)
      })
      return
    }
    collaborationStatus.value = 'error'
    scheduleOfflineNoteSeed(note, expectedSession)
  // createNoteCollaboration deliberately waits for IndexedDB hydration (up
  // to 15s) before attaching the websocket. Do not report a connection error
  // before that barrier can finish on a cold browser profile.
  }, 18000)
}

function startNoteCollaboration(note: Note) {
  if (collaborationSession.value) disposeNoteCollaboration()
  collaborationStatus.value = 'connecting'
  collaborationPendingChanges.value = 0
  localEditGeneration = 0
  projectedEditGeneration = 0
  projectionFlushPromise = null
  collaborationInitializationAuthFailed = false
  titleHydrationComplete = false
  collaborationContentReady.value = false
  let session: DocumentCollaborationSession | null = null
  session = createNoteCollaboration(note.id, null, {
    onStatus: (status) => {
      if (props.note?.id !== note.id || collaborationSession.value !== session) return
      collaborationStatus.value = status
      if (status === 'connected') {
        window.clearTimeout(collaborationConnectTimer)
        window.clearTimeout(collaborationSeedTimer)
      }
      else if (status === 'disconnected' || (status === 'error' && !collaborationInitializationAuthFailed)) {
        window.clearTimeout(collaborationConnectTimer)
        if (session) scheduleOfflineNoteSeed(note, session)
      }
    },
    onSynced: () => {
      if (props.note?.id !== note.id || !session || collaborationSession.value !== session) return
      window.clearTimeout(collaborationConnectTimer)
      collaborationStatus.value = 'connected'
      window.clearTimeout(collaborationSeedTimer)
      const currentSession = session
      void initializeNoteBody(note, currentSession).then((ready) => {
        if (props.note?.id !== note.id || collaborationSession.value !== currentSession || !ready) return
        if (!mountNoteEditor(currentSession.document)) return
        if (editor.value) collapseAllEmptyParagraphs(editor.value)
        titleHydrationComplete = true
        collaborationContentReady.value = true
        editor.value?.setEditable(true)
      })
    },
    onError: (message) => {
      if (props.note?.id !== note.id || collaborationSession.value !== session) return
      collaborationInitializationAuthFailed = /认证|权限|登录|unauthor/i.test(message)
      if (collaborationInitializationAuthFailed) collaborationStatus.value = 'error'
    },
    onUnsyncedChanges: (count) => {
      if (props.note?.id !== note.id || collaborationSession.value !== session) return
      collaborationPendingChanges.value = count
      if (count === 0) scheduleProjectionConfirmation()
    },
  })
  collaborationSession.value = session
  bindNoteTitle(session.document)
  diagramPresenceBridge.value?.destroy()
  diagramPresenceBridge.value = createDiagramPresenceBridge(session.provider.awareness, diagramEditingPresence)
  // A cold Y.Doc has no content yet. Keep the SQL projection visible while
  // IndexedDB and the provider hydrate it; only a marked local document may
  // mount early, because it already contains a complete collaborative body.
  void session.localReady.then(() => {
    if (props.note?.id !== note.id || collaborationSession.value !== session) return
    if (hasReliableLocalBody(session.document)) mountNoteEditor(session.document)
  })
  scheduleCollaborationConnectWatchdog(note, session)
}

function disposeNoteCollaboration() {
  // Invalidate any pending collaboration bootstrap or projection poll from the
  // previous note so rapid A -> B -> A switches cannot resurrect stale sessions.
  collaborationLifecycle += 1
  projectionLifecycle += 1
  projectionFlushPromise = null
  window.clearTimeout(collaborationConnectTimer)
  collaborationConnectTimer = undefined
  window.clearTimeout(collaborationSeedTimer)
  collaborationSeedTimer = undefined
  window.clearTimeout(projectionConfirmTimer)
  projectionConfirmTimer = undefined
  titleObserverCleanup?.()
  editor.value?.destroy()
  collaborationSession.value?.destroy()
  diagramPresenceBridge.value?.destroy()
  diagramPresenceBridge.value = null
  editor.value = null
  collaborationSession.value = null
  collaborationContentReady.value = false
  titleHydrationComplete = false
  collaborationPendingChanges.value = 0
  localEditGeneration = 0
  projectedEditGeneration = 0
  collaborationStatus.value = 'connecting'
}

async function syncNoteCollaboration(note: Note | null) {
  disposeNoteCollaboration()
  const lifecycle = collaborationLifecycle
  if (!note) return
  await nextTick()
  if (lifecycle === collaborationLifecycle && props.note?.id === note.id) {
    startNoteCollaboration(note)
  }
}

function onTitleInput() {
  title.value = title.value.replace(/[\r\n]+/g, ' ')
  if (collaborationContentReady.value && title.value.trim()) replaceCollaborativeTitle(title.value)
}

function commitCollaborativeTitle() {
  if (!collaborationContentReady.value) return
  if (!title.value.trim()) {
    title.value = collaborationSession.value?.document.getText('title').toString() || props.note?.title || '未命名笔记'
  }
  replaceCollaborativeTitle(title.value.trim() || '未命名笔记')
}

function moveFolder() {
  emit('moveFolder', folderId.value || null)
}

function flushSourceModeIfActive() {
  if (!sourceModeActive.value) return
  const api = sourceModeApi.value ?? (typeof sourceModeRef.value?.commit === 'function' ? sourceModeRef.value : null)
  api?.commit()
}

function flushCollaboration() {
  flushSourceModeIfActive()
  collaborationSession.value?.provider.flushPendingUpdates()
}

function markLocalEdit() {
  if (!props.note || !collaborationContentReady.value) return
  localEditGeneration += 1
  scheduleProjectionConfirmation()
}

function scheduleProjectionConfirmation() {
  window.clearTimeout(projectionConfirmTimer)
  projectionConfirmTimer = window.setTimeout(() => {
    projectionConfirmTimer = undefined
    if (
      !props.note
      || collaborationPendingChanges.value > 0
      || !collaborationContentReady.value
      || localEditGeneration <= projectedEditGeneration
    ) return
    void flushAndWaitForProjection().catch(() => undefined)
  }, 260)
}

function insertSlashBlock(type: WorkFollowSlashCommand) {
  const currentEditor = editor.value
  if (!currentEditor || !collaborationContentReady.value) return
  const chain = currentEditor.chain().focus()
  slash.deleteRange(chain, currentEditor.state.selection.from)
  chain.run()
  slash.close()

  if (type === 'link') { setLink(); return }
  if (type === 'attachment') { openFilePicker('embedded'); return }
  if (type === 'fileCard') { openFilePicker('fileCard'); return }
  if (type === 'importExcel') { openFilePicker('excel'); return }
  if (type === 'createTask') { openTaskCreateAtCursor(); return }
  if (type === 'linkTask') { openTaskSearchAtCursor(); return }
  if (type === 'diagram') {
    void openDiagramEditor(null, (payload) => {
      currentEditor.chain().focus().insertContent(payload).run()
    })
    return
  }
  if (applyCommonSlashCommand(currentEditor, type)) return

  const tail = currentEditor.chain().focus()
  if (type === 'subtask') tail.toggleTaskList().insertContent('子代办')
  else if (type === 'tag') tail.insertContent('#')
  else tail.insertContent('[[')
  tail.run()
}

async function loadNoteBacklinks(noteId: string) {
  try {
    const items = await fetchNoteBacklinks(noteId)
    if (props.note?.id === noteId) backlinks.value = items
  } catch {
    if (props.note?.id === noteId) backlinks.value = []
  }
}

watch(
  () => props.note?.id,
  (newId, oldId) => {
    window.clearTimeout(contentSnapshotTimer)
    contentSnapshotTimer = undefined
    sourceModeActive.value = false
    title.value = props.note?.title ?? ''
    folderId.value = props.note?.folderId ?? null
    lastSavedAt.value = props.note?.updatedAt ?? props.note?.createdAt ?? null
    attachmentPanelOpen.value = false
    backlinks.value = []
    backlinksOpen.value = false
    editorContent.value = props.note?.contentJson ?? null
    taskIdsKey = ''
    taskBriefCache = new Map()
    taskBriefVersion.value += 1
    slash.close()
    findBar.value?.close(false)
    if (scrollAreaRef.value) scrollAreaRef.value.scrollTop = 0
    if (newId) void loadNoteBacklinks(newId)
    if (oldId !== props.note?.id) void syncNoteCollaboration(props.note)
  },
  { immediate: true },
)

watch(
  () => [props.note?.id, props.focusBlockId] as const,
  async ([noteId, blockId]) => {
    if (noteId && blockId) await focusSourceBlock()
  },
  { immediate: true },
)

watch(() => props.note?.updatedAt, (updatedAt) => {
  if (updatedAt && props.note?.id) lastSavedAt.value = updatedAt
})

async function focusSourceBlock(attempt = 0) {
  const requestedBlockId = props.focusBlockId ?? new URLSearchParams(window.location.search).get('block')
  if (!props.note || !requestedBlockId) return
  await nextTick()
  window.setTimeout(() => {
    const currentEditor = editor.value
    if (!currentEditor || currentEditor.isDestroyed) return
    let blockPosition: number | null = null
    let isTextblock = false
    currentEditor.state.doc.descendants((node, position) => {
      if (node.attrs.blockId === requestedBlockId && blockPosition === null) {
        blockPosition = position
        isTextblock = node.isTextblock
      }
    })
    if (blockPosition === null) {
      if (attempt < 8) void focusSourceBlock(attempt + 1)
      return
    }
    let tr = revealSection(currentEditor.state.tr, blockPosition).setMeta('addToHistory', false)
    if (isTextblock) {
      tr = tr.setSelection(TextSelection.near(tr.doc.resolve(Math.min(blockPosition + 1, tr.doc.content.size)), 1))
    }
    currentEditor.view.dispatch(tr)

    const blocks = currentEditor.view.dom.querySelectorAll<HTMLElement>('[data-block-id]')
    const block = [...blocks].find((item) => item.dataset.blockId === requestedBlockId)
      ?? (currentEditor.view.nodeDOM(blockPosition) as HTMLElement | null)
    if (!block) {
      if (attempt < 8) void focusSourceBlock(attempt + 1)
      return
    }
    for (let parent = block.parentElement; parent && parent !== currentEditor.view.dom; parent = parent.parentElement) {
      if (parent.classList.contains('wf-toggle-body') && parent.dataset.collapsed === 'true') {
        parent.dataset.reveal = 'true'
      }
    }
    block.scrollIntoView({ behavior: 'smooth', block: 'center' })
    block.classList.add('note-source-focus')
    window.setTimeout(() => block.classList.remove('note-source-focus'), 1800)
  }, 120)
}

watch(editor, () => { void focusSourceBlock() })

function scheduleContentSnapshot(currentEditor: CoreEditor | null = editor.value ?? null) {
  if (!currentEditor) return
  window.clearTimeout(contentSnapshotTimer)
  contentSnapshotTimer = window.setTimeout(() => {
    if (editor.value !== currentEditor) return
    editorContent.value = currentEditor.getJSON() as Record<string, unknown>
    emitCurrentNoteChange(currentEditor)
    contentSnapshotTimer = undefined
  }, 250)
}

function currentNoteSnapshot(currentEditor: CoreEditor | null = editor.value ?? null) {
  return {
    title: title.value.trim() || '未命名笔记',
    contentJson: (currentEditor?.getJSON() ?? editorContent.value ?? props.note?.contentJson ?? {
      type: 'doc',
      content: [{ type: 'paragraph' }],
    }) as Record<string, unknown>,
    plainText: currentEditor?.getText({ blockSeparator: '\n' }) ?? props.note?.plainText ?? '',
  }
}

function emitCurrentNoteChange(currentEditor: CoreEditor | null = editor.value ?? null) {
  if (!props.note || !collaborationContentReady.value) return
  emit('change', currentNoteSnapshot(currentEditor))
}

async function runProjectionBarrier(timeoutMs: number, lifecycle: number): Promise<NoteEditorActionSnapshot> {
  const note = props.note
  const currentEditor = editor.value
  if (!note || !currentEditor || !collaborationContentReady.value || collaborationStatus.value === 'error') {
    throw new Error('笔记协同尚未就绪，无法读取最新内容。')
  }

  const noteId = note.id
  flushCollaboration()
  const deadline = Date.now() + timeoutMs
  let latest = await fetchNote(noteId)
  // Re-read the current Yjs document on every poll. A remote edit may arrive
  // after the first snapshot was captured; waiting for that obsolete snapshot
  // would report a false timeout even though the merged document is being
  // projected correctly. The returned snapshot is the same latest state that
  // the caller is about to navigate/copy/export.
  let snapshot = currentNoteSnapshot(currentEditor)
  let snapshotGeneration = localEditGeneration
  while (true) {
    if (
      lifecycle !== projectionLifecycle
      || props.note?.id !== noteId
      || editor.value !== currentEditor
    ) {
      throw new Error('笔记已切换，取消旧内容同步确认。')
    }
    // A keystroke can arrive while the GET is in flight. Do not acknowledge
    // the older generation just because the SQL response happened to match
    // the snapshot captured before that keystroke.
    if (
      localEditGeneration === snapshotGeneration
      && latest.title === snapshot.title
      && contentJsonSemanticallyEqual(latest.contentJson, snapshot.contentJson)
    ) break
    if (Date.now() >= deadline) throw new Error('笔记内容尚未同步完成，请稍后重试。')
    await new Promise((resolve) => window.setTimeout(resolve, 180))
    snapshot = currentNoteSnapshot(currentEditor)
    snapshotGeneration = localEditGeneration
    latest = await fetchNote(noteId)
  }
  if (
    lifecycle !== projectionLifecycle
    || props.note?.id !== noteId
    || editor.value !== currentEditor
  ) {
    throw new Error('笔记已切换，取消旧内容同步确认。')
  }
  projectedEditGeneration = Math.max(projectedEditGeneration, snapshotGeneration)
  // The projection response is the authoritative save acknowledgement. Do
  // not wait for the optional SSE event before updating the local indicator;
  // otherwise a healthy save can keep showing the previous timestamp when
  // the event stream is reconnecting.
  lastSavedAt.value = latest.updatedAt ?? lastSavedAt.value
  return { note: latest, ...snapshot }
}

async function flushAndWaitForProjection(timeoutMs = 6000): Promise<NoteEditorActionSnapshot> {
  flushSourceModeIfActive()
  // No local edit has happened since the last projection barrier. Returning
  // the current Yjs snapshot avoids a GET + polling round trip on every
  // action and still gives actions (copy/export/publish) the current content.
  if (localEditGeneration <= projectedEditGeneration) {
    if (!props.note) throw new Error('没有可用的笔记。')
    // While the collaboration document is still connecting, the editor is
    // disabled and cannot contain a user edit. Use the SQL detail directly so
    // switching away is not blocked by a cold WebSocket/IndexedDB startup.
    if (!editor.value || !collaborationContentReady.value) {
      return {
        note: props.note,
        title: props.note.title,
        contentJson: props.note.contentJson,
        plainText: props.note.plainText,
      }
    }
    const snapshot = currentNoteSnapshot()
    return {
      note: {
        ...props.note,
        title: snapshot.title,
        contentJson: snapshot.contentJson,
        plainText: snapshot.plainText,
      },
      ...snapshot,
    }
  }

  if (!props.note || !editor.value || !collaborationContentReady.value || collaborationStatus.value === 'error') {
    throw new Error('笔记协同尚未就绪，无法读取最新内容。')
  }

  if (projectionFlushPromise) return projectionFlushPromise
  const lifecycle = projectionLifecycle
  const request = runProjectionBarrier(timeoutMs, lifecycle)
  projectionFlushPromise = request
  void request.finally(() => {
    if (projectionFlushPromise === request) projectionFlushPromise = null
  }).catch(() => undefined)
  return request
}

defineExpose({ flushCollaboration, flushAndWaitForProjection })

function requestSaveAsTemplate() {
  if (!props.note) return
  flushSourceModeIfActive()
  const snapshot = currentNoteSnapshot()
  emit('saveAsTemplate', {
    note: props.note,
    title: snapshot.title,
    folderId: folderId.value || null,
    contentJson: snapshot.contentJson,
    plainText: snapshot.plainText,
  })
}

function handleEscapeKeydown(event: KeyboardEvent) {
  if (event.key !== 'Escape') return
  if (readingSettingsOpen.value) {
    readingSettingsOpen.value = false
    return
  }
  if (folderMenuOpen.value) {
    folderMenuOpen.value = false
    return
  }
  if (moreOpen.value) {
    moreOpen.value = false
  }
}

function setLink(anchor?: DOMRect) {
  if (!collaborationContentReady.value) return
  linkDialog.value?.open(anchor)
}

function bubbleCurrentTone(mark: 'textStyle' | 'highlight'): EditorToneId | null {
  const tone = editor.value?.getAttributes(mark)?.tone
  return isEditorTone(tone) ? tone : null
}

function bubbleCurrentHex(mark: 'textStyle' | 'highlight'): string | null {
  if (bubbleCurrentTone(mark)) return null
  return normalizeHex(editor.value?.getAttributes(mark)?.color)
}

function applyBubbleInk(choice: ColorChoice | null) {
  bubbleColorMenu.value = null
  const ed = editor.value
  if (!ed) return
  if (!choice) ed.chain().focus().setMark('textStyle', { color: null, tone: null }).removeEmptyTextStyle().run()
  else if (choice.tone) ed.chain().focus().setMark('textStyle', { color: EDITOR_TONES[choice.tone].ink, tone: choice.tone }).run()
  else if (choice.hex) ed.chain().focus().setMark('textStyle', { color: choice.hex, tone: null }).run()
}

function applyBubbleHighlight(choice: ColorChoice | null) {
  bubbleColorMenu.value = null
  const ed = editor.value
  if (!ed) return
  if (!choice) ed.chain().focus().unsetHighlight().run()
  else if (choice.tone) ed.chain().focus().setHighlight({ color: EDITOR_TONES[choice.tone].fill, tone: choice.tone } as any).run()
  else if (choice.hex) ed.chain().focus().setHighlight({ color: choice.hex, tone: null } as any).run()
}

async function exportCurrentAsHtml() {
  if (!props.note) return
  flushSourceModeIfActive()
  const snapshot = currentNoteSnapshot()
  const { exportNoteToHtml } = await import('@/modules/editor/htmlExport')
  const html = await exportNoteToHtml({ title: snapshot.title, contentJson: snapshot.contentJson }, visibleAttachments.value)
  const url = URL.createObjectURL(new Blob([html], { type: 'text/html;charset=utf-8' }))
  const a = document.createElement('a')
  a.href = url
  a.download = `${snapshot.title.replace(/[\\/:*?"<>|]/g, '_') || '笔记'}.html`
  a.click()
  URL.revokeObjectURL(url)
  showTaskFeedback('已导出独立 HTML')
}

async function printCurrentAsPdf() {
  if (!props.note) return
  flushSourceModeIfActive()
  const snapshot = currentNoteSnapshot()
  const { printNoteAsPdf } = await import('@/modules/editor/htmlExport')
  await printNoteAsPdf({ title: snapshot.title, contentJson: snapshot.contentJson }, visibleAttachments.value)
}

function selectedText(): string {
  if (!editor.value) return ''
  const { from, to } = editor.value.state.selection
  return editor.value.state.doc.textBetween(from, to, ' ').trim()
}

function activeBlockId(currentEditor: CoreEditor): string | null {
  const resolved = currentEditor.state.selection.$from
  for (let depth = resolved.depth; depth > 0; depth -= 1) {
    const blockId = resolved.node(depth).attrs.blockId
    if (typeof blockId !== 'string' || !blockId) continue
    let occurrences = 0
    currentEditor.state.doc.descendants((node) => {
      if (node.attrs.blockId === blockId) occurrences += 1
    })
    if (occurrences === 1) return blockId
    const replacement = globalThis.crypto?.randomUUID?.()
      ?? `block-${Date.now()}-${Math.random().toString(16).slice(2)}`
    currentEditor.view.dispatch(currentEditor.state.tr.setNodeMarkup(
      resolved.before(depth), undefined, { ...resolved.node(depth).attrs, blockId: replacement },
    ))
    return replacement
  }
  for (let depth = resolved.depth; depth > 0; depth -= 1) {
    const node = resolved.node(depth)
    if (!['paragraph', 'heading', 'blockquote', 'listItem', 'taskItem'].includes(node.type.name)) continue
    const blockId = globalThis.crypto?.randomUUID?.()
      ?? `block-${Date.now()}-${Math.random().toString(16).slice(2)}`
    currentEditor.view.dispatch(currentEditor.state.tr.setNodeMarkup(
      resolved.before(depth), undefined, { ...node.attrs, blockId },
    ))
    return blockId
  }
  return null
}

function createTodoFromSelection() {
  const text = selectedText()
  const currentEditor = editor.value
  if (!text || !currentEditor || !collaborationContentReady.value) return
  const { from, to } = currentEditor.state.selection
  pendingTaskContext.value = {
    from, to, position: to, blockId: activeBlockId(currentEditor), excerpt: text,
  }
  taskActionMode.value = 'selection'
  taskInitialTitle.value = text
  taskDialogOpen.value = true
}

function openTaskCreateAtCursor() {
  const currentEditor = editor.value
  if (!currentEditor || !collaborationContentReady.value) return
  const position = currentEditor.state.selection.from
  pendingTaskContext.value = {
    from: position, to: position, position, blockId: activeBlockId(currentEditor), excerpt: '',
  }
  taskActionMode.value = 'insert'
  taskInitialTitle.value = ''
  taskDialogOpen.value = true
}

function openTaskSearchAtCursor() {
  const currentEditor = editor.value
  if (!currentEditor || !collaborationContentReady.value) return
  const position = currentEditor.state.selection.from
  pendingTaskContext.value = {
    from: position, to: position, position, blockId: activeBlockId(currentEditor), excerpt: '',
  }
  taskSearchOpen.value = true
}

async function saveLinkedTask(payload: TodoPayload) {
  if (!props.note || !pendingTaskContext.value || !editor.value || !collaborationContentReady.value) return
  const context = pendingTaskContext.value
  const created = await postTodo({
    ...payload,
    source: {
      resourceType: 'PERSONAL_NOTE',
      resourceId: props.note.id,
      blockId: context.blockId,
      excerpt: context.excerpt || null,
    },
  })
  if (taskActionMode.value === 'selection') {
    editor.value.chain().focus().setTextSelection({ from: context.from, to: context.to })
      .setMark('taskLink', { taskId: created.id }).run()
  } else {
    editor.value.chain().focus().insertContentAt(context.position, {
      type: 'taskReference', attrs: { taskId: created.id },
    }).run()
  }
  taskDialogOpen.value = false
  showTaskFeedback('✓ 已创建代办')
  scheduleTaskHydration()
}

async function linkExistingTask(todo: Todo) {
  if (!props.note || !pendingTaskContext.value || !editor.value || !collaborationContentReady.value) return
  const context = pendingTaskContext.value
  // The taskReference node is the source of truth. The collaboration
  // snapshot reconciles its REFERENCES backlink in the same transaction as
  // the note body, so removing the node cannot leave a stale relation behind.
  editor.value.chain().focus().insertContentAt(context.position, {
    type: 'taskReference', attrs: { taskId: todo.id },
  }).run()
  taskSearchOpen.value = false
  showTaskFeedback('✓ 已关联代办')
  scheduleTaskHydration()
}

function showTaskFeedback(message: string) {
  taskFeedback.value = message
  window.setTimeout(() => { if (taskFeedback.value === message) taskFeedback.value = '' }, 1400)
}

// 流程图（drawio）：编辑宿主逻辑在 modules/editor/diagramEditor.ts，这里只接通道。
function openDiagramEditor(
  attrs: Record<string, unknown> | null,
  applyUpdate: (payload: Record<string, unknown>) => void,
) {
  if (!collaborationContentReady.value) return
  void createDiagramEditorHandler({
    uploadFile: async (file) => {
      const attachment = await props.uploadFile(file)
      return { id: attachment.id, name: attachment.originalName }
    },
    openModal: (options) => drawioModal.value?.open(options, { onSave: options.onSave }) ?? Promise.resolve(null),
    feedback: showTaskFeedback,
    confirm: (message, options) => diagramConflict.value?.ask(message, options) ?? Promise.resolve(false),
    onEditingChange: (sourceId) => diagramPresenceBridge.value?.setLocalEditing(sourceId),
    editingPeer: (sourceId) => diagramEditingPresence[sourceId] ?? null,
  })(attrs, applyUpdate)
}

function scheduleTaskHydration() {
  window.clearTimeout(taskHydrateTimer)
  taskHydrateTimer = window.setTimeout(refreshTaskReferences, 250)
}

function briefMeta(brief: TaskBrief): string {
  const parts: string[] = []
  if (brief.dueAt) parts.push(new Date(brief.dueAt).toLocaleDateString('zh-CN', { month: 'numeric', day: 'numeric' }))
  if (brief.priority && brief.priority !== 'NONE') parts.push({ LOW: '低优先级', MEDIUM: '中优先级', HIGH: '高优先级' }[brief.priority])
  if (brief.assignees.length) parts.push(brief.assignees.map((item) => item.nickname).join('、'))
  return parts.join(' · ')
}

async function refreshTaskReferences() {
  const currentEditor = editor.value
  if (!currentEditor) return
  const ids = [...new Set(
    [...currentEditor.view.dom.querySelectorAll<HTMLElement>('[data-task-link], [data-task-reference]')]
      .map((element) => element.dataset.taskId)
      .filter((id): id is string => Boolean(id)),
  )].sort()
  const nextKey = ids.join('\u0000')
  if (!ids.length) {
    taskIdsKey = ''
    taskBriefCache = new Map()
    taskBriefVersion.value += 1
    return
  }
  if (nextKey === taskIdsKey && taskBriefCache.size === ids.length) {
    await renderTaskBriefs(currentEditor, taskBriefCache)
    return
  }
  taskIdsKey = nextKey
  const requestId = ++taskHydrateRequest
  const briefs = new Map((await fetchTaskBriefs(ids)).map((item) => [item.id, item]))
  if (requestId !== taskHydrateRequest) return
  taskBriefCache = briefs
  taskBriefVersion.value += 1
  await renderTaskBriefs(currentEditor, briefs)
}

async function renderTaskBriefs(currentEditor: CoreEditor, briefs: Map<string, TaskBrief>) {
  await nextTick()
  for (const element of currentEditor.view.dom.querySelectorAll<HTMLElement>('[data-task-link], [data-task-reference]')) {
    const taskId = element.dataset.taskId
    const brief = taskId ? briefs.get(taskId) : undefined
    if (!brief || !brief.accessible) {
      const label = brief?.deleted ? '该代办已删除' : '该代办不可访问'
      element.dataset.taskState = brief?.deleted ? 'deleted' : 'forbidden'
      element.title = label
      element.querySelector<HTMLElement>('[data-task-reference-title]')?.replaceChildren(label)
      element.querySelector<HTMLElement>('[data-task-reference-status]')?.replaceChildren('—')
      element.querySelector<HTMLElement>('[data-task-reference-meta]')?.replaceChildren('')
      continue
    }
    const done = brief.status === 'DONE'
    element.dataset.taskState = done ? 'done' : 'todo'
    element.title = `${brief.title ?? ''}${briefMeta(brief) ? `\n${briefMeta(brief)}` : ''}`
    element.querySelector<HTMLElement>('[data-task-reference-title]')?.replaceChildren(brief.title ?? '')
    element.querySelector<HTMLElement>('[data-task-reference-status]')?.replaceChildren(done ? '✓' : '○')
    element.querySelector<HTMLElement>('[data-task-reference-meta]')?.replaceChildren(briefMeta(brief))
  }
}

function applyRealtimeTaskChange(change: NonNullable<typeof realtime.lastTaskChange>) {
  const currentEditor = editor.value
  if (!currentEditor) return
  const brief = change.brief
  const cached = taskBriefCache.get(change.taskId)
  if (cached) {
    taskBriefCache.set(change.taskId, { ...cached, title: brief.title, status: brief.status, deleted: brief.deleted })
    taskBriefVersion.value += 1
  }
  for (const element of currentEditor.view.dom.querySelectorAll<HTMLElement>('[data-task-link], [data-task-reference]')) {
    if (element.dataset.taskId !== change.taskId) continue
    if (brief.deleted) {
      element.dataset.taskState = 'deleted'
      element.title = '该代办已删除'
      element.querySelector<HTMLElement>('[data-task-reference-title]')?.replaceChildren('该代办已删除')
      element.querySelector<HTMLElement>('[data-task-reference-status]')?.replaceChildren('—')
      element.querySelector<HTMLElement>('[data-task-reference-meta]')?.replaceChildren('')
      continue
    }
    const done = brief.status === 'DONE'
    element.dataset.taskState = done ? 'done' : 'todo'
    element.title = brief.title
    element.querySelector<HTMLElement>('[data-task-reference-title]')?.replaceChildren(brief.title)
    element.querySelector<HTMLElement>('[data-task-reference-status]')?.replaceChildren(done ? '✓' : '○')
  }
}

watch(() => realtime.lastTaskChange, (change) => {
  if (change) applyRealtimeTaskChange(change)
})

watch(() => realtime.reconnectGeneration, () => {
  taskIdsKey = ''
  void refreshTaskReferences()
})

async function copySelection() {
  const text = selectedText()
  if (text) await navigator.clipboard.writeText(text)
}

function uploadAndInsertImage(file: File) {
  void props.uploadFile(file).then((attachment) => {
    editor.value?.chain().focus().insertContent({
      type: 'image',
      attrs: { src: attachment.url, alt: attachment.originalName, attachmentId: attachment.id },
    }).run()
  })
}

/** 表格落点在文档末尾时补一个空段落，否则光标没有逃出表格的落点。 */
/** 表格落点在文档末尾时补一个空段落，否则光标没有逃出表格的落点。
 * 光标已经在表格内时，新表格插到当前表格之后（表格不能嵌套）。 */
function insertImportedTable(table: ImportedTable): boolean {
  const currentEditor = editor.value
  if (!currentEditor) return false
  const { selection } = currentEditor.state
  const $from = selection.$from
  let tableDepth = -1
  for (let depth = $from.depth; depth > 0; depth -= 1) {
    if ($from.node(depth).type.name === 'table') { tableDepth = depth; break }
  }
  const chain = currentEditor.chain().focus()
  let insertEnd = selection.to
  if (tableDepth > 0) {
    insertEnd = $from.after(tableDepth)
    chain.insertContentAt(insertEnd, table.json)
  } else {
    chain.insertContent(table.json)
  }
  if (insertEnd >= currentEditor.state.doc.content.size - 1) chain.insertContent({ type: 'paragraph' })
  chain.run()
  return true
}

function insertPastedTable(table: ImportedTable) {
  if (!insertImportedTable(table)) return
  if (importedTableTruncated(table.meta)) {
    showTaskFeedback(`表格较大，已截断为 ${table.meta.rows} 行 × ${table.meta.cols} 列`)
  }
}

function chooseSheet(data: SpreadsheetData): Promise<string | null> {
  if (data.sheets.length === 1) return Promise.resolve(data.sheets[0]?.name ?? null)
  if (!data.sheets.length) return Promise.resolve(null)
  sheetPickerSheets.value = data.sheets
  sheetPickerOpen.value = true
  return new Promise((resolve) => { sheetPickerResolve = resolve })
}

function resolveSheetPicker(sheetName: string | null) {
  sheetPickerOpen.value = false
  sheetPickerResolve?.(sheetName)
  sheetPickerResolve = null
}

async function importSpreadsheetIntoBody(load: () => Promise<SpreadsheetData>) {
  const currentEditor = editor.value
  if (!currentEditor || !collaborationContentReady.value) return
  showTaskFeedback('正在读取表格…')
  try {
    const data = await load()
    const sheetName = await chooseSheet(data)
    if (!sheetName) return
    const table = spreadsheetTable(data, sheetName)
    if (!table) {
      showTaskFeedback('表格内容为空，未插入')
      return
    }
    insertImportedTable(table)
    const size = `${table.meta.rows} 行 × ${table.meta.cols} 列`
    showTaskFeedback(importedTableTruncated(table.meta)
      ? `已导入「${sheetName}」：${size}（超出上限已截断，原表 ${table.meta.originalRows} 行 × ${table.meta.originalCols} 列）`
      : `已导入「${sheetName}」：${size}`)
  } catch (error) {
    showTaskFeedback(error instanceof Error ? error.message : '读取表格失败，请重试')
  }
}

/** 二进制原件照常上传为附件（原文以附件为准），表格内容只是快照；上传失败不阻塞插入。 */
function importSpreadsheetFile(file: File) {
  void props.uploadFile(file).catch(() => undefined)
  void importSpreadsheetIntoBody(() => readSpreadsheet(file))
}

async function importAttachmentAsTable(attachment: { url: string }) {
  await importSpreadsheetIntoBody(async () => {
    const response = await fetch(attachment.url)
    if (!response.ok) throw new Error('附件读取失败，请重试')
    return readSpreadsheetBuffer(await response.arrayBuffer())
  })
}

async function handleFiles(files: FileList | null) {
  if (!files || !collaborationContentReady.value) return
  let uploadedStandaloneFile = false
  const mode = fileUploadMode.value
  if (mode === 'replaceImage') {
    const file = files[0]
    const apply = pendingImageReplace
    pendingImageReplace = null
    if (file && apply && file.type.startsWith('image/')) {
      const attachment = await props.uploadFile(file)
      apply({ src: attachment.url, alt: attachment.originalName, attachmentId: attachment.id })
    }
    if (fileInput.value) fileInput.value.value = ''
    return
  }
  const insertImages = mode === 'embedded'
  for (const file of Array.from(files)) {
    if ((insertImages || mode === 'excel') && isSpreadsheetFile(file)) {
      importSpreadsheetFile(file)
      continue
    }
    const attachment = await props.uploadFile(file)
    if (mode === 'fileCard') {
      editor.value?.chain().focus().insertContent({
        type: 'fileCard',
        attrs: {
          attachmentId: attachment.id,
          url: attachment.url,
          name: attachment.originalName,
          size: attachment.size,
          mimeType: attachment.mimeType,
        },
      }).run()
    } else if (file.type.startsWith('image/') && insertImages) {
      editor.value?.chain().focus().insertContent({
        type: 'image',
        attrs: { src: attachment.url, alt: attachment.originalName, attachmentId: attachment.id },
      }).run()
    } else {
      uploadedStandaloneFile = true
    }
  }
  if (uploadedStandaloneFile) attachmentPanelOpen.value = true
  if (fileInput.value) fileInput.value.value = ''
}

function openFilePicker(mode: 'embedded' | 'standalone' | 'excel' | 'fileCard' | 'replaceImage') {
  if (!collaborationContentReady.value) return
  fileUploadMode.value = mode
  fileInput.value?.click()
}

function formatSize(size: number): string {
  if (size < 1024) return `${size} B`
  if (size < 1024 * 1024) return `${(size / 1024).toFixed(1)} KB`
  return `${(size / 1024 / 1024).toFixed(1)} MB`
}

const folderMenuOpen = ref(false)
const folderMenuHost = ref<HTMLElement | null>(null)
useClickOutside(folderMenuHost, folderMenuOpen, () => { folderMenuOpen.value = false })

const flatFolderOptions = computed(() => {
  const result: Array<{ folder: Folder; depth: number }> = []
  const visit = (parentId: string | null, depth: number) => {
    props.folders.filter((item) => item.parentId === parentId).forEach((folder) => {
      result.push({ folder, depth })
      visit(folder.id, depth + 1)
    })
  }
  visit(null, 0)
  return result
})

const folderBreadcrumbLabel = computed(() => {
  if (!folderId.value) return '未归档'
  const path: string[] = []
  let currentId: string | null = folderId.value
  const visited = new Set<string>()
  while (currentId && !visited.has(currentId)) {
    visited.add(currentId)
    const found = props.folders.find((item) => item.id === currentId)
    if (!found) break
    path.unshift(found.name)
    currentId = found.parentId
  }
  return path.length ? path.join(' › ') : '未归档'
})

function selectMoveFolder(targetId: string | null) {
  folderId.value = targetId
  folderMenuOpen.value = false
  moveFolder()
}

function goHistory(delta: -1 | 1) {
  window.history.go(delta)
}

const knowledgeActionLabel = computed(() => {
  if (props.knowledgeState === 'published') return '申请更新团队版本'
  if (props.knowledgeState === 'update-draft') return '提交更新申请'
  if (props.knowledgeState === 'update-needs-revision') return '重新提交更新申请'
  if (props.knowledgeState === 'update-pending') return '更新审核中'
  return '发布到团队知识库'
})

const livePlainText = computed(() => {
  const currentEditor = editor.value
  if (currentEditor && editorContent.value) return currentEditor.getText({ blockSeparator: '\n' })
  return props.note?.plainText ?? ''
})

const noteMetaStats = computed(() => {
  const { count, minutes } = countWords(livePlainText.value)
  const saved = formatLastSavedAt(lastSavedAt.value)
  if (!count) return saved
  return `${saved} · ${count} 字词 · 约 ${minutes} 分钟`
})

const linkedTaskStats = computed(() => {
  void editorContent.value
  void taskBriefVersion.value
  const briefs = [...taskBriefCache.values()].filter((item) => item.accessible && !item.deleted)
  const total = briefs.length
  const done = briefs.filter((item) => item.status === 'DONE').length
  return { total, done }
})

interface OutlineHeading {
  id: string
  text: string
  level: number
  index: number
  pos: number
}

const outlineHeadings = ref<OutlineHeading[]>([])
const activeOutlineIndex = ref(0)
const outlineScrollProgress = ref(0)

function refreshOutline() {
  const currentEditor = editor.value
  if (!currentEditor) {
    outlineHeadings.value = []
    return
  }
  const items: OutlineHeading[] = []
  let headingIndex = 0
  currentEditor.state.doc.descendants((node, pos) => {
    if (node.type.name === 'heading') {
      const text = node.textContent.trim()
      if (text) {
        const level = Math.max(0, Math.min(3, Number(node.attrs.level ?? 1) - 1))
        items.push({ id: `h-${headingIndex}`, text, level, index: headingIndex, pos })
      }
      headingIndex += 1
    }
  })
  outlineHeadings.value = items
  if (activeOutlineIndex.value >= items.length) activeOutlineIndex.value = 0
  syncActiveOutlineFromScroll()
}

function syncActiveOutlineFromScroll() {
  if (outlineMode.value === 'off' || !outlineHeadings.value.length) return
  const container = scrollAreaRef.value
  const dom = editor.value?.view.dom
  if (!container) return
  const maxScroll = Math.max(1, container.scrollHeight - container.clientHeight)
  outlineScrollProgress.value = Math.max(0, Math.min(1, container.scrollTop / maxScroll))
  if (!dom) return
  const headings = dom.querySelectorAll<HTMLElement>('h1, h2, h3, h4, h5, h6')
  const focusLine = container.getBoundingClientRect().top + 96
  let active = outlineHeadings.value[0]?.index ?? 0
  for (const item of outlineHeadings.value) {
    const el = headings[item.index]
    if (!el) continue
    if (el.getBoundingClientRect().top <= focusLine) active = item.index
    else break
  }
  activeOutlineIndex.value = active
}

function scheduleOutlineScrollSync() {
  if (outlineMode.value === 'off' || !outlineHeadings.value.length || outlineScrollFrame) return
  outlineScrollFrame = requestAnimationFrame(() => {
    outlineScrollFrame = 0
    syncActiveOutlineFromScroll()
  })
}

function scrollToOutlineHeading(item: OutlineHeading) {
  const ed = editor.value
  const dom = ed?.view.dom
  if (!ed || !dom) return
  // Auto-expand any folded section that contains this heading.
  ed.view.dispatch(revealSection(ed.state.tr, item.pos).setMeta('addToHistory', false))
  const headings = dom.querySelectorAll<HTMLElement>('h1, h2, h3, h4, h5, h6')
  const target = headings[item.index]
  if (!target) return
  activeOutlineIndex.value = item.index
  target.scrollIntoView({ behavior: 'smooth', block: 'start' })
  target.classList.remove('wf-outline-jump-flash')
  void target.offsetWidth
  target.classList.add('wf-outline-jump-flash')
  window.clearTimeout(outlineJumpTimer)
  outlineJumpTimer = window.setTimeout(() => target.classList.remove('wf-outline-jump-flash'), 950)
}

type ReadingWidth = 'standard' | 'wide' | 'full'
type ReadingSize = 'compact' | 'standard' | 'comfortable'
type ReadingFont = 'system' | 'serif' | 'mono'
type OutlineMode = 'off' | 'mini' | 'fixed'

const READING_PREFS_KEY = 'workfollow-note-reading-prefs-v1'

function loadReadingPrefs() {
  try {
    const raw = localStorage.getItem(READING_PREFS_KEY)
    if (raw) {
      return JSON.parse(raw) as Partial<{
        width: ReadingWidth
        size: ReadingSize
        font: ReadingFont
        showToolbar: boolean
        showOutline: boolean
        outlineMode: OutlineMode
        focusMode: boolean
        typewriter: boolean
      }>
    }
  } catch {
    // Ignore malformed localStorage state.
  }
  return {}
}

const initialPrefs = loadReadingPrefs()
const readingWidth = ref<ReadingWidth>(initialPrefs.width ?? 'standard')
const readingSize = ref<ReadingSize>(initialPrefs.size ?? 'standard')
const readingFont = ref<ReadingFont>(initialPrefs.font ?? 'system')
const showFormatToolbar = ref<boolean>(initialPrefs.showToolbar ?? true)
const outlineMode = ref<OutlineMode>(initialPrefs.outlineMode ?? (initialPrefs.showOutline ? 'mini' : 'off'))
const readingFocusMode = ref<boolean>(initialPrefs.focusMode ?? false)
const readingTypewriter = ref<boolean>(initialPrefs.typewriter ?? false)
const readingSettingsOpen = ref(false)
const readingSettingsHost = ref<HTMLElement | null>(null)
useClickOutside(readingSettingsHost, readingSettingsOpen, () => { readingSettingsOpen.value = false })

watch(readingFocusMode, (enabled) => {
  if (editor.value && !editor.value.isDestroyed) {
    setParagraphFocusMode(editor.value.view, enabled)
  }
})

watch(
  [readingWidth, readingSize, readingFont, showFormatToolbar, outlineMode, readingFocusMode, readingTypewriter],
  ([width, size, font, showToolbar, outline, focusMode, typewriter]) => {
    try {
      localStorage.setItem(READING_PREFS_KEY, JSON.stringify({
        width,
        size,
        font,
        showToolbar,
        showOutline: outline !== 'off',
        outlineMode: outline,
        focusMode,
        typewriter,
      }))
    } catch {
      // Ignore quota errors.
    }
  },
)

watch([editor, editorContent], () => {
  void nextTick(refreshOutline)
}, { immediate: true })

watch(outlineMode, (mode) => {
  if (mode !== 'off') void nextTick(syncActiveOutlineFromScroll)
})

onMounted(() => {
  window.addEventListener('keydown', handleEscapeKeydown)
  window.setTimeout(() => { void focusSourceBlock() }, 900)
})

onBeforeUnmount(() => {
  imeGuard.destroy()
  plainPaste.destroy()
  cancelAnimationFrame(typewriterFrame)
  cancelAnimationFrame(outlineScrollFrame)
  window.clearTimeout(outlineJumpTimer)
  window.clearTimeout(collaborationConnectTimer)
  window.clearTimeout(contentSnapshotTimer)
  window.clearTimeout(slashDetectTimer)
  window.clearTimeout(taskHydrateTimer)
  window.removeEventListener('keydown', handleEscapeKeydown)
  flushCollaboration()
  disposeNoteCollaboration()
})
</script>

<template>
  <section class="notes-column editor-column">
    <div
      class="note-editor-surface is-native-editor"
      :class="{ 'note-editor-immersive': immersive, 'is-focus-mode': readingFocusMode && !sourceModeActive }"
      :data-reading-width="readingWidth"
      :data-reading-size="readingSize"
      :data-reading-font="readingFont"
    >
    <div v-if="!note" class="editor-empty"><span><IconNotebook :size="28" /></span><strong>选择或创建一篇笔记</strong><p>正文、图片和附件会自动保存到本地。</p></div>
    <template v-else>
      <header class="note-native-topbar">
        <div class="note-native-topbar-left">
          <button
            v-if="immersive"
            type="button"
            class="wf-topbar-pill"
            title="退出沉浸写作 (⌘⇧F)"
            @click="emit('toggleImmersive')"
          >
            <IconArrowsMinimize :size="13" /><span>退出沉浸</span>
          </button>
          <div class="note-native-history-nav">
            <button type="button" class="note-native-icon-btn" aria-label="上一篇" title="返回上一页" @click="goHistory(-1)"><IconChevronLeft :size="15" /></button>
            <button type="button" class="note-native-icon-btn" aria-label="下一篇" title="前进下一页" @click="goHistory(1)"><IconChevronRight :size="15" /></button>
          </div>
          <div ref="folderMenuHost" class="note-native-breadcrumb-host" @click.stop>
            <button
              type="button"
              class="note-native-breadcrumb-btn"
              aria-haspopup="menu"
              :aria-expanded="folderMenuOpen"
              title="点击切换所属文件夹"
              @click="folderMenuOpen = !folderMenuOpen"
            >
              <span class="note-native-breadcrumb-text">{{ folderBreadcrumbLabel }}</span>
              <IconChevronDown :size="12" />
            </button>
            <div v-if="folderMenuOpen" class="note-native-popover-menu" role="menu" aria-label="移动到文件夹">
              <div class="note-native-popover-title">移动到文件夹</div>
              <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: folderId === null }" @click="selectMoveFolder(null)">
                <IconInbox :size="14" /><span>未归档</span>
              </button>
              <span v-if="flatFolderOptions.length" class="note-native-popover-sep" aria-hidden="true" />
              <button
                v-for="option in flatFolderOptions"
                :key="option.folder.id"
                type="button"
                role="menuitem"
                class="note-native-popover-item"
                :class="{ selected: folderId === option.folder.id }"
                @click="selectMoveFolder(option.folder.id)"
              >
                <IconFolder :size="14" />
                <span>{{ '  '.repeat(Math.min(option.depth, 4)) }}{{ option.folder.name }}</span>
              </button>
            </div>
          </div>
          <span v-if="knowledgeState === 'update-draft' || knowledgeState === 'update-pending' || knowledgeState === 'update-needs-revision'" class="note-native-knowledge-badge">
            更新：{{ knowledgeTargetTitle ?? '团队知识' }}
          </span>
        </div>

        <div class="note-native-topbar-right">
          <button
            v-if="sourceModeActive"
            type="button"
            class="wf-topbar-pill"
            title="退出 Markdown 源码模式 (⌘/)"
            @click="toggleSourceMode"
          >
            <IconFileText :size="13" /><span>返回编辑</span>
          </button>
          <button
            type="button"
            class="note-native-icon-btn"
            aria-label="页内查找替换"
            title="页内查找替换 (⌘F)"
            :disabled="sourceModeActive"
            @click="findBar?.open(false)"
          >
            <IconSearch :size="15" />
          </button>
          <span
            v-if="linkedTaskStats.total > 0"
            class="note-native-task-pill"
            :class="{ 'all-done': linkedTaskStats.done === linkedTaskStats.total }"
            :title="`关联待办已完成 ${linkedTaskStats.done}/${linkedTaskStats.total}`"
          >
            <IconListCheck :size="13" />
            <span>{{ linkedTaskStats.done }}/{{ linkedTaskStats.total }}</span>
          </span>
          <button
            type="button"
            class="note-native-icon-btn note-native-star-btn"
            :class="{ 'is-starred': note.isFavorite }"
            :aria-label="note.isFavorite ? '取消星标' : '设为星标'"
            :title="note.isFavorite ? '取消星标' : '设为星标'"
            @click="emit('favorite', !note.isFavorite)"
          >
            <IconStarFilled v-if="note.isFavorite" :size="15" />
            <IconStar v-else :size="15" />
          </button>
          <div ref="readingSettingsHost" class="note-native-reading-host" @click.stop>
            <button
              type="button"
              class="note-native-icon-btn"
              :class="{ active: readingSettingsOpen }"
              aria-label="阅读排版"
              title="阅读排版"
              aria-haspopup="dialog"
              :aria-expanded="readingSettingsOpen"
              @click="readingSettingsOpen = !readingSettingsOpen; moreOpen = false"
            >
              <IconTypography :size="15" />
            </button>
            <section v-if="readingSettingsOpen" class="note-native-reading-panel" role="dialog" aria-label="阅读排版设置">
              <div class="note-native-reading-heading">页面排版</div>
              <div class="note-native-reading-row">
                <span>画布宽度</span>
                <div class="note-native-segment">
                  <button type="button" :class="{ active: readingWidth === 'standard' }" @click="readingWidth = 'standard'">标准</button>
                  <button type="button" :class="{ active: readingWidth === 'wide' }" @click="readingWidth = 'wide'">宽屏</button>
                  <button type="button" :class="{ active: readingWidth === 'full' }" @click="readingWidth = 'full'">撑满</button>
                </div>
              </div>
              <div class="note-native-reading-row">
                <span>正文字号</span>
                <div class="note-native-segment">
                  <button type="button" :class="{ active: readingSize === 'compact' }" @click="readingSize = 'compact'">紧凑</button>
                  <button type="button" :class="{ active: readingSize === 'standard' }" @click="readingSize = 'standard'">标准</button>
                  <button type="button" :class="{ active: readingSize === 'comfortable' }" @click="readingSize = 'comfortable'">舒适</button>
                </div>
              </div>
              <div class="note-native-reading-row">
                <span>字体</span>
                <div class="note-native-segment">
                  <button type="button" :class="{ active: readingFont === 'system' }" @click="readingFont = 'system'">系统</button>
                  <button type="button" :class="{ active: readingFont === 'serif' }" @click="readingFont = 'serif'">衬线</button>
                  <button type="button" :class="{ active: readingFont === 'mono' }" @click="readingFont = 'mono'">等宽</button>
                </div>
              </div>
              <span class="note-native-popover-sep" aria-hidden="true" />
              <div class="note-native-reading-heading">写作模式</div>
              <div class="note-native-reading-row">
                <span>文档大纲</span>
                <div class="note-native-segment">
                  <button type="button" :class="{ active: outlineMode === 'off' }" @click="outlineMode = 'off'">关闭</button>
                  <button type="button" :class="{ active: outlineMode === 'mini' }" @click="outlineMode = 'mini'">迷你</button>
                  <button type="button" :class="{ active: outlineMode === 'fixed' }" @click="outlineMode = 'fixed'">侧栏</button>
                </div>
              </div>
              <label class="note-native-reading-toggle">
                <span>格式工具栏</span>
                <input v-model="showFormatToolbar" type="checkbox" />
              </label>
              <label class="note-native-reading-toggle">
                <span>沉浸写作 (⌘⇧F)</span>
                <input :checked="Boolean(immersive)" type="checkbox" @change="emit('toggleImmersive')" />
              </label>
              <label class="note-native-reading-toggle">
                <span>段落聚焦</span>
                <input v-model="readingFocusMode" type="checkbox" />
              </label>
              <label class="note-native-reading-toggle">
                <span>打字机居中</span>
                <input v-model="readingTypewriter" type="checkbox" />
              </label>
            </section>
          </div>
          <div ref="moreHost" class="note-more-host">
            <button type="button" class="note-native-icon-btn" aria-label="更多笔记操作" title="更多笔记操作" @click="moreOpen = !moreOpen; readingSettingsOpen = false"><IconDots :size="16" /></button>
            <section v-if="moreOpen" class="note-more-menu">
              <button type="button" @click="readingSettingsOpen = true; moreOpen = false"><IconTypography :size="15" />阅读排版…</button>
              <button type="button" @click="findBar?.open(true); moreOpen = false"><IconSearch :size="15" />查找与替换 (⌘F)</button>
              <button type="button" @click="toggleSourceMode(); moreOpen = false"><IconCode :size="15" />{{ sourceModeActive ? '返回富文本编辑' : 'Markdown 源码 (⌘/)' }}</button>
              <span />
              <button v-if="collaboration" type="button" @click="emit('share'); moreOpen = false"><IconShare :size="15" />分享</button>
              <button type="button" @click="emit('favorite', !note?.isFavorite); moreOpen = false"><IconStar :size="15" />{{ note?.isFavorite ? '取消星标' : '设为星标' }}</button>
              <button type="button" @click="emit('duplicate', note); moreOpen = false"><IconCopy :size="15" />复制笔记</button>
              <button type="button" @click="blockOverlay?.copyBlocksAsMarkdown(); moreOpen = false"><IconMarkdown :size="15" />复制为 Markdown</button>
              <button type="button" @click="requestSaveAsTemplate(); moreOpen = false"><IconBookmark :size="15" />保存为模板</button>
              <span />
              <button type="button" @click="emit('export', note); moreOpen = false"><IconDownload :size="15" />导出 Markdown</button>
              <button type="button" @click="void exportCurrentAsHtml(); moreOpen = false"><IconFileCode :size="15" />导出独立 HTML</button>
              <button type="button" @click="void printCurrentAsPdf(); moreOpen = false"><IconPrinter :size="15" />打印 / 导出 PDF</button>
              <button v-if="collaboration" type="button" :disabled="knowledgeState === 'update-pending'" @click="emit('publish'); moreOpen = false"><IconBook :size="15" />{{ knowledgeActionLabel }}</button>
              <span />
              <button class="danger-text" type="button" @click="emit('remove'); moreOpen = false">删除笔记</button>
            </section>
          </div>
        </div>
      </header>

      <div v-if="showFormatToolbar && !sourceModeActive" class="note-native-toolbar-slot">
        <RichTextToolbar
          :editor="editor"
          :disabled="!collaborationContentReady"
          attachment
          diagram
          native-style
          @link="setLink"
          @attachment="openFilePicker('embedded')"
          @file-card="openFilePicker('fileCard')"
          @diagram="openDiagramEditor(null, (payload) => { editor?.chain().focus().insertContent(payload).run() })"
        />
      </div>
      <EditorFindReplaceBar ref="findBar" :editor="editor" />
      <input ref="fileInput" class="sr-only" type="file" multiple :accept="fileAccept" @change="handleFiles(($event.target as HTMLInputElement).files)" />

      <EditorSourceMode
        v-if="sourceModeActive"
        ref="sourceModeRef"
        :editor="editor"
        @register="registerSourceModeApi"
        @close="sourceModeActive = false"
      />

      <div v-show="!sourceModeActive" class="note-native-scroll-shell" :class="{ 'has-fixed-outline': outlineMode === 'fixed' && outlineHeadings.length > 0 }">
        <nav
          v-if="outlineMode !== 'off' && outlineHeadings.length > 0"
          class="note-native-outline"
          :class="{ 'is-fixed-outline': outlineMode === 'fixed' }"
          aria-label="文档大纲"
        >
          <div class="wf-outline-header">
            <span class="wf-outline-title">目录 · {{ outlineHeadings.length }}</span>
            <div class="wf-outline-progress">
              <div class="wf-outline-progress-fill" :style="{ transform: `scaleX(${outlineScrollProgress.toFixed(4)})` }" />
            </div>
          </div>
          <button
            v-for="heading in outlineHeadings"
            :key="heading.id"
            type="button"
            class="note-native-outline-item"
            :class="{ active: activeOutlineIndex === heading.index }"
            :style="{ '--level': heading.level }"
            :title="heading.text"
            @click="scrollToOutlineHeading(heading)"
          >
            <span>{{ heading.text }}</span>
          </button>
        </nav>

        <div ref="scrollAreaRef" class="note-native-scroll-area" @scroll.passive="scheduleOutlineScrollSync" @mousedown="onScrollAreaMouseDown">
          <div class="note-native-canvas">
            <input
              v-model="title"
              class="note-title-input note-native-title-input"
              aria-label="笔记标题"
              placeholder="未命名笔记"
              maxlength="500"
              :readonly="!collaborationContentReady"
              @input="onTitleInput"
              @blur="commitCollaborativeTitle"
              @keydown.enter.prevent="focusBodyStart"
            />
            <div class="note-native-meta-strip">
              <span aria-live="polite">{{ noteMetaStats }}</span>
              <span v-if="collaborationSession" class="note-native-sync-dot" :class="collaborationStatus" role="status" :title="collaborationStatusLabel">{{ collaborationStatusLabel }}</span>
            </div>
            <div class="selection-menu-host">
              <BubbleMenu v-if="editor" :key="`bubble-${editorMountKey}`" :editor="editor" :tippy-options="bubbleMenuOptions" class="selection-menu">
                <button type="button" :class="{ active: editor.isActive('bold') }" title="粗体" aria-label="粗体" @mousedown.prevent @click="editor.chain().focus().toggleBold().run()"><strong>B</strong></button>
                <button type="button" :class="{ active: editor.isActive('italic') }" title="斜体" aria-label="斜体" @mousedown.prevent @click="editor.chain().focus().toggleItalic().run()"><em>I</em></button>
                <button type="button" :class="{ active: editor.isActive('underline') }" title="下划线" aria-label="下划线" @mousedown.prevent @click="editor.chain().focus().toggleUnderline().run()"><u>U</u></button>
                <button type="button" :class="{ active: editor.isActive('strike') }" title="删除线" aria-label="删除线" @mousedown.prevent @click="editor.chain().focus().toggleStrike().run()"><s>S</s></button>
                <button type="button" :class="{ active: editor.isActive('code') }" title="行内代码" aria-label="行内代码" @mousedown.prevent @click="editor.chain().focus().toggleCode().run()"><code>&lt;/&gt;</code></button>
                <div class="wf-bubble-color-host">
                  <button type="button" :class="{ active: Boolean(bubbleCurrentTone('textStyle') || bubbleCurrentHex('textStyle')) }" title="文字颜色" aria-label="文字颜色" @mousedown.prevent @click="bubbleColorMenu = bubbleColorMenu === 'ink' ? null : 'ink'"><strong>A</strong></button>
                  <div v-if="bubbleColorMenu === 'ink'" class="wf-bubble-palette-pop">
                    <EditorColorPalette axis="ink" label="文字颜色" allow-hex recent-actions :current-tone="bubbleCurrentTone('textStyle')" :current-hex="bubbleCurrentHex('textStyle')" @select="applyBubbleInk" />
                  </div>
                </div>
                <div class="wf-bubble-color-host">
                  <button type="button" :class="{ active: editor.isActive('highlight') }" title="背景高亮" aria-label="背景高亮" @mousedown.prevent @click="bubbleColorMenu = bubbleColorMenu === 'highlight' ? null : 'highlight'"><IconHighlight :size="14" /></button>
                  <div v-if="bubbleColorMenu === 'highlight'" class="wf-bubble-palette-pop">
                    <EditorColorPalette axis="highlight" label="背景高亮" allow-hex recent-actions :current-tone="bubbleCurrentTone('highlight')" :current-hex="bubbleCurrentHex('highlight')" @select="applyBubbleHighlight" />
                  </div>
                </div>
                <button type="button" :class="{ active: editor.isActive('link') }" title="链接" aria-label="链接" @mousedown.prevent @click="setLink(($event.currentTarget as HTMLElement).getBoundingClientRect())"><IconLink :size="14" /></button>
                <span class="selection-menu-sep" aria-hidden="true" />
                <button type="button" @mousedown.prevent @click="createTodoFromSelection">创建代办</button>
                <button type="button" @mousedown.prevent @click="copySelection">复制</button>
              </BubbleMenu>
            </div>
            <RichTextDocument
              v-if="!editor"
              :key="`fallback-${note.id}`"
              class="note-editor-collaboration-fallback"
              :model-value="editorContent ?? note.contentJson"
              :editable="false"
            />
            <EditorContent v-else :key="`editor-${editorMountKey}`" class="tiptap-editor" :editor="editor" />

            <section v-if="backlinks.length > 0" class="note-native-bottom-section wf-backlinks-section">
              <div class="note-native-bottom-header">
                <button type="button" class="note-native-bottom-toggle" :class="{ open: backlinksOpen }" :aria-expanded="backlinksOpen" @click="backlinksOpen = !backlinksOpen">
                  <IconChevronRight :size="13" />
                  <span>被引用（{{ backlinks.length }}）</span>
                </button>
              </div>
              <div v-if="backlinksOpen" class="wf-backlinks-list">
                <button
                  v-for="item in backlinks"
                  :key="`${item.kind}-${item.id}`"
                  type="button"
                  class="wf-backlink-row"
                  @click="item.kind === 'task' ? emit('openTask', item.id) : emit('openNote', item.id, item.blockId, item.kind === 'knowledge' ? 'knowledge' : 'note')"
                >
                  <IconListCheck v-if="item.kind === 'task'" :size="14" />
                  <IconFileText v-else :size="14" />
                  <span class="wf-backlink-title">{{ item.title }}</span>
                  <small class="wf-backlink-loc">{{ item.location }}</small>
                </button>
              </div>
            </section>

            <section v-if="visibleAttachments.length > 0" class="note-native-bottom-section">
              <div class="note-native-bottom-header">
                <button type="button" class="note-native-bottom-toggle" :class="{ open: attachmentPanelOpen }" :aria-expanded="attachmentPanelOpen" aria-controls="note-file-attachments" @click="attachmentPanelOpen = !attachmentPanelOpen">
                  <IconChevronRight :size="13" />
                  <span>文件附件（{{ visibleAttachments.length }}）</span>
                </button>
                <button type="button" class="note-native-bottom-upload" @click="openFilePicker('standalone')"><IconPlus :size="13" />上传文件</button>
              </div>
              <div v-if="attachmentPanelOpen" id="note-file-attachments" class="note-native-bottom-body">
                <div v-if="visibleAttachments.length" class="attachment-list">
                  <article v-for="attachment in visibleAttachments" :key="attachment.id">
                    <span class="attachment-icon"><IconFile :size="17" /></span>
                    <a :href="attachment.url" target="_blank" rel="noopener noreferrer"><strong>{{ attachment.originalName }}</strong><small>{{ formatSize(attachment.size) }}</small></a>
                    <button v-if="isSpreadsheetName(attachment.originalName)" type="button" class="attachment-import-button" @click="importAttachmentAsTable(attachment)">插入为表格</button>
                    <button type="button" aria-label="删除附件" @click="emit('deleteAttachment', attachment)"><IconTrash :size="16" /></button>
                  </article>
                </div>
                <p v-else class="note-native-bottom-hint">正文图片只在正文中展示；这里用于管理 PDF、DOCX、Markdown 和文本文件。</p>
              </div>
            </section>
          </div>
        </div>
      </div>

      <span v-if="taskFeedback" class="note-task-feedback" role="status">{{ taskFeedback }}</span>
      <EditorSlashMenu :commands="slash.filteredCommands.value" :active-index="slash.activeIndex.value" :position="slash.position.value" :open="slash.open.value" :query="slash.query.value" id-prefix="note-slash-command" @select="insertSlashBlock" @hover="slash.activeIndex.value = $event" />
      <EditorLinkPopover ref="linkDialog" :editor="() => editor" />
      <EditorTableFloatingMenu :editor="editor" :scroll-container="scrollAreaRef" />
      <EditorBlockOverlay
        ref="blockOverlay"
        :editor="editor"
        :scroll-container="scrollAreaRef"
        :note-id="note?.id ?? null"
        :allow-create-task="true"
        @open-note="(id, blockId, kind) => emit('openNote', id, blockId, kind)"
        @open-task="(id) => emit('openTask', id)"
        @open-link="(anchor) => setLink(anchor as DOMRect | undefined)"
        @create-task-from-selection="createTodoFromSelection"
        @feedback="showTaskFeedback"
      />
      <EditorSheetPickerDialog :open="sheetPickerOpen" :sheets="sheetPickerSheets" @select="resolveSheetPicker($event)" @close="resolveSheetPicker(null)" />
      <DrawioEditorModal ref="drawioModal" />
      <DiagramConflictConfirm ref="diagramConflict" />
      <TodoDialog
        :open="taskDialogOpen"
        :initial-title="taskInitialTitle"
        :members="taskMembers ?? []"
        :team-id="taskTeamId"
        :current-user-id="currentUserId"
        :can-assign="canAssignTasks"
        :initial-due-at="null"
        @close="taskDialogOpen = false"
        @save="saveLinkedTask"
        @open-source="() => undefined"
      />
      <TaskSearchDialog :open="taskSearchOpen" @close="taskSearchOpen = false" @select="linkExistingTask" />
    </template>
    </div>
  </section>
</template>
