<script setup lang="ts">
import {
  IconCheck,
  IconCopy,
  IconHash,
  IconTextWrap,
} from '@tabler/icons-vue'
import { NodeViewContent, nodeViewProps, NodeViewWrapper } from '@tiptap/vue-3'
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue'

import { renderMermaidDiagram } from '@/modules/editor/mermaidRenderer'

const props = defineProps(nodeViewProps)

const LANGUAGES = [
  { value: '', label: '纯文本' },
  { value: 'json', label: 'JSON' },
  { value: 'javascript', label: 'JavaScript' },
  { value: 'typescript', label: 'TypeScript' },
  { value: 'python', label: 'Python' },
  { value: 'sql', label: 'SQL' },
  { value: 'bash', label: 'Bash' },
  { value: 'html', label: 'HTML' },
  { value: 'css', label: 'CSS' },
  { value: 'yaml', label: 'YAML' },
  { value: 'markdown', label: 'Markdown' },
  { value: 'java', label: 'Java' },
  { value: 'go', label: 'Go' },
  { value: 'swift', label: 'Swift' },
  { value: 'mermaid', label: 'Mermaid' },
] as const

const copied = ref(false)
let copyTimer: number | undefined

const mermaidMode = ref<'split' | 'preview' | 'code'>('split')
const mermaidSvg = ref('')
const mermaidError = ref<string | null>(null)
const mermaidLoading = ref(false)
const isDarkMode = ref(document.documentElement.dataset.mode === 'dark')
let mermaidTimer: number | undefined
let mermaidRequestId = 0
let themeObserver: MutationObserver | undefined

const language = computed({
  get: () => String(props.node.attrs.language ?? ''),
  set: (value: string) => {
    props.updateAttributes({ language: value || null })
  },
})

const filename = computed({
  get: () => String(props.node.attrs.filename ?? ''),
  set: (value: string) => {
    props.updateAttributes({ filename: value || null })
  },
})

const isMermaid = computed(() => language.value.toLowerCase() === 'mermaid')
const showLineNumbers = computed(() => Boolean(props.node.attrs.lineNumbers))
const wrapLines = computed(() => Boolean(props.node.attrs.wrap))
const editable = computed(() => props.editor.isEditable)
const codeText = computed(() => props.node.textContent ?? '')

const lineCount = computed(() => Math.max(1, codeText.value.split('\n').length))

function scheduleMermaidRender() {
  window.clearTimeout(mermaidTimer)
  if (!isMermaid.value || mermaidMode.value === 'code') return
  const source = codeText.value
  if (!source.trim()) {
    mermaidSvg.value = ''
    mermaidError.value = null
    mermaidLoading.value = false
    return
  }
  mermaidLoading.value = !mermaidSvg.value
  const reqId = ++mermaidRequestId
  mermaidTimer = window.setTimeout(async () => {
    const result = await renderMermaidDiagram(source, isDarkMode.value)
    if (reqId !== mermaidRequestId) return
    mermaidLoading.value = false
    if (result.error) {
      mermaidError.value = result.error
    } else {
      mermaidSvg.value = result.svg
      mermaidError.value = null
    }
  }, 240)
}

watch([isMermaid, codeText, mermaidMode, isDarkMode], () => {
  scheduleMermaidRender()
}, { immediate: true })

onMounted(() => {
  themeObserver = new MutationObserver(() => {
    isDarkMode.value = document.documentElement.dataset.mode === 'dark'
  })
  themeObserver.observe(document.documentElement, { attributes: true, attributeFilter: ['data-mode'] })
})

onBeforeUnmount(() => {
  window.clearTimeout(copyTimer)
  window.clearTimeout(mermaidTimer)
  themeObserver?.disconnect()
})

function toggleLineNumbers() {
  props.updateAttributes({ lineNumbers: !showLineNumbers.value })
}

function toggleWrap() {
  props.updateAttributes({ wrap: !wrapLines.value })
}

async function copyCode() {
  try {
    await navigator.clipboard.writeText(codeText.value)
    copied.value = true
    window.clearTimeout(copyTimer)
    copyTimer = window.setTimeout(() => { copied.value = false }, 1600)
  } catch {
    // Clipboard may be unavailable in restricted contexts.
  }
}
</script>

<template>
  <NodeViewWrapper
    class="wf-code-block"
    :class="{
      'is-wrapped': wrapLines,
      'has-line-numbers': showLineNumbers,
      'is-mermaid': isMermaid,
      'is-mermaid-split': isMermaid && mermaidMode === 'split',
      'is-mermaid-preview': isMermaid && mermaidMode === 'preview',
    }"
  >
    <div class="wf-code-toolbar" contenteditable="false">
      <select
        v-model="language"
        class="wf-code-lang"
        aria-label="代码语言"
        :disabled="!editable"
      >
        <option v-for="item in LANGUAGES" :key="item.value" :value="item.value">{{ item.label }}</option>
      </select>
      <input
        v-model="filename"
        type="text"
        class="wf-code-filename"
        placeholder="文件名"
        aria-label="代码文件名"
        :readonly="!editable"
      />
      <div v-if="isMermaid" class="wf-mermaid-modes" role="tablist" aria-label="Mermaid 显示模式">
        <button type="button" role="tab" :class="{ active: mermaidMode === 'preview' }" :aria-selected="mermaidMode === 'preview'" @click="mermaidMode = 'preview'">预览</button>
        <button type="button" role="tab" :class="{ active: mermaidMode === 'split' }" :aria-selected="mermaidMode === 'split'" @click="mermaidMode = 'split'">分栏</button>
        <button type="button" role="tab" :class="{ active: mermaidMode === 'code' }" :aria-selected="mermaidMode === 'code'" @click="mermaidMode = 'code'">源码</button>
      </div>
      <div class="wf-code-actions">
        <button
          v-if="!isMermaid || mermaidMode !== 'preview'"
          type="button"
          class="wf-code-btn"
          :class="{ active: showLineNumbers }"
          title="显示行号"
          aria-label="切换行号"
          :aria-pressed="showLineNumbers"
          @click="toggleLineNumbers"
        >
          <IconHash :size="13" />
        </button>
        <button
          v-if="!isMermaid || mermaidMode !== 'preview'"
          type="button"
          class="wf-code-btn"
          :class="{ active: wrapLines }"
          title="自动换行"
          aria-label="切换自动换行"
          :aria-pressed="wrapLines"
          @click="toggleWrap"
        >
          <IconTextWrap :size="13" />
        </button>
        <button
          type="button"
          class="wf-code-btn"
          :class="{ active: copied }"
          title="复制代码"
          aria-label="复制代码"
          @click="copyCode"
        >
          <IconCheck v-if="copied" :size="13" />
          <IconCopy v-else :size="13" />
        </button>
      </div>
    </div>

    <div class="wf-code-panes">
      <div v-show="!isMermaid || mermaidMode !== 'preview'" class="wf-code-body">
        <div v-if="showLineNumbers" class="wf-code-gutter" aria-hidden="true" contenteditable="false">
          <span v-for="n in lineCount" :key="n">{{ n }}</span>
        </div>
        <pre class="wf-code-pre"><NodeViewContent as="code" /></pre>
      </div>
      <div v-if="isMermaid && mermaidMode !== 'code'" class="wf-mermaid-preview" contenteditable="false">
        <p v-if="!codeText.trim()" class="wf-mermaid-empty">输入 Mermaid 语法，例如 flowchart LR ...</p>
        <p v-else-if="mermaidLoading && !mermaidSvg" class="wf-mermaid-empty">正在渲染图表…</p>
        <div v-else-if="mermaidSvg" class="wf-mermaid-svg" v-html="mermaidSvg" />
        <p v-if="mermaidError" class="wf-mermaid-error" role="status">语法提示：{{ mermaidError }}</p>
      </div>
    </div>
  </NodeViewWrapper>
</template>
