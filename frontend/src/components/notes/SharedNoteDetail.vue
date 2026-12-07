<script setup lang="ts">
import { IconCopy, IconEye, IconPencil } from '@tabler/icons-vue'
import { computed, onBeforeUnmount, ref, shallowRef, watch } from 'vue'

import RichTextDocument from '@/components/RichTextDocument.vue'
import ReadonlyAttachmentPanel from '@/components/notes/ReadonlyAttachmentPanel.vue'
import { filterStandaloneAttachments } from '@/modules/editor/attachmentReferences'
import { formatLastSavedAt } from '@/modules/editor/saveStatus'
import { createNoteCollaboration, type DocumentCollaborationSession, type DocumentCollaborationStatus } from '@/modules/editor/documentCollaboration'
import { uploadAttachment, type SharedNote } from '@/services/api'

const props = defineProps<{ note: SharedNote | null; copying?: boolean }>()
const emit = defineEmits<{ copy: [note: SharedNote]; refresh: [] }>()
const collaborationSession = shallowRef<DocumentCollaborationSession | null>(null)
const collaborationReady = ref(false)
const collaborationStatus = ref<DocumentCollaborationStatus>('connecting')
const collaborationError = ref('')
const liveTitle = ref('')
let documentObserverCleanup: (() => void) | undefined
const canEdit = computed(() => props.note?.permission === 'EDITABLE')
const visibleAttachments = computed(() => filterStandaloneAttachments(
  props.note?.attachments ?? [],
  props.note?.contentJson,
))
const statusLabel = computed(() => {
  if (collaborationStatus.value === 'error') return collaborationError.value || '协同连接失败'
  if (collaborationStatus.value === 'connected' && !collaborationReady.value) return '正文同步中…'
  return {
    connecting: '协同连接中',
    connected: '协同已连接',
    disconnected: '协同离线',
  }[collaborationStatus.value]
})

function disposeCollaboration() {
  documentObserverCleanup?.()
  documentObserverCleanup = undefined
  collaborationSession.value?.destroy()
  collaborationSession.value = null
  collaborationReady.value = false
  collaborationStatus.value = 'connecting'
  liveTitle.value = ''
}

// 协同认证失败 = 权限已被收回（或笔记被删）。销毁会话并清掉本地 IndexedDB
// 副本：本地优先机制会让被撤权者的浏览器继续留存内容，这里必须主动清除。
function handleCollaborationError(note: SharedNote, message: string) {
  if (props.note?.id !== note.id) return
  collaborationError.value = message
  const session = collaborationSession.value
  disposeCollaboration()
  collaborationStatus.value = 'error'
  void session?.persistence?.clearData().catch(() => undefined)
  emit('refresh')
}

function startCollaboration(note: SharedNote) {
  disposeCollaboration()
  collaborationError.value = ''
  let session: DocumentCollaborationSession | null = null
  session = createNoteCollaboration(note.id, null, {
    onStatus: (status) => {
      if (props.note?.id !== note.id || collaborationSession.value !== session) return
      collaborationStatus.value = status
    },
    onSynced: () => {
      if (props.note?.id !== note.id || !session || collaborationSession.value !== session) return
      // The provider has merged the server snapshot. Only now is it safe to
      // mount the collaborative editor; mounting against a cold Y.Doc would
      // create Tiptap's default empty paragraph and persist it as real data.
      collaborationReady.value = true
      liveTitle.value = session.document.getText('title').toString()
    },
    onError: (message) => {
      if (props.note?.id !== note.id || collaborationSession.value !== session) return
      handleCollaborationError(note, message)
    },
  })
  const fragment = session.document.getXmlFragment('default')
  const title = session.document.getText('title')
  const applyLiveState = () => {
    if (props.note?.id !== note.id) return
    liveTitle.value = title.toString()
  }
  fragment.observeDeep(applyLiveState)
  title.observe(applyLiveState)
  documentObserverCleanup = () => {
    fragment.unobserveDeep(applyLiveState)
    title.unobserve(applyLiveState)
    documentObserverCleanup = undefined
  }
  collaborationSession.value = session
  // A previously initialized local body is safe to display while an offline
  // provider reconnects. Empty/unmarked local documents deliberately remain
  // on the SQL fallback until the server sync callback above fires.
  void session.localReady.then(() => {
    if (props.note?.id !== note.id || collaborationSession.value !== session) return
    const config = session.document.getMap('config')
    const initialized = config.get('bodyInitialized') === true
      || config.get('initialContentLoaded') === true
    if (initialized && session.document.getXmlFragment('default').length > 0) collaborationReady.value = true
  })
}

// 与 NoteEditor.replaceCollaborativeTitle 相同的差量写法：只替换变化区间，
// 避免整段重写放大协同事务。
function replaceTitle() {
  const session = collaborationSession.value
  if (!session || !canEdit.value) return
  const target = session.document.getText('title')
  const current = target.toString()
  const value = liveTitle.value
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
  }, 'workfollow-shared-note-title')
}

function uploadImage(file: File) {
  const note = props.note
  if (!note) return Promise.reject(new Error('笔记不存在'))
  return uploadAttachment(note.id, file)
}

// 逐项比较 id/permission：父级刷新共享列表会用新对象替换同一笔记，数组型
// getter 会因引用不同误判变化，导致协同会话反复重建（编辑器不停抖动重挂载）。
watch([() => props.note?.id, () => props.note?.permission], ([noteId, permission]) => {
  // Read-only shares use the SQL projection directly. They do not need a
  // websocket/Y.Doc session, and therefore cannot introduce local default
  // paragraphs while merely opening a shared note.
  if (noteId && props.note && permission === 'EDITABLE') startCollaboration(props.note)
  else disposeCollaboration()
}, { immediate: true })

onBeforeUnmount(disposeCollaboration)
</script>

<template>
  <section class="notes-column editor-column collaboration-reader is-native-collab-detail">
    <div v-if="!note" class="editor-empty">
      <span><IconEye :size="24" /></span>
      <strong>选择一篇分享笔记</strong>
      <p>从左侧选择他人分享给你的笔记查看或协同编辑。</p>
    </div>
    <template v-else>
      <header class="note-native-topbar collab-native-topbar">
        <div class="note-native-topbar-left">
          <span class="collab-native-crumb">共享笔记</span>
          <span class="note-native-collab-pill" :class="{ editable: canEdit }" :title="canEdit ? '对方授予了你协作编辑权限' : undefined">
            <IconPencil v-if="canEdit" :size="12" />
            <IconEye v-else :size="12" />
            {{ canEdit ? '可编辑' : '只读' }}
          </span>
        </div>
        <div class="note-native-topbar-right">
          <button class="note-native-icon-btn" type="button" title="复制到我的笔记" aria-label="复制到我的笔记" :disabled="copying" @click="emit('copy', note)">
            <IconCopy :size="15" />
          </button>
        </div>
      </header>
      <RichTextDocument
        v-if="canEdit && collaborationSession && collaborationReady"
        class="collaboration-document collab-native-doc"
        :document="collaborationSession.document"
        :editable="collaborationStatus !== 'connecting' && collaborationStatus !== 'error'"
        :seed-ready="true"
        :seed-document="false"
        native-toolbar
        docked-toolbar
        slash-menu
        :upload-image="uploadImage"
        :upload-file="uploadImage"
        :diagram-awareness="collaborationSession?.provider.awareness ?? null"
      >
        <template #before-editor>
          <input
            v-model="liveTitle"
            class="note-native-title-input"
            aria-label="笔记标题"
            placeholder="无标题"
            maxlength="500"
            :disabled="!collaborationReady || collaborationStatus === 'connecting' || collaborationStatus === 'error'"
            @input="replaceTitle"
            @blur="replaceTitle"
          />
          <div class="note-native-meta-strip">
            <span class="meta-author">{{ note.sharedBy.nickname }} 分享</span>
            <span aria-live="polite">{{ formatLastSavedAt(note.updatedAt) }}</span>
            <span class="note-native-sync-dot" :class="collaborationStatus" role="status" :title="collaborationError || statusLabel">{{ statusLabel }}</span>
          </div>
          <ReadonlyAttachmentPanel label="文件附件" :attachments="visibleAttachments" />
        </template>
      </RichTextDocument>
      <template v-else>
        <div v-if="canEdit" class="note-native-toolbar-slot" aria-hidden="true" />
        <div class="collab-native-scroll">
          <div class="collab-native-canvas">
            <h1 class="note-native-doc-title">{{ liveTitle || note.title }}</h1>
            <div class="note-native-meta-strip">
              <span class="meta-author">{{ note.sharedBy.nickname }} 分享</span>
              <span aria-live="polite">{{ formatLastSavedAt(note.updatedAt) }}</span>
              <span v-if="canEdit" class="note-native-sync-dot" :class="collaborationStatus" role="status" :title="collaborationError || statusLabel">{{ statusLabel }}</span>
            </div>
            <ReadonlyAttachmentPanel label="文件附件" :attachments="visibleAttachments" />
            <RichTextDocument class="collaboration-document collab-native-doc" :model-value="note.contentJson" :editable="false" />
          </div>
        </div>
      </template>
    </template>
  </section>
</template>
