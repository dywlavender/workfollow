<script setup lang="ts">
import type { Editor } from '@tiptap/core'
import {
  IconAlignCenter,
  IconAlignLeft,
  IconAlignRight,
  IconArrowBackUp,
  IconArrowForwardUp,
  IconCalendar,
  IconChevronDown,
  IconChevronRight,
  IconClearFormatting,
  IconCode,
  IconFileCode,
  IconHighlight,
  IconIndentDecrease,
  IconIndentIncrease,
  IconInfoCircle,
  IconLayoutColumns,
  IconLink,
  IconList,
  IconListCheck,
  IconListNumbers,
  IconMathFunction,
  IconPaperclip,
  IconPlus,
  IconPresentation,
  IconQuote,
  IconSeparatorHorizontal,
  IconSitemap,
  IconStrikethrough,
  IconTable,
  IconTypography,
} from '@tabler/icons-vue'
import { computed, nextTick, onBeforeUnmount, onMounted, ref, useId, watch } from 'vue'

import EditorColorPalette from '@/components/editor/EditorColorPalette.vue'
import EditorFontSizeSelect from '@/components/editor/EditorFontSizeSelect.vue'
import {
  EDITOR_TONES,
  isEditorTone,
  latestRecentColor,
  normalizeHex,
  type ColorChoice,
  type EditorToneId,
} from '@/modules/editor/colors'
import { clearBlockFormatting, setParagraphStyle } from '@/modules/editor/editing'
import { placeFloatingPanel } from '@/modules/editor/popoverPosition'
import { createColumnLayoutJson, formatLocalIsoDate } from '@/modules/editor/richBlocks'
import { tableColumnLimit } from '@/modules/editor/tableSizing'
import { adjustEditorIndent } from '@/modules/editor/tiptap'

const props = withDefaults(defineProps<{
  editor: Editor | null
  attachment?: boolean
  diagram?: boolean
  nativeStyle?: boolean
  disabled?: boolean
}>(), { attachment: false, diagram: false, nativeStyle: false, disabled: false })

const emit = defineEmits<{
  link: [anchor?: DOMRect]
  attachment: []
  diagram: []
  fileCard: []
}>()

const colorMenuOpen = ref<'text' | 'highlight' | null>(null)
const colorMenuTrigger = ref<HTMLButtonElement | null>(null)
const colorPalette = ref<HTMLElement | null>(null)
const colorPaletteId = useId()
const colorPaletteTarget = computed(() => colorMenuTrigger.value?.closest('.dialog-backdrop') ?? 'body')
const blockMenuOpen = ref(false)
const alignMenuOpen = ref(false)
const insertMenuOpen = ref(false)
const tableMenuOpen = ref(false)
const tableRows = Array.from({ length: 8 }, (_, index) => index + 1)
const editorContentWidth = ref(0)
const hoveredTableSize = ref({ rows: 3, cols: 3 })
const stateTick = ref(0)
const maxTableColumns = computed(() => tableColumnLimit(editorContentWidth.value))
const tableColumns = computed(() => Array.from({ length: maxTableColumns.value }, (_, index) => index + 1))
const tableCells = computed(() => tableRows.flatMap((row) => tableColumns.value.map((col) => ({ row, col }))))
const selectedTableSize = computed(() => ({
  rows: hoveredTableSize.value.rows,
  cols: Math.min(hoveredTableSize.value.cols, maxTableColumns.value),
}))
let editorResizeObserver: ResizeObserver | undefined

const activeBlockLabel = computed(() => {
  void stateTick.value
  if (!props.editor || props.editor.isDestroyed) return '正文'
  if (props.editor.isActive('heading', { level: 1 })) return '标题 1'
  if (props.editor.isActive('heading', { level: 2 })) return '标题 2'
  if (props.editor.isActive('heading', { level: 3 })) return '标题 3'
  if (props.editor.isActive('heading', { level: 4 })) return '标题 4'
  if (props.editor.isActive('heading', { level: 5 })) return '标题 5'
  if (props.editor.isActive('heading', { level: 6 })) return '标题 6'
  if (props.editor.isActive('callout')) return '提示卡片'
  if (props.editor.isActive('toggle')) return '折叠块'
  if (props.editor.isActive('blockquote')) return '引用'
  if (props.editor.isActive('codeBlock')) return '代码块'
  return '正文'
})

const activeTextAlign = computed<'left' | 'center' | 'right'>(() => {
  void stateTick.value
  if (!props.editor || props.editor.isDestroyed) return 'left'
  const blockType = props.editor.isActive('heading') ? 'heading' : 'paragraph'
  const align = props.editor.getAttributes(blockType).textAlign
  if (align === 'center' || align === 'right') return align
  return 'left'
})

const currentTextStyle = computed(() => {
  void stateTick.value
  const attrs = props.editor && !props.editor.isDestroyed ? props.editor.getAttributes('textStyle') : {}
  const tone = isEditorTone(attrs?.tone) ? (attrs.tone as EditorToneId) : null
  const hex = !tone ? normalizeHex(attrs?.color) : null
  return { tone, hex }
})

const currentHighlightStyle = computed(() => {
  void stateTick.value
  const attrs = props.editor && !props.editor.isDestroyed ? props.editor.getAttributes('highlight') : {}
  const tone = isEditorTone(attrs?.tone) ? (attrs.tone as EditorToneId) : null
  const hex = !tone ? normalizeHex(attrs?.color) : null
  return { tone, hex }
})

const inkIndicatorStyle = computed(() => {
  const active = currentTextStyle.value
  const recent = latestRecentColor('ink')
  const tone = active.tone ?? recent?.tone
  const hex = active.hex ?? recent?.hex
  if (tone) return { background: `var(--editor-ink-${tone})` }
  if (hex) return { background: hex }
  return undefined
})

const highlightIndicatorStyle = computed(() => {
  const active = currentHighlightStyle.value
  const recent = latestRecentColor('highlight')
  const tone = active.tone ?? recent?.tone
  const hex = active.hex ?? recent?.hex
  if (tone) return { background: `var(--editor-tone-${tone})` }
  if (hex) return { background: hex }
  return { background: 'var(--editor-highlight-default)' }
})

function setBlockType(kind: 'paragraph' | 'h1' | 'h2' | 'h3' | 'h4' | 'blockquote' | 'codeBlock' | 'callout' | 'toggle') {
  if (!props.editor) return
  if (!setParagraphStyle(props.editor.view, kind)) {
    const chain = props.editor.chain().focus()
    if (kind === 'paragraph') chain.setParagraph().run()
    else if (kind === 'h1') chain.toggleHeading({ level: 1 }).run()
    else if (kind === 'h2') chain.toggleHeading({ level: 2 }).run()
    else if (kind === 'h3') chain.toggleHeading({ level: 3 }).run()
    else if (kind === 'h4') chain.toggleHeading({ level: 4 }).run()
    else if (kind === 'blockquote') chain.toggleBlockquote().run()
    else if (kind === 'codeBlock') chain.toggleCodeBlock().run()
    else if (kind === 'callout') chain.insertContent({ type: 'callout', content: [{ type: 'paragraph' }] }).run()
    else if (kind === 'toggle') chain.insertContent({ type: 'toggle', content: [{ type: 'paragraph' }] }).run()
  }
  blockMenuOpen.value = false
}

function setTextAlign(align: 'left' | 'center' | 'right') {
  if (!props.editor) return
  const value = align === 'left' ? null : align
  const target = props.editor.isActive('heading') ? 'heading' : 'paragraph'
  props.editor.chain().focus().updateAttributes(target, { textAlign: value }).run()
  alignMenuOpen.value = false
}

function clearFormatting() {
  if (!props.editor) return
  clearBlockFormatting(props.editor.view)
}

function changeIndent(delta: 1 | -1) {
  if (!props.editor) return
  adjustEditorIndent(props.editor, delta)
}

function applyTextColor(choice: ColorChoice | null) {
  const ed = props.editor
  colorMenuOpen.value = null
  if (!ed) return
  if (!choice) {
    ed.chain().focus().setMark('textStyle', { color: null, tone: null }).removeEmptyTextStyle().run()
  } else if (choice.tone) {
    ed.chain().focus().setMark('textStyle', { color: EDITOR_TONES[choice.tone].ink, tone: choice.tone }).run()
  } else if (choice.hex) {
    ed.chain().focus().setMark('textStyle', { color: choice.hex, tone: null }).run()
  }
}

function applyHighlightColor(choice: ColorChoice | null) {
  const ed = props.editor
  colorMenuOpen.value = null
  if (!ed) return
  if (!choice) {
    ed.chain().focus().unsetHighlight().run()
  } else if (choice.tone) {
    ed.chain().focus().setHighlight({ color: EDITOR_TONES[choice.tone].fill, tone: choice.tone } as any).run()
  } else if (choice.hex) {
    ed.chain().focus().setHighlight({ color: choice.hex, tone: null } as any).run()
  }
}

function closeAllMenus() {
  colorMenuOpen.value = null
  tableMenuOpen.value = false
  blockMenuOpen.value = false
  alignMenuOpen.value = false
  insertMenuOpen.value = false
}

function toggleColorMenu(menu: 'text' | 'highlight', event: MouseEvent) {
  const wasOpen = colorMenuOpen.value === menu
  closeAllMenus()
  if (wasOpen) return
  colorMenuTrigger.value = event.currentTarget as HTMLButtonElement
  colorMenuOpen.value = menu
  if (event.detail === 0) {
    void nextTick(() => colorPalette.value?.focus({ preventScroll: true }))
  }
}

function positionColorPalette() {
  const trigger = colorMenuTrigger.value
  const panel = colorPalette.value
  if (trigger && panel) placeFloatingPanel(panel, trigger.getBoundingClientRect())
}

function dismissColorPalette(event: KeyboardEvent) {
  if (event.key !== 'Escape' || !colorMenuOpen.value) return
  event.preventDefault()
  event.stopPropagation()
  const restoreFocus = colorPalette.value?.contains(document.activeElement)
  colorMenuOpen.value = null
  if (restoreFocus) colorMenuTrigger.value?.focus({ preventScroll: true })
}

watch(colorMenuOpen, (menu, _, onCleanup) => {
  if (!menu) return
  positionColorPalette()
  window.addEventListener('resize', positionColorPalette)
  window.addEventListener('scroll', positionColorPalette, { capture: true, passive: true })
  document.addEventListener('keydown', dismissColorPalette)
  onCleanup(() => {
    window.removeEventListener('resize', positionColorPalette)
    window.removeEventListener('scroll', positionColorPalette, true)
    document.removeEventListener('keydown', dismissColorPalette)
  })
}, { flush: 'post' })

function measureEditorWidth() {
  if (!props.editor || props.editor.isDestroyed) return
  const editorElement = props.editor.view?.dom
  if (!editorElement) return
  const styles = window.getComputedStyle(editorElement)
  editorContentWidth.value = Math.max(
    0,
    editorElement.clientWidth - Number.parseFloat(styles.paddingLeft || '0') - Number.parseFloat(styles.paddingRight || '0'),
  )
}

function toggleTableMenu() {
  colorMenuOpen.value = null
  blockMenuOpen.value = false
  alignMenuOpen.value = false
  insertMenuOpen.value = false
  tableMenuOpen.value = !tableMenuOpen.value
  if (!tableMenuOpen.value) return
  measureEditorWidth()
  hoveredTableSize.value = { rows: 3, cols: Math.min(3, maxTableColumns.value) }
}

function insertTable(rows: number, cols: number) {
  props.editor?.chain().focus().insertTable({ rows, cols, withHeaderRow: true }).run()
  tableMenuOpen.value = false
}

function runInsert(
  kind:
    | 'code'
    | 'mermaid'
    | 'carousel'
    | 'math'
    | 'table'
    | 'callout'
    | 'toggle'
    | 'twoColumns'
    | 'threeColumns'
    | 'dateChip'
    | 'hr'
    | 'attachment'
    | 'fileCard'
    | 'diagram',
) {
  insertMenuOpen.value = false
  const ed = props.editor
  if (!ed) return
  if (kind === 'code') ed.chain().focus().toggleCodeBlock().run()
  else if (kind === 'mermaid') {
    ed.chain().focus().insertContent({
      type: 'codeBlock',
      attrs: { language: 'mermaid' },
      content: [{ type: 'text', text: 'flowchart LR\n  A[开始] --> B[处理] --> C[完成]' }],
    }).run()
  } else if (kind === 'carousel') {
    ed.chain().focus().insertContent({
      type: 'codeBlock',
      attrs: { language: 'carousel' },
      content: [{ type: 'text', text: '# 第一页\n\n内容摘要\n\n<!-- slide -->\n\n# 第二页\n\n更多内容' }],
    }).run()
  } else if (kind === 'math') {
    ed.chain().focus().insertContent({ type: 'mathBlock', attrs: { latex: '' } }).run()
    window.requestAnimationFrame(() => {
      const btns = ed.view.dom.querySelectorAll<HTMLButtonElement>('.wf-math-block .wf-math-btn')
      btns[btns.length - 1]?.click()
    })
  } else if (kind === 'table') {
    ed.chain().focus().insertTable({ rows: 3, cols: 3, withHeaderRow: true }).run()
  } else if (kind === 'callout') {
    ed.chain().focus().insertContent({ type: 'callout', attrs: { kind: 'note' }, content: [{ type: 'paragraph' }] }).run()
  } else if (kind === 'toggle') {
    ed.chain().focus().insertContent({ type: 'toggle', attrs: { label: '', collapsed: false }, content: [{ type: 'paragraph' }] }).run()
  } else if (kind === 'twoColumns') {
    ed.chain().focus().insertContent(createColumnLayoutJson(2)).run()
  } else if (kind === 'threeColumns') {
    ed.chain().focus().insertContent(createColumnLayoutJson(3)).run()
  } else if (kind === 'dateChip') {
    ed.chain().focus().insertContent({ type: 'dateChip', attrs: { date: formatLocalIsoDate() } }).run()
  } else if (kind === 'hr') {
    ed.chain().focus().setHorizontalRule().run()
  } else if (kind === 'attachment') {
    emit('attachment')
  } else if (kind === 'fileCard') {
    emit('fileCard')
  } else if (kind === 'diagram') {
    emit('diagram')
  }
}

let stateSyncFrame = 0

function onEditorTransaction(payload?: { transaction?: { docChanged?: boolean; selectionSet?: boolean; storedMarksSet?: boolean } }) {
  const tr = payload?.transaction
  if (tr && !tr.docChanged && !tr.selectionSet && !tr.storedMarksSet) return
  if (stateSyncFrame) return
  stateSyncFrame = window.requestAnimationFrame(() => {
    stateSyncFrame = 0
    stateTick.value += 1
  })
}

function bindEditor(nextEditor: Editor | null, prevEditor?: Editor | null) {
  prevEditor?.off('transaction', onEditorTransaction)
  if (stateSyncFrame) {
    window.cancelAnimationFrame(stateSyncFrame)
    stateSyncFrame = 0
  }
  editorResizeObserver?.disconnect()
  editorResizeObserver = undefined
  if (!nextEditor || nextEditor.isDestroyed) return
  nextEditor.on('transaction', onEditorTransaction)
  stateTick.value += 1
  void nextTick(() => {
    if (props.editor !== nextEditor || nextEditor.isDestroyed || !nextEditor.view?.dom) return
    measureEditorWidth()
    editorResizeObserver = new ResizeObserver(measureEditorWidth)
    editorResizeObserver.observe(nextEditor.view.dom)
  })
}

watch(() => props.editor, (nextEditor, prevEditor) => {
  colorMenuOpen.value = null
  bindEditor(nextEditor, prevEditor)
})

watch(() => props.disabled, (disabled) => {
  if (disabled) colorMenuOpen.value = null
})

onMounted(() => {
  document.addEventListener('click', closeAllMenus)
  bindEditor(props.editor)
})
onBeforeUnmount(() => {
  if (stateSyncFrame) {
    window.cancelAnimationFrame(stateSyncFrame)
    stateSyncFrame = 0
  }
  document.removeEventListener('click', closeAllMenus)
  props.editor?.off('transaction', onEditorTransaction)
  editorResizeObserver?.disconnect()
})
</script>

<template>
  <div class="editor-toolbar" :class="{ 'is-native-toolbar': nativeStyle, 'is-pending': !editor || disabled }" role="toolbar" aria-label="编辑工具栏">
    <template v-if="nativeStyle">
      <button type="button" title="撤销 (⌘Z)" aria-label="撤销" :disabled="!editor?.can().undo()" @mousedown.prevent @click="editor?.chain().focus().undo().run()"><IconArrowBackUp :size="15" /></button>
      <button type="button" title="重做 (⇧⌘Z)" aria-label="重做" :disabled="!editor?.can().redo()" @mousedown.prevent @click="editor?.chain().focus().redo().run()"><IconArrowForwardUp :size="15" /></button>
      <span class="native-tb-sep" aria-hidden="true" />
      <div class="native-tb-dropdown-host" @click.stop>
        <button type="button" class="native-tb-block-trigger" title="段落与块样式" aria-haspopup="menu" :aria-expanded="blockMenuOpen" @mousedown.prevent @click="blockMenuOpen = !blockMenuOpen; alignMenuOpen = false; colorMenuOpen = null; tableMenuOpen = false; insertMenuOpen = false">
          <IconTypography :size="14" class="native-tb-trigger-icon" />
          <span class="native-tb-block-label">{{ activeBlockLabel }}</span>
          <IconChevronDown :size="12" class="native-tb-trigger-icon" />
        </button>
        <div v-if="blockMenuOpen" class="note-native-popover-menu" role="menu" aria-label="切换段落类型">
          <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: activeBlockLabel === '正文' }" @mousedown.prevent @click="setBlockType('paragraph')">正文</button>
          <button type="button" role="menuitem" class="note-native-popover-item is-h1" :class="{ selected: activeBlockLabel === '标题 1' }" @mousedown.prevent @click="setBlockType('h1')">标题 1</button>
          <button type="button" role="menuitem" class="note-native-popover-item is-h2" :class="{ selected: activeBlockLabel === '标题 2' }" @mousedown.prevent @click="setBlockType('h2')">标题 2</button>
          <button type="button" role="menuitem" class="note-native-popover-item is-h3" :class="{ selected: activeBlockLabel === '标题 3' }" @mousedown.prevent @click="setBlockType('h3')">标题 3</button>
          <button type="button" role="menuitem" class="note-native-popover-item is-h4" :class="{ selected: activeBlockLabel === '标题 4' }" @mousedown.prevent @click="setBlockType('h4')">标题 4</button>
          <span class="note-native-popover-sep" aria-hidden="true" />
          <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: activeBlockLabel === '引用' }" @mousedown.prevent @click="setBlockType('blockquote')"><IconQuote :size="14" />引用</button>
          <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: activeBlockLabel === '代码块' }" @mousedown.prevent @click="setBlockType('codeBlock')"><IconFileCode :size="14" />代码块</button>
          <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: activeBlockLabel === '提示卡片' }" @mousedown.prevent @click="setBlockType('callout')"><IconInfoCircle :size="14" />提示卡片</button>
          <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: activeBlockLabel === '折叠块' }" @mousedown.prevent @click="setBlockType('toggle')"><IconChevronRight :size="14" />折叠块</button>
        </div>
      </div>
      <EditorFontSizeSelect :editor="editor" compact />
      <span class="native-tb-sep" aria-hidden="true" />
    </template>
    <template v-else>
      <button type="button" :class="{ active: editor?.isActive('heading', { level: 2 }) }" title="标题" aria-label="二级标题" @mousedown.prevent @click="editor?.chain().focus().toggleHeading({ level: 2 }).run()">H2</button>
      <EditorFontSizeSelect v-if="editor" :editor="editor" />
    </template>

    <button type="button" :class="{ active: editor?.isActive('bold') }" title="粗体 (⌘B)" aria-label="粗体" @mousedown.prevent @click="editor?.chain().focus().toggleBold().run()"><strong>B</strong></button>
    <button type="button" :class="{ active: editor?.isActive('italic') }" title="斜体 (⌘I)" aria-label="斜体" @mousedown.prevent @click="editor?.chain().focus().toggleItalic().run()"><em>I</em></button>
    <button type="button" :class="{ active: editor?.isActive('underline') }" title="下划线 (⌘U)" aria-label="下划线" @mousedown.prevent @click="editor?.chain().focus().toggleUnderline().run()"><u>U</u></button>
    <button v-if="nativeStyle" type="button" :class="{ active: editor?.isActive('strike') }" title="删除线 (⇧⌘X)" aria-label="删除线" @mousedown.prevent @click="editor?.chain().focus().toggleStrike().run()"><IconStrikethrough :size="15" /></button>
    <button v-if="nativeStyle" type="button" title="行内代码 (⌘E)" aria-label="行内代码" :class="{ active: editor?.isActive('code') }" @mousedown.prevent @click="editor?.chain().focus().toggleCode().run()"><IconCode :size="15" /></button>

    <div class="note-color-host" @click.stop>
      <button
        type="button"
        class="note-color-trigger native-tb-color-btn"
        :class="{ active: Boolean(currentTextStyle.tone || currentTextStyle.hex) }"
        title="文字颜色"
        aria-label="文字颜色"
        aria-haspopup="dialog"
        :aria-expanded="colorMenuOpen === 'text'"
        :aria-controls="colorMenuOpen === 'text' ? colorPaletteId : undefined"
        @mousedown.prevent
        @click="toggleColorMenu('text', $event)"
      >
        <strong>A</strong>
        <span class="native-tb-color-bar" :style="inkIndicatorStyle" aria-hidden="true" />
      </button>
    </div>

    <div class="note-color-host" @click.stop>
      <button
        type="button"
        class="note-color-trigger native-tb-color-btn"
        :class="{ active: Boolean(currentHighlightStyle.tone || currentHighlightStyle.hex || editor?.isActive('highlight')) }"
        title="背景高亮 (⌥⌘H)"
        aria-label="背景高亮"
        aria-haspopup="dialog"
        :aria-expanded="colorMenuOpen === 'highlight'"
        :aria-controls="colorMenuOpen === 'highlight' ? colorPaletteId : undefined"
        @mousedown.prevent
        @click="toggleColorMenu('highlight', $event)"
      >
        <IconHighlight :size="14" />
        <span class="native-tb-color-bar" :style="highlightIndicatorStyle" aria-hidden="true" />
      </button>
    </div>

    <Teleport :to="colorPaletteTarget">
      <div
        v-if="colorMenuOpen"
        :id="colorPaletteId"
        ref="colorPalette"
        class="wf-toolbar-palette-pop"
        role="dialog"
        :aria-label="colorMenuOpen === 'text' ? '文字颜色' : '背景高亮'"
        tabindex="-1"
        @click.stop
      >
        <EditorColorPalette
          v-if="colorMenuOpen === 'text'"
          axis="ink"
          label="文字颜色"
          allow-hex
          recent-actions
          :current-tone="currentTextStyle.tone"
          :current-hex="currentTextStyle.hex"
          @select="applyTextColor"
        />
        <EditorColorPalette
          v-else
          axis="highlight"
          label="背景高亮"
          allow-hex
          recent-actions
          :current-tone="currentHighlightStyle.tone"
          :current-hex="currentHighlightStyle.hex"
          @select="applyHighlightColor"
        />
      </div>
    </Teleport>

    <button v-if="nativeStyle" type="button" title="清除格式" aria-label="清除格式" @mousedown.prevent @click="clearFormatting"><IconClearFormatting :size="15" /></button>

    <template v-if="nativeStyle">
      <span class="native-tb-sep" aria-hidden="true" />
      <div class="native-tb-dropdown-host" @click.stop>
        <button type="button" title="对齐方式" aria-label="对齐方式" aria-haspopup="menu" :aria-expanded="alignMenuOpen" @mousedown.prevent @click="alignMenuOpen = !alignMenuOpen; blockMenuOpen = false; colorMenuOpen = null; tableMenuOpen = false; insertMenuOpen = false">
          <IconAlignCenter v-if="activeTextAlign === 'center'" :size="15" />
          <IconAlignRight v-else-if="activeTextAlign === 'right'" :size="15" />
          <IconAlignLeft v-else :size="15" />
        </button>
        <div v-if="alignMenuOpen" class="note-native-popover-menu" role="menu" aria-label="选择对齐方式">
          <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: activeTextAlign === 'left' }" @mousedown.prevent @click="setTextAlign('left')"><IconAlignLeft :size="14" />左对齐</button>
          <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: activeTextAlign === 'center' }" @mousedown.prevent @click="setTextAlign('center')"><IconAlignCenter :size="14" />居中对齐</button>
          <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: activeTextAlign === 'right' }" @mousedown.prevent @click="setTextAlign('right')"><IconAlignRight :size="14" />右对齐</button>
        </div>
      </div>
    </template>

    <button type="button" title="减少缩进 (Shift+Tab)" aria-label="减少缩进" @mousedown.prevent @click="changeIndent(-1)"><IconIndentDecrease :size="15" /></button>
    <button type="button" title="增加缩进 (Tab)" aria-label="增加缩进" @mousedown.prevent @click="changeIndent(1)"><IconIndentIncrease :size="15" /></button>

    <span v-if="nativeStyle" class="native-tb-sep" aria-hidden="true" />
    <button type="button" title="无序列表" aria-label="无序列表" :class="{ active: editor?.isActive('bulletList') }" @mousedown.prevent @click="editor?.chain().focus().toggleBulletList().run()"><IconList :size="15" /></button>
    <button type="button" title="有序列表" aria-label="有序列表" :class="{ active: editor?.isActive('orderedList') }" @mousedown.prevent @click="editor?.chain().focus().toggleOrderedList().run()"><IconListNumbers :size="15" /></button>
    <button type="button" title="检查清单" aria-label="检查清单" :class="{ active: editor?.isActive('taskList') }" @mousedown.prevent @click="editor?.chain().focus().toggleTaskList().run()"><IconListCheck :size="15" /></button>

    <span v-if="nativeStyle" class="native-tb-sep" aria-hidden="true" />
    <button type="button" title="引用" aria-label="引用" :class="{ active: editor?.isActive('blockquote') }" @mousedown.prevent @click="editor?.chain().focus().toggleBlockquote().run()"><IconQuote :size="15" /></button>
    <button type="button" title="代码块" aria-label="代码块" :class="{ active: editor?.isActive('codeBlock') }" @mousedown.prevent @click="editor?.chain().focus().toggleCodeBlock().run()"><IconFileCode v-if="nativeStyle" :size="15" /><IconCode v-else :size="15" /></button>
    <div class="table-insert-host" @click.stop>
      <button type="button" :class="{ active: tableMenuOpen }" title="插入表格" aria-label="插入表格" aria-haspopup="dialog" :aria-expanded="tableMenuOpen" @mousedown.prevent @click="toggleTableMenu"><IconTable :size="15" /></button>
      <section v-if="tableMenuOpen" class="table-size-picker" role="dialog" aria-label="选择表格大小">
        <strong>{{ selectedTableSize.rows }} 行 × {{ selectedTableSize.cols }} 列</strong>
        <div class="table-size-grid" :style="{ '--table-picker-columns': maxTableColumns }" role="grid">
          <button
            v-for="cell in tableCells"
            :key="`${cell.row}-${cell.col}`"
            type="button"
            role="gridcell"
            :class="{ selected: cell.row <= selectedTableSize.rows && cell.col <= selectedTableSize.cols }"
            :aria-label="`插入 ${cell.row} 行 ${cell.col} 列表格`"
            @mouseenter="hoveredTableSize = { rows: cell.row, cols: cell.col }"
            @focus="hoveredTableSize = { rows: cell.row, cols: cell.col }"
            @mousedown.prevent
            @click="insertTable(cell.row, cell.col)"
          />
        </div>
        <small>最多可选 {{ maxTableColumns }} 列，已按编辑区宽度调整</small>
      </section>
    </div>

    <button v-if="attachment" type="button" title="图片或附件" aria-label="图片或附件" @mousedown.prevent @click="emit('attachment')"><IconPaperclip :size="15" /></button>
    <button type="button" title="链接 (⌥⌘K)" aria-label="链接" :class="{ active: editor?.isActive('link') }" @mousedown.prevent @click="emit('link', ($event.currentTarget as HTMLElement).getBoundingClientRect())"><IconLink :size="15" /></button>
    <button v-if="diagram && !nativeStyle" type="button" title="流程图（drawio）" aria-label="插入流程图" @mousedown.prevent @click="emit('diagram')"><IconSitemap :size="15" /></button>

    <template v-if="nativeStyle">
      <span class="native-tb-sep" aria-hidden="true" />
      <div class="native-tb-dropdown-host" @click.stop>
        <button type="button" class="native-tb-insert-trigger" title="插入内容块" aria-haspopup="menu" :aria-expanded="insertMenuOpen" @mousedown.prevent @click="insertMenuOpen = !insertMenuOpen; blockMenuOpen = false; alignMenuOpen = false; colorMenuOpen = null; tableMenuOpen = false">
          <IconPlus :size="13" />
          <span>插入</span>
          <IconChevronDown :size="11" />
        </button>
        <div v-if="insertMenuOpen" class="note-native-popover-menu align-right wf-insert-menu" role="menu" aria-label="插入内容块">
          <div class="note-native-popover-title">结构块</div>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('callout')"><IconInfoCircle :size="14" />提示卡片</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('toggle')"><IconChevronRight :size="14" />折叠块</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('twoColumns')"><IconLayoutColumns :size="14" />两栏布局</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('threeColumns')"><IconLayoutColumns :size="14" />三栏布局</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('dateChip')"><IconCalendar :size="14" />日期芯片</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('hr')"><IconSeparatorHorizontal :size="14" />分割线</button>
          <span class="note-native-popover-sep" aria-hidden="true" />
          <div class="note-native-popover-title">媒体与图表</div>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('code')"><IconCode :size="14" />代码块</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('mermaid')"><IconSitemap :size="14" />Mermaid 图表</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('carousel')"><IconPresentation :size="14" />幻灯片轮播</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('math')"><IconMathFunction :size="14" />数学公式 (LaTeX)</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('table')"><IconTable :size="14" />表格 (3×3)</button>
          <button v-if="diagram" type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('diagram')"><IconSitemap :size="14" />流程图 (drawio)</button>
          <button v-if="attachment" type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('fileCard')"><IconPaperclip :size="14" />文件卡片</button>
          <button v-if="attachment" type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('attachment')"><IconPaperclip :size="14" />图片或附件</button>
        </div>
      </div>
    </template>
  </div>
</template>
