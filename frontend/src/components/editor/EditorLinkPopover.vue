<script setup lang="ts">
import type { Editor as CoreEditor } from '@tiptap/core'
import { IconCheck, IconCopy, IconExternalLink, IconLink, IconPencil, IconTrash } from '@tabler/icons-vue'
import { nextTick, onBeforeUnmount, ref } from 'vue'

import { placeFloatingPanel, type AnchorRect } from '@/modules/editor/popoverPosition'

const props = defineProps<{
  editor: () => CoreEditor | null
}>()

const editOpen = ref(false)
const barOpen = ref(false)
const editHref = ref('')
const editError = ref('')
const barHref = ref('')
const copied = ref(false)

const editPanel = ref<HTMLElement | null>(null)
const editInput = ref<HTMLInputElement | null>(null)
const barPanel = ref<HTMLElement | null>(null)

let savedRange: { from: number; to: number } | null = null
let activeLinkEl: HTMLAnchorElement | null = null
let copyTimer: number | undefined

function normalizeHref(raw: string): string | null {
  const trimmed = raw.trim()
  if (!trimmed) return ''
  if (/^(?:https?:\/\/|mailto:|tel:|\/)/i.test(trimmed)) return trimmed
  if (/^[\w.-]+\.[a-z]{2,}(?:[/:?#].*)?$/i.test(trimmed)) return `https://${trimmed}`
  return null
}

function closeAll() {
  editOpen.value = false
  barOpen.value = false
  editError.value = ''
  activeLinkEl = null
  savedRange = null
}

async function openEdit(anchorRect?: AnchorRect | null, explicitRange?: { from: number; to: number } | null) {
  const ed = props.editor()
  if (!ed || !ed.isEditable) return
  barOpen.value = false
  editError.value = ''
  const range = explicitRange ?? { from: ed.state.selection.from, to: ed.state.selection.to }
  savedRange = range
  editHref.value = String(ed.getAttributes('link').href ?? '')
  editOpen.value = true

  await nextTick()
  if (editPanel.value) {
    let rect = anchorRect
    if (!rect) {
      try {
        const coords = ed.view.coordsAtPos(range.to)
        rect = { left: coords.left, top: coords.top, bottom: coords.bottom }
      } catch {
        rect = { left: window.innerWidth / 2 - 140, top: 120, bottom: 144 }
      }
    }
    placeFloatingPanel(editPanel.value, rect)
  }
  editInput.value?.focus()
  editInput.value?.select()
}

function submitEdit() {
  const ed = props.editor()
  if (!ed) return
  const normalized = normalizeHref(editHref.value)
  if (normalized === null) {
    editError.value = '请输入有效的链接地址'
    return
  }
  const chain = ed.chain().focus()
  if (savedRange) chain.setTextSelection(savedRange)
  if (normalized === '') {
    chain.extendMarkRange('link').unsetLink().run()
  } else if (savedRange && savedRange.from === savedRange.to && !ed.isActive('link')) {
    chain.insertContent({
      type: 'text',
      text: normalized,
      marks: [{ type: 'link', attrs: { href: normalized } }],
    }).run()
  } else {
    chain.extendMarkRange('link').setLink({ href: normalized }).run()
  }
  closeAll()
}

function removeLinkFromEdit() {
  const ed = props.editor()
  if (!ed) return
  const chain = ed.chain().focus()
  if (savedRange) chain.setTextSelection(savedRange)
  chain.extendMarkRange('link').unsetLink().run()
  closeAll()
}

async function showBar(linkEl: HTMLAnchorElement) {
  const href = linkEl.getAttribute('href') || ''
  if (!href) return
  editOpen.value = false
  activeLinkEl = linkEl
  barHref.value = href
  copied.value = false
  barOpen.value = true
  await nextTick()
  if (barPanel.value) placeFloatingPanel(barPanel.value, linkEl.getBoundingClientRect())
}

function openExternal() {
  if (!barHref.value) return
  window.open(barHref.value, '_blank', 'noopener,noreferrer')
  closeAll()
}

async function copyHref() {
  if (!barHref.value) return
  try {
    await navigator.clipboard.writeText(barHref.value)
    copied.value = true
    window.clearTimeout(copyTimer)
    copyTimer = window.setTimeout(() => { copied.value = false }, 1200)
  } catch {
    // Clipboard unavailable.
  }
}

function editFromBar() {
  const ed = props.editor()
  const rect = barPanel.value?.getBoundingClientRect()
  const target = activeLinkEl
  if (ed && target) {
    try {
      const pos = ed.view.posAtDOM(target, 0)
      ed.chain().focus().setTextSelection(pos + 1).extendMarkRange('link').run()
      void openEdit(rect, { from: ed.state.selection.from, to: ed.state.selection.to })
      return
    } catch {
      // Fallback to current selection.
    }
  }
  void openEdit(rect)
}

function unlinkFromBar() {
  const ed = props.editor()
  const target = activeLinkEl
  if (ed && target) {
    try {
      const pos = ed.view.posAtDOM(target, 0)
      ed.chain().focus().setTextSelection(pos + 1).extendMarkRange('link').unsetLink().run()
    } catch {
      ed.chain().focus().extendMarkRange('link').unsetLink().run()
    }
  }
  closeAll()
}

function onDocPointerDown(event: PointerEvent) {
  const target = event.target as Node | null
  if (editOpen.value && editPanel.value && !editPanel.value.contains(target)) {
    closeAll()
  } else if (barOpen.value && barPanel.value && !barPanel.value.contains(target) && !activeLinkEl?.contains(target)) {
    closeAll()
  }
}

document.addEventListener('pointerdown', onDocPointerDown, true)
onBeforeUnmount(() => {
  window.clearTimeout(copyTimer)
  document.removeEventListener('pointerdown', onDocPointerDown, true)
})

defineExpose({
  open: openEdit,
  showBar,
  close: closeAll,
})
</script>

<template>
  <Teleport to="body">
    <form
      v-if="editOpen"
      ref="editPanel"
      class="wf-floating-panel wf-link-popover"
      @submit.prevent="submitEdit"
      @keydown.esc.prevent="closeAll(); editor()?.commands.focus()"
    >
      <span class="wf-link-popover-icon" aria-hidden="true"><IconLink :size="14" /></span>
      <input
        ref="editInput"
        v-model="editHref"
        type="text"
        class="wf-link-popover-input"
        placeholder="https://…（留空移除）"
        aria-label="链接地址"
        @input="editError = ''"
      />
      <button type="submit" class="wf-link-popover-apply">应用</button>
      <button
        v-if="editor()?.isActive('link')"
        type="button"
        class="wf-link-popover-icon-btn is-danger"
        title="移除链接"
        aria-label="移除链接"
        @click="removeLinkFromEdit"
      >
        <IconTrash :size="14" />
      </button>
      <span v-if="editError" class="wf-link-popover-error" role="alert">{{ editError }}</span>
    </form>

    <div
      v-if="barOpen"
      ref="barPanel"
      class="wf-floating-panel wf-link-bar"
      role="toolbar"
      aria-label="链接操作"
      @mousedown.prevent
    >
      <span class="wf-link-popover-icon" aria-hidden="true"><IconLink :size="14" /></span>
      <span class="wf-link-bar-url" :title="barHref">{{ barHref }}</span>
      <span class="wf-floating-sep" aria-hidden="true" />
      <button type="button" class="wf-link-bar-btn" title="新标签打开" @click="openExternal">
        <IconExternalLink :size="13" /><span>打开</span>
      </button>
      <button type="button" class="wf-link-popover-icon-btn" title="复制链接" aria-label="复制链接" @click="copyHref">
        <IconCheck v-if="copied" :size="14" />
        <IconCopy v-else :size="14" />
      </button>
      <button v-if="editor()?.isEditable" type="button" class="wf-link-bar-btn" title="编辑链接" @click="editFromBar">
        <IconPencil :size="13" /><span>编辑</span>
      </button>
      <button v-if="editor()?.isEditable" type="button" class="wf-link-popover-icon-btn is-danger" title="移除链接" aria-label="移除链接" @click="unlinkFromBar">
        <IconTrash :size="14" />
      </button>
    </div>
  </Teleport>
</template>
