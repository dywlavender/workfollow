<script setup lang="ts">
import {
  IconCheck,
  IconChevronDown,
  IconChevronLeft,
  IconChevronRight,
  IconCopy,
  IconDownload,
  IconHash,
  IconMaximize,
  IconPhoto,
  IconTextWrap,
} from '@tabler/icons-vue'
import { NodeViewContent, nodeViewProps, NodeViewWrapper } from '@tiptap/vue-3'
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'

import {
  CODE_LANGUAGE_OPTIONS,
  formatCodeLangLabel,
  normalizeCodeLang,
} from '@/modules/editor/codeHighlight'
import { useEditorEditable } from '@/modules/editor/editorEditable'
import { showEditorLightbox } from '@/modules/editor/lightbox'
import { renderMermaidDiagram } from '@/modules/editor/mermaidRenderer'
import { placeFloatingPanel } from '@/modules/editor/popoverPosition'
import { useSharedDarkMode } from '@/modules/editor/themeMode'

let carouselRenderer: ((source: string) => string) | null = null
async function loadCarouselRenderer(): Promise<(source: string) => string> {
  if (!carouselRenderer) {
    const mod = await import('@/modules/editor/markdownCodec')
    carouselRenderer = mod.renderCarouselSlideHtml
  }
  return carouselRenderer
}

const props = defineProps(nodeViewProps)

const copied = ref(false)
const copiedPng = ref(false)
let copyTimer: number | undefined
let pngTimer: number | undefined

const langMenuOpen = ref(false)
const langQuery = ref('')
const langTriggerRef = ref<HTMLButtonElement | null>(null)
const langMenuRef = ref<HTMLElement | null>(null)
const langSearchRef = ref<HTMLInputElement | null>(null)

const previewMode = ref<'split' | 'preview' | 'code'>('split')
const mermaidSvg = ref('')
const mermaidError = ref<string | null>(null)
const mermaidLoading = ref(false)
const mermaidContainerRef = ref<HTMLElement | null>(null)
const slideIndex = ref(0)
const isDarkMode = useSharedDarkMode()
let mermaidTimer: number | undefined
let mermaidRequestId = 0

function patchCodeAttrs(attrs: Record<string, unknown>) {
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

const language = computed({
  get: () => normalizeCodeLang(props.node.attrs.language),
  set: (value: string) => {
    patchCodeAttrs({ language: value || null })
  },
})

const languageLabel = computed(() => formatCodeLangLabel(language.value))

const filteredLanguages = computed(() => {
  const q = langQuery.value.trim().toLowerCase()
  if (!q) return CODE_LANGUAGE_OPTIONS
  return CODE_LANGUAGE_OPTIONS.filter((opt) =>
    opt.label.toLowerCase().includes(q)
    || opt.value.toLowerCase().includes(q)
    || opt.keywords.toLowerCase().includes(q),
  )
})

const filename = computed({
  get: () => String(props.node.attrs.filename ?? ''),
  set: (value: string) => {
    patchCodeAttrs({ filename: value || null })
  },
})

const isMermaid = computed(() => language.value === 'mermaid')
const isCarousel = computed(() => language.value === 'carousel')
const hasPreview = computed(() => isMermaid.value || isCarousel.value)
const showLineNumbers = computed(() => Boolean(props.node.attrs.lineNumbers))
const wrapLines = computed(() => Boolean(props.node.attrs.wrap))
const editable = useEditorEditable(props.editor)
const codeText = computed(() => props.node.textContent ?? '')

const carouselSlides = computed(() => {
  if (!isCarousel.value) return []
  return codeText.value
    .split(/^\s*<!--\s*slide\s*-->\s*$/gim)
    .map((s) => s.trim())
    .filter(Boolean)
})

const currentSlideHtml = ref('')
let slideRenderSeq = 0

watch([isCarousel, carouselSlides, slideIndex, previewMode], ([carousel, slides, idx, mode]) => {
  if (!carousel || mode === 'code' || !slides.length) {
    currentSlideHtml.value = ''
    return
  }
  const safeIdx = Math.max(0, Math.min(idx, slides.length - 1))
  const source = slides[safeIdx]
  if (carouselRenderer) {
    currentSlideHtml.value = carouselRenderer(source)
    return
  }
  const seq = ++slideRenderSeq
  void loadCarouselRenderer().then((render) => {
    if (seq !== slideRenderSeq) return
    currentSlideHtml.value = render(source)
  })
}, { immediate: true })

watch(carouselSlides, (slides) => {
  if (slideIndex.value >= slides.length) slideIndex.value = Math.max(0, slides.length - 1)
})

async function toggleLangMenu() {
  if (!editable.value) return
  langMenuOpen.value = !langMenuOpen.value
  if (!langMenuOpen.value) return
  langQuery.value = ''
  await nextTick()
  if (langMenuRef.value && langTriggerRef.value) {
    placeFloatingPanel(langMenuRef.value, langTriggerRef.value.getBoundingClientRect())
  }
  langSearchRef.value?.focus()
}

function chooseLanguage(value: string) {
  language.value = value
  langMenuOpen.value = false
  if (value === 'mermaid' || value === 'carousel') {
    previewMode.value = codeText.value.trim() ? 'preview' : 'split'
  }
}

function onDocPointerDown(event: PointerEvent) {
  if (!langMenuOpen.value) return
  const target = event.target as Node | null
  if (!langMenuRef.value?.contains(target) && !langTriggerRef.value?.contains(target)) {
    langMenuOpen.value = false
  }
}

function scheduleMermaidRender() {
  window.clearTimeout(mermaidTimer)
  if (!isMermaid.value || previewMode.value === 'code') return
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
      // Keep the last valid SVG rendered so editing doesn't flicker away.
      mermaidError.value = result.error
    } else {
      mermaidSvg.value = result.svg
      mermaidError.value = null
    }
  }, 200)
}

watch([isMermaid, codeText, previewMode, isDarkMode], () => {
  scheduleMermaidRender()
}, { immediate: true })

onMounted(() => {
  document.addEventListener('pointerdown', onDocPointerDown, true)
})

onBeforeUnmount(() => {
  document.removeEventListener('pointerdown', onDocPointerDown, true)
  window.clearTimeout(copyTimer)
  window.clearTimeout(pngTimer)
  window.clearTimeout(mermaidTimer)
})

function toggleLineNumbers() {
  patchCodeAttrs({ lineNumbers: !showLineNumbers.value })
}

function toggleWrap() {
  patchCodeAttrs({ wrap: !wrapLines.value })
}

async function copyCode() {
  try {
    await navigator.clipboard.writeText(codeText.value)
    copied.value = true
    window.clearTimeout(copyTimer)
    copyTimer = window.setTimeout(() => { copied.value = false }, 1500)
  } catch {
    // Clipboard unavailable.
  }
}

function zoomDiagram() {
  const svg = mermaidContainerRef.value?.querySelector('svg')
  if (svg) showEditorLightbox(svg)
}

function exportMermaidSvg() {
  const svg = mermaidContainerRef.value?.querySelector('svg')
  if (!svg) return
  const name = (filename.value.trim() || 'diagram').replace(/\.svg$/i, '')
  const url = URL.createObjectURL(new Blob([svg.outerHTML], { type: 'image/svg+xml;charset=utf-8' }))
  const a = document.createElement('a')
  a.href = url
  a.download = `${name}.svg`
  a.click()
  URL.revokeObjectURL(url)
}

function copyMermaidPng() {
  const svg = mermaidContainerRef.value?.querySelector('svg')
  if (!svg) return
  const bounds = svg.viewBox?.baseVal
  const width = Math.max(1, bounds?.width || svg.clientWidth || 640)
  const height = Math.max(1, bounds?.height || svg.clientHeight || 360)
  const clone = svg.cloneNode(true) as SVGSVGElement
  clone.setAttribute('width', String(width))
  clone.setAttribute('height', String(height))
  const blobUrl = URL.createObjectURL(new Blob([new XMLSerializer().serializeToString(clone)], { type: 'image/svg+xml' }))
  const img = new Image()
  img.onload = () => {
    URL.revokeObjectURL(blobUrl)
    const canvas = document.createElement('canvas')
    const scale = Math.min(2, 4096 / Math.max(width, height))
    canvas.width = Math.max(1, Math.round(width * scale))
    canvas.height = Math.max(1, Math.round(height * scale))
    const ctx = canvas.getContext('2d')
    if (!ctx) return
    ctx.drawImage(img, 0, 0, canvas.width, canvas.height)
    canvas.toBlob(async (pngBlob) => {
      if (!pngBlob) return
      try {
        if (typeof ClipboardItem !== 'undefined' && navigator.clipboard?.write) {
          await navigator.clipboard.write([new ClipboardItem({ 'image/png': pngBlob })])
          copiedPng.value = true
          window.clearTimeout(pngTimer)
          pngTimer = window.setTimeout(() => { copiedPng.value = false }, 1500)
        } else {
          const dl = URL.createObjectURL(pngBlob)
          const a = document.createElement('a')
          a.href = dl
          a.download = `${filename.value.trim() || 'diagram'}.png`
          a.click()
          URL.revokeObjectURL(dl)
        }
      } catch {
        // Fallback download if clipboard image write is blocked.
        const dl = URL.createObjectURL(pngBlob)
        const a = document.createElement('a')
        a.href = dl
        a.download = `${filename.value.trim() || 'diagram'}.png`
        a.click()
        URL.revokeObjectURL(dl)
      }
    }, 'image/png')
  }
  img.onerror = () => URL.revokeObjectURL(blobUrl)
  img.src = blobUrl
}
</script>

<template>
  <NodeViewWrapper
    class="wf-code-block"
    :class="{
      'is-wrapped': wrapLines,
      'has-line-numbers': showLineNumbers,
      'is-mermaid': isMermaid,
      'is-carousel': isCarousel,
      'is-mermaid-split': hasPreview && previewMode === 'split',
      'is-mermaid-preview': hasPreview && previewMode === 'preview',
    }"
  >
    <div class="wf-code-toolbar" contenteditable="false">
      <button
        ref="langTriggerRef"
        type="button"
        class="wf-code-lang-btn"
        aria-haspopup="listbox"
        :aria-expanded="langMenuOpen"
        :disabled="!editable"
        @mousedown.prevent
        @click="toggleLangMenu"
      >
        <span>{{ languageLabel }}</span>
        <IconChevronDown v-if="editable" :size="12" />
      </button>

      <input
        v-model="filename"
        type="text"
        class="wf-code-filename"
        placeholder="文件名"
        aria-label="代码文件名"
        :readonly="!editable"
      />

      <div v-if="hasPreview" class="wf-mermaid-modes" role="tablist" aria-label="显示模式">
        <button type="button" role="tab" :class="{ active: previewMode === 'preview' }" :aria-selected="previewMode === 'preview'" @click="previewMode = 'preview'">预览</button>
        <button type="button" role="tab" :class="{ active: previewMode === 'split' }" :aria-selected="previewMode === 'split'" @click="previewMode = 'split'">分栏</button>
        <button type="button" role="tab" :class="{ active: previewMode === 'code' }" :aria-selected="previewMode === 'code'" @click="previewMode = 'code'">源码</button>
      </div>

      <div class="wf-code-actions">
        <template v-if="isMermaid && previewMode !== 'code' && mermaidSvg">
          <button type="button" class="wf-code-btn" title="放大查看图表" aria-label="放大查看图表" @click="zoomDiagram">
            <IconMaximize :size="13" />
          </button>
          <button type="button" class="wf-code-btn" :class="{ active: copiedPng }" title="复制为 PNG 图片" aria-label="复制为 PNG 图片" @click="copyMermaidPng">
            <IconCheck v-if="copiedPng" :size="13" />
            <IconPhoto v-else :size="13" />
          </button>
          <button type="button" class="wf-code-btn" title="导出 SVG" aria-label="导出 SVG" @click="exportMermaidSvg">
            <IconDownload :size="13" />
          </button>
        </template>
        <button
          v-if="!hasPreview || previewMode !== 'preview'"
          type="button"
          class="wf-code-btn"
          :class="{ active: showLineNumbers }"
          title="显示行号"
          aria-label="切换行号"
          :aria-pressed="showLineNumbers"
          :disabled="!editable"
          @click="toggleLineNumbers"
        >
          <IconHash :size="13" />
        </button>
        <button
          v-if="!hasPreview || previewMode !== 'preview'"
          type="button"
          class="wf-code-btn"
          :class="{ active: wrapLines }"
          title="自动换行"
          aria-label="切换自动换行"
          :aria-pressed="wrapLines"
          :disabled="!editable"
          @click="toggleWrap"
        >
          <IconTextWrap :size="13" />
        </button>
        <button
          type="button"
          class="wf-code-btn"
          :class="{ active: copied }"
          title="复制源码"
          aria-label="复制源码"
          @click="copyCode"
        >
          <IconCheck v-if="copied" :size="13" />
          <IconCopy v-else :size="13" />
        </button>
      </div>
    </div>

    <div class="wf-code-panes">
      <div v-show="!hasPreview || previewMode !== 'preview'" class="wf-code-body">
        <pre class="wf-code-pre"><NodeViewContent as="code" /></pre>
      </div>

      <div v-if="isMermaid && previewMode !== 'code'" ref="mermaidContainerRef" class="wf-mermaid-preview" contenteditable="false">
        <p v-if="!codeText.trim()" class="wf-mermaid-empty">输入 Mermaid 语法，例如 flowchart LR ...</p>
        <p v-else-if="mermaidLoading && !mermaidSvg" class="wf-mermaid-empty">正在渲染图表…</p>
        <div v-else-if="mermaidSvg" class="wf-mermaid-svg" title="点击放大查看" @click="zoomDiagram" v-html="mermaidSvg" />
        <p v-if="mermaidError" class="wf-mermaid-error" role="status">语法提示：{{ mermaidError }}</p>
      </div>

      <div v-if="isCarousel && previewMode !== 'code'" class="wf-carousel-preview" contenteditable="false">
        <div class="wf-carousel-nav">
          <button type="button" class="wf-code-btn" :disabled="slideIndex <= 0" aria-label="上一页" @click="slideIndex = Math.max(0, slideIndex - 1)">
            <IconChevronLeft :size="14" />
          </button>
          <span>{{ carouselSlides.length ? `${slideIndex + 1} / ${carouselSlides.length}` : '0 / 0' }}</span>
          <button type="button" class="wf-code-btn" :disabled="slideIndex >= carouselSlides.length - 1" aria-label="下一页" @click="slideIndex = Math.min(carouselSlides.length - 1, slideIndex + 1)">
            <IconChevronRight :size="14" />
          </button>
        </div>
        <div v-if="currentSlideHtml" class="wf-carousel-slide" v-html="currentSlideHtml" />
        <p v-else class="wf-mermaid-empty">在源码中编写 Markdown 幻灯片，用 &lt;!-- slide --&gt; 分页。</p>
      </div>
    </div>

    <Teleport to="body">
      <div
        v-if="langMenuOpen"
        ref="langMenuRef"
        class="wf-floating-panel wf-code-lang-menu"
        role="listbox"
        aria-label="选择代码语言"
        @keydown.esc.prevent="langMenuOpen = false"
      >
        <input
          ref="langSearchRef"
          v-model="langQuery"
          type="text"
          class="wf-code-lang-search"
          placeholder="搜索语言（如 ts / py / 数据库）…"
          aria-label="搜索代码语言"
          @keydown.enter.prevent="filteredLanguages[0] && chooseLanguage(filteredLanguages[0].value)"
        />
        <div class="wf-code-lang-list">
          <button
            v-for="item in filteredLanguages"
            :key="item.value || '__plain'"
            type="button"
            role="option"
            class="wf-floating-menu-item"
            :class="{ 'is-selected': language === item.value }"
            :aria-selected="language === item.value"
            @mousedown.prevent
            @click="chooseLanguage(item.value)"
          >
            <span>{{ item.label }}</span>
            <IconCheck v-if="language === item.value" :size="13" />
          </button>
          <p v-if="!filteredLanguages.length" class="wf-code-lang-empty">没有匹配的语言</p>
        </div>
      </div>
    </Teleport>
  </NodeViewWrapper>
</template>
