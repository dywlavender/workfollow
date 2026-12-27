<script setup lang="ts">
import type { Editor as CoreEditor } from '@tiptap/core'
import { IconChevronDown, IconChevronRight, IconChevronUp, IconX } from '@tabler/icons-vue'
import { computed, nextTick, onBeforeUnmount, ref, watch } from 'vue'

import {
  clearFindHighlights,
  getFindState,
  performFindReplace,
  revealAndScrollFindMatch,
  updateFindQuery,
} from '@/modules/editor/findReplace'

const props = defineProps<{
  editor: CoreEditor | null
}>()

const isOpen = ref(false)
const showReplace = ref(false)
const query = ref('')
const replacement = ref('')
const exact = ref(false)
const matchTotal = ref(0)
const matchIndex = ref(-1)
const editable = ref(Boolean(props.editor?.isEditable))

const queryInput = ref<HTMLInputElement | null>(null)

const countLabel = computed(() => {
  if (!query.value) return ''
  if (matchTotal.value === 0) return '无匹配'
  if (matchIndex.value < 0) return `${matchTotal.value} 处`
  return `${matchIndex.value + 1} / ${matchTotal.value}`
})

function syncFromState() {
  const ed = props.editor
  if (!ed || ed.isDestroyed) {
    editable.value = false
    return
  }
  editable.value = ed.isEditable
  const st = getFindState(ed.state)
  matchTotal.value = st.matches.length
  matchIndex.value = st.index
}

function runSearch() {
  const ed = props.editor
  if (!ed || ed.isDestroyed) return
  const st = updateFindQuery(ed.view, query.value, exact.value, -1)
  matchTotal.value = st.matches.length
  matchIndex.value = st.index
}

function step(direction: -1 | 1) {
  const ed = props.editor
  if (!ed || ed.isDestroyed) return
  const st = revealAndScrollFindMatch(ed.view, direction)
  matchTotal.value = st.matches.length
  matchIndex.value = st.index
}

function replace(all: boolean) {
  const ed = props.editor
  if (!ed || ed.isDestroyed || !ed.isEditable) return
  const st = performFindReplace(ed.view, replacement.value, all)
  matchTotal.value = st.matches.length
  matchIndex.value = st.index
}

function toggleExact() {
  exact.value = !exact.value
  runSearch()
  queryInput.value?.focus()
}

async function open(withReplace = false) {
  const ed = props.editor
  if (!ed || ed.isDestroyed) return
  isOpen.value = true
  if (withReplace && ed.isEditable) showReplace.value = true
  // Pre-fill with current non-empty inline selection if single-line.
  const { from, to, empty } = ed.state.selection
  if (!empty) {
    const selected = ed.state.doc.textBetween(from, to, '\n')
    if (selected && !selected.includes('\n') && selected.length <= 80) {
      query.value = selected
    }
  }
  await nextTick()
  runSearch()
  queryInput.value?.focus()
  queryInput.value?.select()
}

function close(refocus = true) {
  if (!isOpen.value) return
  isOpen.value = false
  showReplace.value = false
  const ed = props.editor
  if (ed && !ed.isDestroyed) {
    clearFindHighlights(ed.view)
    if (refocus) ed.view.focus()
  }
}

watch(() => props.editor, (nextEd, prevEd) => {
  prevEd?.off('transaction', syncFromState)
  prevEd?.off('update', syncFromState)
  editable.value = Boolean(nextEd?.isEditable)
  if (nextEd && !nextEd.isDestroyed) {
    nextEd.on('transaction', syncFromState)
    nextEd.on('update', syncFromState)
  }
  if (!nextEd && isOpen.value) isOpen.value = false
}, { immediate: true })

onBeforeUnmount(() => {
  props.editor?.off('transaction', syncFromState)
  props.editor?.off('update', syncFromState)
  if (isOpen.value && props.editor && !props.editor.isDestroyed) {
    clearFindHighlights(props.editor.view)
  }
})

defineExpose({ open, close, isOpen })
</script>

<template>
  <Teleport to="body">
    <form
      v-if="isOpen"
      class="wf-floating-panel wf-find-bar"
      role="search"
      aria-label="页内查找与替换"
      @submit.prevent
      @keydown.esc.prevent="close(true)"
    >
      <div class="wf-find-row">
        <button
          v-if="editable"
          type="button"
          class="wf-find-icon-btn wf-find-toggle"
          :class="{ 'is-open': showReplace }"
          :aria-expanded="showReplace"
          title="展开替换"
          aria-label="展开替换"
          @click="showReplace = !showReplace"
        >
          <IconChevronRight :size="14" />
        </button>
        <div class="wf-find-field">
          <input
            ref="queryInput"
            v-model="query"
            type="text"
            class="wf-find-input"
            placeholder="查找正文"
            aria-label="查找正文"
            @input="runSearch"
            @keydown.enter.prevent="step($event.shiftKey ? -1 : 1)"
          />
          <span class="wf-find-count" aria-live="polite">{{ countLabel }}</span>
        </div>
        <button
          type="button"
          class="wf-find-text-btn"
          :class="{ active: exact }"
          :aria-pressed="exact"
          title="区分大小写"
          @click="toggleExact"
        >
          Aa
        </button>
        <button type="button" class="wf-find-icon-btn" title="上一处 (Shift+Enter)" aria-label="上一处" @click="step(-1)">
          <IconChevronUp :size="14" />
        </button>
        <button type="button" class="wf-find-icon-btn" title="下一处 (Enter)" aria-label="下一处" @click="step(1)">
          <IconChevronDown :size="14" />
        </button>
        <button type="button" class="wf-find-icon-btn" title="关闭 (Esc)" aria-label="关闭查找" @click="close(true)">
          <IconX :size="14" />
        </button>
      </div>

      <div v-if="showReplace && editable" class="wf-replace-row">
        <input
          v-model="replacement"
          type="text"
          class="wf-find-input"
          placeholder="替换为"
          aria-label="替换为"
          @keydown.enter.prevent="replace(false)"
        />
        <button type="button" class="wf-find-text-btn" :disabled="!matchTotal" @click="replace(false)">替换</button>
        <button type="button" class="wf-find-text-btn" :disabled="!matchTotal" @click="replace(true)">全部</button>
      </div>
    </form>
  </Teleport>
</template>
