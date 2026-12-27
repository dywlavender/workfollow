<script setup lang="ts">
import Collaboration from '@tiptap/extension-collaboration'
import { Editor as TiptapEditor, EditorContent } from '@tiptap/vue-3'
import type { Editor as CoreEditor } from '@tiptap/core'
import * as Y from 'yjs'
import { computed, onBeforeUnmount, reactive, ref, shallowRef, watch } from 'vue'

import EditorBlockOverlay from '@/components/editor/EditorBlockOverlay.vue'
import EditorFindReplaceBar from '@/components/editor/EditorFindReplaceBar.vue'
import EditorLinkPopover from '@/components/editor/EditorLinkPopover.vue'
import EditorSlashMenu from '@/components/editor/EditorSlashMenu.vue'
import EditorTableFloatingMenu from '@/components/editor/EditorTableFloatingMenu.vue'
import DiagramConflictConfirm from '@/components/editor/DiagramConflictConfirm.vue'
import DrawioEditorModal from '@/components/editor/DrawioEditorModal.vue'
import RichTextToolbar from '@/components/RichTextToolbar.vue'
import { EDITOR_TONES, latestRecentColor } from '@/modules/editor/colors'
import { CollaborationInitializationError, initializeCollaborativeField } from '@/modules/editor/collaborationInitialization'
import { createDiagramEditorHandler } from '@/modules/editor/diagramEditor'
import { createDiagramPresenceBridge, type AwarenessLike, type DiagramPresenceBridge } from '@/modules/editor/diagramPresence'
import {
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
import { looksLikeMarkdown } from '@/modules/editor/markdownDetect'
import {
  applyCommonSlashCommand,
  workFollowSlashCommands,
  type WorkFollowSlashCommand,
} from '@/modules/editor/slashCommands'
import { useSlashMenu } from '@/modules/editor/slashMenu'
import { collapseAllEmptyParagraphs, createWorkFollowEditorExtensions } from '@/modules/editor/tiptap'
import { tableFromHtml, tableFromTsv } from '@/modules/editor/tablePaste'

const props = withDefaults(defineProps<{
  document?: Y.Doc | null
  modelValue?: Record<string, unknown> | null
  initialContent?: Record<string, unknown> | null
  editable?: boolean
  placeholder?: string
  slashMenu?: boolean
  seedReady?: boolean
  seedDocument?: boolean
  collaborationDocumentName?: string | null
  uploadImage?: ((file: File) => Promise<{ url: string; originalName: string; id: string }>) | null
  uploadFile?: ((file: File) => Promise<{ id: string }>) | null
  diagramAwareness?: AwarenessLike | null
  nativeToolbar?: boolean
  dockedToolbar?: boolean
}>(), {
  document: null,
  modelValue: null,
  initialContent: null,
  editable: false,
  placeholder: '输入内容，或输入 / 插入格式…',
  slashMenu: false,
  seedReady: false,
  seedDocument: true,
  collaborationDocumentName: null,
  uploadImage: null,
  uploadFile: null,
  diagramAwareness: null,
  nativeToolbar: false,
  dockedToolbar: false,
})

const emit = defineEmits<{
  'update:modelValue': [value: Record<string, unknown>]
  'update:plainText': [value: string]
  ready: []
  initializationError: [message: string]
}>()

const emptyDocument = { type: 'doc', content: [{ type: 'paragraph' }] }
const collaborative = computed(() => props.document != null)
const snapshotDelay = computed(() => (collaborative.value ? 150 : 250))

const editor = shallowRef<TiptapEditor | null>(null)
const bodyReady = ref(!props.collaborationDocumentName || !props.seedDocument)
const scrollContainerRef = ref<HTMLElement | null>(null)
const rootContainerRef = ref<HTMLElement | null>(null)
const imeGuard = createImeGuard()
const plainPaste = createPlainPasteTracker()

let snapshotTimer: number | undefined
let slashDetectTimer: number | undefined
let applyingExternalDocument = false
let lastEmittedDocument: Record<string, unknown> | null = props.modelValue
let initializationPromise: Promise<boolean> = Promise.resolve(bodyReady.value)
let initializationGeneration = 0

const slashCommands = computed(() => workFollowSlashCommands.filter((command) => {
  if (command.noteOnly || command.type === 'attachment' || command.type === 'fileCard' || command.type === 'importExcel') return false
  if (command.type === 'diagram' && !props.uploadFile && !props.uploadImage) return false
  return true
}))

const slash = useSlashMenu({
  commands: () => slashCommands.value,
  idPrefix: 'rich-text-slash-command',
  enabled: () => Boolean(props.slashMenu && props.editable),
})

const linkPopover = ref<InstanceType<typeof EditorLinkPopover> | null>(null)
const findBar = ref<InstanceType<typeof EditorFindReplaceBar> | null>(null)
const blockOverlay = ref<InstanceType<typeof EditorBlockOverlay> | null>(null)
const drawioModal = ref<InstanceType<typeof DrawioEditorModal> | null>(null)
const diagramConflict = ref<InstanceType<typeof DiagramConflictConfirm> | null>(null)
const diagramEditingPresence = reactive<Record<string, { userName: string }>>({})
const diagramPresenceBridge = shallowRef<DiagramPresenceBridge | null>(null)
const diagramNotice = ref('')
let diagramNoticeTimer: number | undefined

function showDiagramNotice(message: string) {
  diagramNotice.value = message
  if (diagramNoticeTimer !== undefined) window.clearTimeout(diagramNoticeTimer)
  diagramNoticeTimer = window.setTimeout(() => { if (diagramNotice.value === message) diagramNotice.value = '' }, 1800)
}

function openDiagramEditor(attrs: Record<string, unknown>, applyUpdate: (next: Record<string, unknown>) => void) {
  void createDiagramEditorHandler({
    uploadFile: (file) => {
      const upload = props.uploadFile ?? props.uploadImage
      if (!upload) return Promise.reject(new Error('当前视图不支持新建流程图'))
      return upload(file)
    },
    openModal: (options) => drawioModal.value?.open(options, { onSave: options.onSave }) ?? Promise.resolve(null),
    feedback: showDiagramNotice,
    confirm: (message, options) => diagramConflict.value?.ask(message, options) ?? Promise.resolve(false),
    onEditingChange: (sourceId) => diagramPresenceBridge.value?.setLocalEditing(sourceId),
    editingPeer: (sourceId) => diagramEditingPresence[sourceId] ?? null,
  })(attrs, applyUpdate)
}

function setLink(anchor?: DOMRect) {
  linkPopover.value?.open(anchor)
}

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

function emitSnapshot(currentEditor: CoreEditor | null = editor.value) {
  if (!currentEditor) return
  const snapshot = currentEditor.getJSON() as Record<string, unknown>
  lastEmittedDocument = snapshot
  emit('update:modelValue', snapshot)
  emit('update:plainText', currentEditor.getText())
}

function scheduleSnapshot(currentEditor: CoreEditor) {
  if (snapshotTimer !== undefined) window.clearTimeout(snapshotTimer)
  snapshotTimer = window.setTimeout(() => {
    if (editor.value === currentEditor) emitSnapshot(currentEditor)
    snapshotTimer = undefined
  }, snapshotDelay.value)
}

function insertSlashBlock(type: WorkFollowSlashCommand) {
  const currentEditor = editor.value
  if (!currentEditor) return

  const chain = currentEditor.chain().focus()
  slash.deleteRange(chain, currentEditor.state.selection.from)
  chain.run()
  slash.close()

  if (type === 'link') {
    setLink()
    return
  }
  if (type === 'diagram') {
    openDiagramEditor({}, (payload) => {
      currentEditor.chain().focus().insertContent(payload).run()
    })
    return
  }
  if (applyCommonSlashCommand(currentEditor, type)) return

  const tailChain = currentEditor.chain().focus()
  if (type === 'subtask') tailChain.toggleTaskList().insertContent('子代办')
  else if (type === 'tag') tailChain.insertContent('#')
  else if (type === 'relation') tailChain.insertContent('[[')
  tailChain.run()
}

function fieldInitialized(document: Y.Doc) {
  return document.getMap('config').get('bodyInitialized') === true
    || document.getMap('config').get('initialContentLoaded') === true
    || document.getXmlFragment('default').length > 0
}

function seedInitialContent(instance: TiptapEditor, document: Y.Doc, initial?: Record<string, unknown>) {
  if (!props.seedReady || !props.seedDocument || fieldInitialized(document)) return
  const fragment = document.getXmlFragment('default')
  const config = document.getMap('config')
  const doc = instance.state.doc
  const onlyEmptyParagraphs = doc.childCount > 0
    && Array.from(doc.children).every((node) => node.type.name === 'paragraph' && node.content.size === 0)
  if (fragment.length > 0) {
    if (!onlyEmptyParagraphs) return
    fragment.delete(0, fragment.length)
  }
  const initialContent = initial?.contentJson && typeof initial.contentJson === 'object'
    ? initial.contentJson as Record<string, unknown>
    : props.initialContent
  if (!initialContent) return
  applyingExternalDocument = true
  try {
    instance.commands.setContent(initialContent, false)
    config.set('bodyInitialized', true)
  } finally { applyingExternalDocument = false }
}

async function initializeDocument(instance: TiptapEditor, document: Y.Doc, generation: number): Promise<boolean> {
  bodyReady.value = false
  if (!props.seedReady || !props.seedDocument || fieldInitialized(document)) {
    bodyReady.value = true
  } else if (props.collaborationDocumentName) {
    try {
      await initializeCollaborativeField(
        props.collaborationDocumentName,
        'body',
        (initial) => {
          if (generation === initializationGeneration) seedInitialContent(instance, document, initial)
        },
      )
      bodyReady.value = true
    } catch (error) {
      bodyReady.value = false
      instance.setEditable(false)
      if (generation === initializationGeneration) {
        const message = error instanceof CollaborationInitializationError
          ? error.message
          : error instanceof Error ? error.message : '协同正文初始化失败'
        emit('initializationError', message)
      }
      return false
    }
  } else {
    seedInitialContent(instance, document)
    bodyReady.value = fieldInitialized(document)
  }

  if (generation !== initializationGeneration) return false
  instance.setEditable(Boolean(props.editable && bodyReady.value))
  if (bodyReady.value) {
    collapseAllEmptyParagraphs(instance)
    emit('ready')
    emitSnapshot(instance)
  }
  return bodyReady.value
}

function insertUploadedImages(instance: TiptapEditor, files: File[]) {
  const upload = props.uploadImage
  if (!upload) return
  for (const file of files) {
    void upload(file).then((attachment) => {
      if (editor.value !== instance) return
      instance.chain().focus().insertContent({
        type: 'image',
        attrs: { src: attachment.url, alt: attachment.originalName, attachmentId: attachment.id },
      }).run()
    }).catch(() => undefined)
  }
}

function imageFilesFrom(event: ClipboardEvent | DragEvent): File[] {
  const transfer = 'clipboardData' in event ? event.clipboardData : event.dataTransfer
  return Array.from(transfer?.files ?? []).filter((file) => file.type.startsWith('image/'))
}

function createEditor() {
  const document = props.document
  const isBusy = () => imeGuard.isBusy(editor.value?.view)
  const instance: TiptapEditor = new TiptapEditor({
    content: document ? undefined : (props.modelValue ?? emptyDocument),
    editable: document ? Boolean(props.editable && bodyReady.value) : props.editable,
    extensions: document
      ? [
          ...createWorkFollowEditorExtensions(props.placeholder, { collaboration: true, isBusy }),
          Collaboration.configure({ document, field: 'default' }),
        ]
      : createWorkFollowEditorExtensions(props.placeholder, { isBusy }),
    editorProps: {
      clipboardTextSerializer: (slice, view) => serializeClipboardText(slice, view),
      handlePaste: (view, event) => {
        if (!props.editable || !bodyReady.value) return false
        const clipboard = event.clipboardData
        if (!clipboard) return false
        if (plainPaste.consume()) {
          const text = clipboard.getData('text/plain')
          if (text) {
            event.preventDefault()
            return pasteMatchingStyle(view, text)
          }
        }
        if (props.uploadImage) {
          const files = imageFilesFrom(event)
          if (files.length) {
            event.preventDefault()
            insertUploadedImages(instance, files)
            return true
          }
        }
        const plainText = clipboard.getData('text/plain') || ''
        const html = clipboard.getData('text/html') || ''
        if (html) {
          const table = tableFromHtml(html)
          if (table) {
            event.preventDefault()
            instance.chain().focus().insertContent(table.json).run()
            return true
          }
        }
        const tsv = tableFromTsv(plainText)
        if (tsv) {
          event.preventDefault()
          instance.chain().focus().insertContent(tsv.json).run()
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
        if (moved || !props.uploadImage || !props.editable || !bodyReady.value) return false
        const files = imageFilesFrom(event)
        if (!files.length) return false
        event.preventDefault()
        insertUploadedImages(instance, files)
        return true
      },
      handleClick: (_view, _pos, event) => {
        const target = event.target as HTMLElement | null
        const link = target?.closest<HTMLAnchorElement>('a[href]:not([data-wiki-link]):not([data-note-file]):not([data-note-bookmark])')
        if (link) {
          if (event.metaKey || event.ctrlKey || !instance.isEditable) {
            window.open(link.href, '_blank', 'noopener,noreferrer')
            return true
          }
          if (instance.state.selection.empty) {
            event.preventDefault()
            void linkPopover.value?.showBar(link)
            return true
          }
        }
        return false
      },
      handleKeyDown: (view, event): boolean => {
        if (event.isComposing || event.keyCode === 229 || imeGuard.isBusy(view)) return false
        plainPaste.onKeyDown(event)
        if (blockOverlay.value?.handleKeyDown(event)) return true

        if (props.slashMenu && props.editable && slash.open.value) {
          if (event.key === 'ArrowDown') { event.preventDefault(); slash.moveSelection(1); return true }
          if (event.key === 'ArrowUp') { event.preventDefault(); slash.moveSelection(-1); return true }
          if (event.key === 'Enter' && !event.shiftKey) {
            event.preventDefault()
            const command = slash.activeCommand()
            if (command) insertSlashBlock(command.type)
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
          onDuplicateBlock: () => { blockOverlay.value?.duplicateCurrentBlock() },
          onOpenLink: () => setLink(),
          onToggleHighlight: toggleQuickHighlight,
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
            if (props.slashMenu && props.editable && editor.value) slash.detect(editor.value)
          }, view)
          return false
        },
      },
      transformPastedHTML: (html) => normalizePastedTableHTML(html),
    },
    onUpdate: ({ editor: current }) => {
      if (!applyingExternalDocument && !imeGuard.isBusy(current.view)) scheduleSnapshot(current)
      if (props.slashMenu && props.editable && !imeGuard.isBusy(current.view)) {
        if (slashDetectTimer !== undefined) window.clearTimeout(slashDetectTimer)
        slashDetectTimer = window.setTimeout(() => slash.detect(current), 0)
      }
    },
  })
  editor.value = instance
  instance.storage.diagramBlock.openEditor = openDiagramEditor
  instance.storage.diagramBlock.editingPresence = diagramEditingPresence

  if (document) {
    initializationGeneration += 1
    const generation = initializationGeneration
    initializationPromise = initializeDocument(instance, document, generation)
    void initializationPromise
  }
}

function recreateEditor() {
  editor.value?.destroy()
  editor.value = null
  createEditor()
}

async function flush() {
  if (snapshotTimer !== undefined) window.clearTimeout(snapshotTimer)
  snapshotTimer = undefined
  if (collaborative.value && !await initializationPromise) throw new Error('协同正文尚未初始化完成，请稍后重试。')
  emitSnapshot()
}

async function waitUntilReady() {
  return initializationPromise
}

defineExpose({ flush, waitUntilReady })

watch(() => props.document, () => {
  recreateEditor()
}, { immediate: true })

watch(() => props.diagramAwareness, (awareness) => {
  diagramPresenceBridge.value?.destroy()
  diagramPresenceBridge.value = awareness ? createDiagramPresenceBridge(awareness, diagramEditingPresence) : null
}, { immediate: true })

watch(() => props.editable, (value) => {
  editor.value?.setEditable(collaborative.value ? Boolean(value && bodyReady.value) : value)
  if (!value) slash.close()
})
watch(() => [props.seedReady, bodyReady.value] as const, ([seedReady, ready]) => {
  if (!collaborative.value) return
  editor.value?.setEditable(Boolean(props.editable && seedReady && ready))
})
watch(() => props.slashMenu, (value) => {
  if (!value) slash.close()
})
watch(() => props.modelValue, (value) => {
  if (collaborative.value) {
    if (props.document || !editor.value || !value) return
    applyingExternalDocument = true
    editor.value.commands.setContent(value, false)
    applyingExternalDocument = false
    return
  }
  if (!editor.value) return
  if (value === lastEmittedDocument) return
  const next = value ?? emptyDocument
  applyingExternalDocument = true
  editor.value.commands.setContent(next, false)
  lastEmittedDocument = next
  applyingExternalDocument = false
})

onBeforeUnmount(() => {
  imeGuard.destroy()
  plainPaste.destroy()
  if (slashDetectTimer !== undefined) window.clearTimeout(slashDetectTimer)
  if (snapshotTimer !== undefined) window.clearTimeout(snapshotTimer)
  if (diagramNoticeTimer !== undefined) window.clearTimeout(diagramNoticeTimer)
  diagramPresenceBridge.value?.destroy()
  diagramPresenceBridge.value = null
  initializationGeneration += 1
  editor.value?.destroy()
})
</script>

<template>
  <div ref="rootContainerRef" v-bind="$attrs" class="rich-text-document" :class="{ readonly: !editable, 'is-docked-toolbar': dockedToolbar }">
    <div v-if="editable && dockedToolbar" class="note-native-toolbar-slot">
      <RichTextToolbar :editor="editor" :native-style="nativeToolbar" :diagram="Boolean(uploadFile || uploadImage)" @link="setLink" @diagram="openDiagramEditor({}, (payload) => { editor?.chain().focus().insertContent(payload).run() })" />
    </div>
    <RichTextToolbar v-else-if="editable && editor" :editor="editor" :native-style="nativeToolbar" :diagram="Boolean(uploadFile || uploadImage)" @link="setLink" @diagram="openDiagramEditor({}, (payload) => { editor?.chain().focus().insertContent(payload).run() })" />
    <EditorFindReplaceBar ref="findBar" :editor="editor" />
    <div v-if="dockedToolbar" ref="scrollContainerRef" class="collab-native-scroll">
      <div class="collab-native-canvas">
        <slot name="before-editor" />
        <EditorContent :editor="editor ?? undefined" />
        <slot name="after-editor" />
      </div>
    </div>
    <EditorContent v-else :editor="editor ?? undefined" />
    <span v-if="diagramNotice" class="rich-text-diagram-notice" role="status">{{ diagramNotice }}</span>
    <EditorLinkPopover ref="linkPopover" :editor="() => editor" />
    <EditorTableFloatingMenu :editor="editor" :scroll-container="scrollContainerRef ?? rootContainerRef" />
    <EditorBlockOverlay
      ref="blockOverlay"
      :editor="editor"
      :scroll-container="scrollContainerRef ?? rootContainerRef"
      @open-link="setLink($event as DOMRect | undefined)"
      @feedback="showDiagramNotice"
    />
    <DrawioEditorModal ref="drawioModal" />
    <DiagramConflictConfirm ref="diagramConflict" />
  </div>

  <EditorSlashMenu
    :commands="slash.filteredCommands.value"
    :active-index="slash.activeIndex.value"
    :position="slash.position.value"
    :open="slash.open.value"
    :query="slash.query.value"
    id-prefix="rich-text-slash-command"
    @select="insertSlashBlock"
    @hover="slash.activeIndex.value = $event"
  />
</template>
