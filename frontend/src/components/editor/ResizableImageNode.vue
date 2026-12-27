<script setup lang="ts">
import {
  IconAlignCenter,
  IconAlignLeft,
  IconAlignRight,
  IconArrowsHorizontal,
  IconMaximize,
  IconPhotoOff,
  IconRefresh,
  IconReplace,
  IconTrash,
} from '@tabler/icons-vue'
import { NodeViewWrapper, nodeViewProps } from '@tiptap/vue-3'
import { computed, onBeforeUnmount, ref, watch } from 'vue'

import { useEditorEditable } from '@/modules/editor/editorEditable'
import {
  MAX_IMAGE_WIDTH_PERCENT,
  MIN_IMAGE_WIDTH_PERCENT,
  normalizeImageWidth,
} from '@/modules/editor/imageSizing'
import { showEditorLightbox } from '@/modules/editor/lightbox'
import type { WorkFollowImageAlign } from '@/modules/editor/tiptap'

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
  const base = retryCount.value >= 1 && attachmentId ? `/api/attachments/${attachmentId}` : primary
  if (!base) return ''
  if (retryCount.value === 0) return base
  const sep = base.includes('?') ? '&' : '?'
  return `${base}${sep}retry=${retryCount.value}`
})

const align = computed<WorkFollowImageAlign>(() => {
  const raw = props.node.attrs.align as WorkFollowImageAlign | undefined
  return raw === 'left' || raw === 'right' || raw === 'full' ? raw : 'center'
})

function patchImageAttrs(attrs: Record<string, unknown>) {
  const pos = typeof props.getPos === 'function' ? props.getPos() : undefined
  if (typeof pos === 'number' && props.editor.view) {
    const node = props.editor.state.doc.nodeAt(pos)
    if (node) {
      props.editor.view.dispatch(
        props.editor.state.tr
          .setNodeMarkup(pos, undefined, { ...node.attrs, ...attrs })
          .setMeta('uiEvent', 'nodeView'),
      )
      return
    }
  }
  props.updateAttributes(attrs)
}

const caption = computed({
  get: () => String(props.node.attrs.caption ?? ''),
  set: (value: string) => {
    patchImageAttrs({ caption: value.trim() || null })
  },
})

const canReplace = computed(() => Boolean(editable.value && (props.editor.storage.image as { replaceImage?: unknown } | undefined)?.replaceImage))

function setAlign(next: WorkFollowImageAlign) {
  if (!editable.value) return
  patchImageAttrs({ align: next === 'center' ? null : next })
}

function openZoom() {
  if (imageElement.value && loadState.value !== 'error') {
    showEditorLightbox(imageElement.value)
  }
}

function triggerReplace() {
  const storage = props.editor.storage.image as { replaceImage?: (cb: (next: { src: string; alt: string; attachmentId: string }) => void) => void } | undefined
  storage?.replaceImage?.((next) => {
    patchImageAttrs(next)
  })
}

function removeImage() {
  if (!editable.value) return
  props.deleteNode()
}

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
let dragSide: 'left' | 'right' = 'right'
let startX = 0
let startWidth = MIN_IMAGE_WIDTH_PERCENT
let resizeContentWidth = 1
let latestClientX = 0
let resizeFrame: number | undefined

const canResize = computed(() => editable.value && align.value !== 'full')
const activeWidth = computed(() => {
  if (align.value === 'full') return 100
  return dragging.value ? previewWidth.value : normalizeImageWidth(props.node.attrs.width)
})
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
  const direction = dragSide === 'left' ? -1 : 1
  const multiplier = align.value === 'center' ? 2 : 1
  const deltaPercent = ((clientX - startX) * direction * multiplier / resizeContentWidth) * 100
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

function startResize(side: 'left' | 'right', event: PointerEvent) {
  if (!canResize.value) return
  event.preventDefault()
  event.stopPropagation()
  dragSide = side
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
    patchImageAttrs({ width: nextWidth })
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
    class="resizable-image-node wf-image-node"
    :class="{ 'is-selected': selected, 'is-resizing': dragging }"
    :data-align="align"
  >
    <figure class="wf-image-figure">
      <div class="resizable-image-stage wf-image-stage" :style="stageStyle">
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
          :title="node.attrs.title ? String(node.attrs.title) : '点击放大预览'"
          :style="imageStyle"
          draggable="false"
          @load="handleImageLoad"
          @error="handleImageError"
          @click.stop="openZoom"
        />

        <div v-if="loadState !== 'error' && resolvedSrc" class="wf-image-toolbar" contenteditable="false" @mousedown.prevent>
          <template v-if="editable">
            <button type="button" :class="{ active: align === 'left' }" title="左对齐" aria-label="左对齐" @click.stop="setAlign('left')"><IconAlignLeft :size="14" /></button>
            <button type="button" :class="{ active: align === 'center' }" title="居中" aria-label="居中" @click.stop="setAlign('center')"><IconAlignCenter :size="14" /></button>
            <button type="button" :class="{ active: align === 'right' }" title="右对齐" aria-label="右对齐" @click.stop="setAlign('right')"><IconAlignRight :size="14" /></button>
            <button type="button" :class="{ active: align === 'full' }" title="撑满宽度" aria-label="撑满宽度" @click.stop="setAlign('full')"><IconArrowsHorizontal :size="14" /></button>
            <span class="wf-floating-sep" aria-hidden="true" />
          </template>
          <button type="button" title="放大预览" aria-label="放大预览" @click.stop="openZoom"><IconMaximize :size="14" /></button>
          <button v-if="canReplace" type="button" title="替换图片" aria-label="替换图片" @click.stop="triggerReplace"><IconReplace :size="14" /></button>
          <button v-if="editable" type="button" class="is-danger" title="删除图片" aria-label="删除图片" @click.stop="removeImage"><IconTrash :size="14" /></button>
        </div>

        <output v-if="dragging && activeWidth !== null" class="wf-image-width-badge">{{ activeWidth }}%</output>

        <template v-if="canResize && loadState !== 'error'">
          <button
            type="button"
            class="wf-image-resize-handle is-left"
            aria-label="从左侧调整图片大小"
            :title="`拖拽调整图片大小（${MIN_IMAGE_WIDTH_PERCENT}%–${MAX_IMAGE_WIDTH_PERCENT}%）`"
            @pointerdown="startResize('left', $event)"
          />
          <button
            type="button"
            class="wf-image-resize-handle is-right image-resize-handle"
            aria-label="从右侧调整图片大小"
            :title="`拖拽调整图片大小（${MIN_IMAGE_WIDTH_PERCENT}%–${MAX_IMAGE_WIDTH_PERCENT}%）`"
            @pointerdown="startResize('right', $event)"
          />
        </template>
      </div>

      <figcaption v-if="editable || caption" class="wf-image-caption" contenteditable="false">
        <input
          v-if="editable"
          v-model="caption"
          type="text"
          class="wf-image-caption-input"
          placeholder="添加图注…"
          aria-label="图片图注"
          @keydown.enter.prevent="($event.target as HTMLInputElement).blur()"
        />
        <span v-else>{{ caption }}</span>
      </figcaption>
    </figure>
  </NodeViewWrapper>
</template>
