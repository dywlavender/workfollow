<script setup lang="ts">
import { IconPhotoOff, IconRefresh } from '@tabler/icons-vue'
import { NodeViewWrapper, nodeViewProps } from '@tiptap/vue-3'
import { computed, onBeforeUnmount, ref, watch } from 'vue'

import {
  MAX_IMAGE_WIDTH_PERCENT,
  MIN_IMAGE_WIDTH_PERCENT,
  normalizeImageWidth,
} from '@/modules/editor/imageSizing'
import { useEditorEditable } from '@/modules/editor/editorEditable'

const props = defineProps(nodeViewProps)

const rootElement = ref<HTMLElement | null>(null)
const imageElement = ref<HTMLImageElement | null>(null)
const dragging = ref(false)
const previewWidth = ref<number | null>(normalizeImageWidth(props.node.attrs.width))
const editable = useEditorEditable(props.editor)
const loadState = ref<'loading' | 'loaded' | 'error'>('loading')
const retryCount = ref(0)

function normalizeAttachmentSrc(raw: string, attachmentId: string | null): string {
  const trimmed = raw.trim()
  if (trimmed) {
    // Normalize absolute same-app attachment URLs (e.g. saved from another dev port like 5173 vs 8123)
    const attachmentPathMatch = trimmed.match(/^https?:\/\/[^/]+(\/api\/attachments\/.+)$/i)
    if (attachmentPathMatch) return attachmentPathMatch[1]
    return trimmed
  }
  return attachmentId ? `/api/attachments/${attachmentId}` : ''
}

const resolvedSrc = computed(() => {
  const raw = String(props.node.attrs.src ?? '')
  const attachmentId = props.node.attrs.attachmentId ? String(props.node.attrs.attachmentId) : null
  const primary = normalizeAttachmentSrc(raw, attachmentId)
  // On first retry, if an attachmentId exists, try the canonical attachment URL directly
  const base = retryCount.value >= 1 && attachmentId ? `/api/attachments/${attachmentId}` : primary
  if (!base) return ''
  if (retryCount.value === 0) return base
  const sep = base.includes('?') ? '&' : '?'
  return `${base}${sep}retry=${retryCount.value}`
})

function handleImageLoad() {
  loadState.value = 'loaded'
}

function handleImageError() {
  if (retryCount.value < 2 && resolvedSrc.value) {
    retryCount.value += 1
    loadState.value = 'loading'
    return
  }
  loadState.value = 'error'
}

function manualReload() {
  retryCount.value += 1
  loadState.value = 'loading'
}

watch(() => [props.node.attrs.src, props.node.attrs.attachmentId], () => {
  retryCount.value = 0
  loadState.value = 'loading'
})

let pointerId: number | null = null
let startX = 0
let startWidth = MIN_IMAGE_WIDTH_PERCENT
let resizeContentWidth = 1
let latestClientX = 0
let resizeFrame: number | undefined

const canResize = computed(() => editable.value && props.selected)
const activeWidth = computed(() => (
  dragging.value ? previewWidth.value : normalizeImageWidth(props.node.attrs.width)
))
const stageStyle = computed(() => (
  activeWidth.value === null ? undefined : { width: `${activeWidth.value}%` }
))
const imageStyle = computed(() => (
  activeWidth.value === null ? undefined : { width: '100%' }
))

function editorContentWidth() {
  const parent = rootElement.value?.parentElement
  if (!parent) return 1

  const styles = window.getComputedStyle(parent)
  const horizontalPadding = Number.parseFloat(styles.paddingLeft) + Number.parseFloat(styles.paddingRight)
  return Math.max(1, parent.clientWidth - (Number.isFinite(horizontalPadding) ? horizontalPadding : 0))
}

function displayedWidthPercent(contentWidth = editorContentWidth()) {
  const imageWidth = imageElement.value?.getBoundingClientRect().width ?? 0
  if (!imageWidth) return MAX_IMAGE_WIDTH_PERCENT
  return normalizeImageWidth((imageWidth / contentWidth) * 100) ?? MAX_IMAGE_WIDTH_PERCENT
}

function applyPointerPosition(clientX: number) {
  const deltaPercent = ((clientX - startX) / resizeContentWidth) * 100
  previewWidth.value = normalizeImageWidth(startWidth + deltaPercent)
}

function flushResizeFrame() {
  if (resizeFrame !== undefined) {
    window.cancelAnimationFrame(resizeFrame)
    resizeFrame = undefined
  }
}

function removePointerListeners() {
  flushResizeFrame()
  window.removeEventListener('pointermove', handlePointerMove)
  window.removeEventListener('pointerup', finishResize)
  window.removeEventListener('pointercancel', cancelResize)
  pointerId = null
}

function startResize(event: PointerEvent) {
  if (!canResize.value) return

  event.preventDefault()
  event.stopPropagation()
  pointerId = event.pointerId
  startX = event.clientX
  resizeContentWidth = editorContentWidth()
  startWidth = normalizeImageWidth(props.node.attrs.width) ?? displayedWidthPercent(resizeContentWidth)
  latestClientX = event.clientX
  previewWidth.value = startWidth
  dragging.value = true

  window.addEventListener('pointermove', handlePointerMove)
  window.addEventListener('pointerup', finishResize)
  window.addEventListener('pointercancel', cancelResize)
}

function handlePointerMove(event: PointerEvent) {
  if (!dragging.value || (pointerId !== null && event.pointerId !== pointerId)) return

  latestClientX = event.clientX
  if (resizeFrame !== undefined) return

  resizeFrame = window.requestAnimationFrame(() => {
    resizeFrame = undefined
    if (dragging.value) applyPointerPosition(latestClientX)
  })
}

function finishResize(event: PointerEvent) {
  if (!dragging.value || (pointerId !== null && event.pointerId !== pointerId)) return

  latestClientX = event.clientX
  flushResizeFrame()
  applyPointerPosition(latestClientX)
  const nextWidth = normalizeImageWidth(previewWidth.value)
  const previousWidth = normalizeImageWidth(props.node.attrs.width)
  dragging.value = false
  removePointerListeners()

  if (nextWidth !== null && nextWidth !== previousWidth) {
    props.updateAttributes({ width: nextWidth })
  }
}

function cancelResize(event: PointerEvent) {
  if (!dragging.value || (pointerId !== null && event.pointerId !== pointerId)) return

  dragging.value = false
  previewWidth.value = normalizeImageWidth(props.node.attrs.width)
  removePointerListeners()
}

watch(() => props.node.attrs.width, (value) => {
  if (!dragging.value) previewWidth.value = normalizeImageWidth(value)
})

onBeforeUnmount(() => removePointerListeners())
</script>

<template>
  <NodeViewWrapper
    ref="rootElement"
    class="resizable-image-node"
    :class="{ 'is-selected': selected, 'is-resizing': dragging }"
  >
    <div class="resizable-image-stage" :style="stageStyle">
      <div v-if="!resolvedSrc || loadState === 'error'" class="resizable-image-fallback" role="img" :aria-label="String(node.attrs.alt || '图片加载失败')">
        <IconPhotoOff :size="18" aria-hidden="true" />
        <span>{{ node.attrs.alt ? `图片无法显示：${node.attrs.alt}` : '图片暂时无法显示' }}</span>
        <button v-if="resolvedSrc" type="button" class="resizable-image-retry" @click.stop="manualReload">
          <IconRefresh :size="13" />
          <span>重试</span>
        </button>
      </div>
      <img
        v-else
        ref="imageElement"
        :src="resolvedSrc"
        :alt="String(node.attrs.alt ?? '')"
        :title="node.attrs.title ? String(node.attrs.title) : undefined"
        :style="imageStyle"
        draggable="false"
        @load="handleImageLoad"
        @error="handleImageError"
      />
      <button
        v-if="canResize && loadState !== 'error'"
        type="button"
        class="image-resize-handle"
        aria-label="拖拽调整图片大小"
        :title="`拖拽调整图片大小（${MIN_IMAGE_WIDTH_PERCENT}%–${MAX_IMAGE_WIDTH_PERCENT}%）`"
        @pointerdown="startResize"
      />
    </div>
  </NodeViewWrapper>
</template>

<style scoped>
.resizable-image-fallback {
  display: inline-flex;
  align-items: center;
  gap: 8px;
  padding: 12px 16px;
  border: 1px dashed var(--color-border);
  border-radius: var(--radius-md);
  background: var(--color-bg-subtle);
  color: var(--color-text-tertiary);
  font-size: var(--font-size-caption);
  line-height: var(--line-height-normal);
}
.resizable-image-retry {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  height: 24px;
  padding: 0 8px;
  border: 1px solid var(--color-border);
  border-radius: var(--radius-sm);
  background: var(--color-bg-surface);
  color: var(--color-text-secondary);
  font-size: var(--font-size-caption);
  cursor: pointer;
}
.resizable-image-retry:hover {
  color: var(--color-text-primary);
  background: var(--color-bg-hover);
}
</style>
