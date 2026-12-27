<script setup lang="ts">
import type { Editor as CoreEditor } from '@tiptap/core'
import { computed, nextTick, onBeforeUnmount, ref } from 'vue'

import { documentToMarkdown, parseMarkdownToDoc, reattachSourceMetadata } from '@/modules/editor/markdownCodec'

export interface SourceModeApi {
  commit: () => boolean
  loadFromEditor: () => void
}

const props = defineProps<{
  editor: CoreEditor | null
}>()

const emit = defineEmits<{
  close: []
  register: [api: SourceModeApi | null]
}>()

const sourceText = ref('')
const baseline = ref('')
const errorMessage = ref('')
const textareaRef = ref<HTMLTextAreaElement | null>(null)
const gutterRef = ref<HTMLPreElement | null>(null)

const lineCount = computed(() => Math.max(1, sourceText.value.split('\n').length))
const charCount = computed(() => [...sourceText.value].length)
const lineNumbers = computed(() => Array.from({ length: lineCount.value }, (_, i) => i + 1).join('\n'))

function loadFromEditor() {
  const ed = props.editor
  if (!ed) return
  const md = documentToMarkdown(ed.state.doc, { sourceMode: true })
  sourceText.value = md
  baseline.value = md
  errorMessage.value = ''
  void nextTick(() => {
    textareaRef.value?.focus()
  })
}

function commit(): boolean {
  const ed = props.editor
  if (!ed || !ed.isEditable) return true
  if (sourceText.value === baseline.value) return true
  try {
    const parsed = reattachSourceMetadata(ed.state.doc, parseMarkdownToDoc(ed, sourceText.value))
    parsed.check()
    const tr = ed.state.tr
      .replaceWith(0, ed.state.doc.content.size, parsed.content)
      .setMeta('uiEvent', 'sourceMode')
    ed.view.dispatch(tr)
    baseline.value = sourceText.value
    errorMessage.value = ''
    return true
  } catch {
    errorMessage.value = 'Markdown 源码暂时无法解析，请检查语法后重试。'
    return false
  }
}

function exit() {
  if (!commit()) return
  emit('close')
}

function syncGutterScroll() {
  if (gutterRef.value && textareaRef.value) {
    gutterRef.value.scrollTop = textareaRef.value.scrollTop
  }
}

function onKeyDown(event: KeyboardEvent) {
  if (event.isComposing || event.keyCode === 229) return
  if (event.key === 'Tab' && !event.shiftKey && props.editor?.isEditable) {
    event.preventDefault()
    const el = textareaRef.value
    if (!el) return
    const start = el.selectionStart
    const end = el.selectionEnd
    sourceText.value = `${sourceText.value.slice(0, start)}  ${sourceText.value.slice(end)}`
    void nextTick(() => {
      el.selectionStart = el.selectionEnd = start + 2
    })
  } else if ((event.metaKey || event.ctrlKey) && !event.altKey && !event.shiftKey && event.key === '/') {
    event.preventDefault()
    exit()
  }
}

loadFromEditor()
emit('register', { commit, loadFromEditor })
onBeforeUnmount(() => {
  emit('register', null)
})

defineExpose({ commit, loadFromEditor })
</script>

<template>
  <section class="wf-source-mode" aria-label="Markdown 源码编辑">
    <div class="wf-source-viewport">
      <pre ref="gutterRef" class="wf-source-gutter" aria-hidden="true">{{ lineNumbers }}</pre>
      <textarea
        ref="textareaRef"
        v-model="sourceText"
        class="wf-source-textarea"
        aria-label="Markdown 源码"
        spellcheck="false"
        wrap="off"
        :readonly="!editor?.isEditable"
        @scroll="syncGutterScroll"
        @keydown="onKeyDown"
      />
    </div>
    <footer class="wf-source-footer">
      <span v-if="errorMessage" class="wf-source-error" role="alert">{{ errorMessage }}</span>
      <span v-else class="wf-source-stats">{{ lineCount }} 行 · {{ charCount }} 字符 · 按 ⌘/Ctrl + / 返回富文本</span>
      <button type="button" class="wf-source-done-btn" @click="exit">返回富文本编辑</button>
    </footer>
  </section>
</template>
