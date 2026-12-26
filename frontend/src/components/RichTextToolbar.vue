<script setup lang="ts">
import type { Editor } from '@tiptap/core'
import {
  IconAlignCenter,
  IconAlignLeft,
  IconAlignRight,
  IconArrowBackUp,
  IconArrowForwardUp,
  IconChevronDown,
  IconClearFormatting,
  IconCode,
  IconFileCode,
  IconHighlight,
  IconIndentDecrease,
  IconIndentIncrease,
  IconLink,
  IconList,
  IconListCheck,
  IconListNumbers,
  IconMinus,
  IconPaperclip,
  IconPlus,
  IconQuote,
  IconSeparatorHorizontal,
  IconSitemap,
  IconStrikethrough,
  IconTable,
  IconTableColumn,
  IconTableRow,
  IconTrash,
  IconTypography,
} from '@tabler/icons-vue'
import { computed, nextTick, onBeforeUnmount, onMounted, ref, watch } from 'vue'

import EditorFontSizeSelect from '@/components/editor/EditorFontSizeSelect.vue'
import { adjustEditorIndent, workFollowHighlightColors, workFollowTextColors } from '@/modules/editor/tiptap'
import { tableColumnLimit } from '@/modules/editor/tableSizing'

const props = withDefaults(defineProps<{
  editor: Editor | null
  attachment?: boolean
  diagram?: boolean
  nativeStyle?: boolean
  disabled?: boolean
}>(), { attachment: false, diagram: false, nativeStyle: false, disabled: false })

const emit = defineEmits<{
  link: []
  attachment: []
  diagram: []
}>()

const colorMenuOpen = ref<'text' | 'highlight' | null>(null)
const blockMenuOpen = ref(false)
const alignMenuOpen = ref(false)
const insertMenuOpen = ref(false)
const tableMenuOpen = ref(false)
const tableActive = ref(false)
const tableRows = Array.from({ length: 8 }, (_, index) => index + 1)
const editorContentWidth = ref(0)
const hoveredTableSize = ref({ rows: 3, cols: 3 })
const maxTableColumns = computed(() => tableColumnLimit(editorContentWidth.value))
const tableColumns = computed(() => Array.from({ length: maxTableColumns.value }, (_, index) => index + 1))
const tableCells = computed(() => tableRows.flatMap((row) => tableColumns.value.map((col) => ({ row, col }))))
const selectedTableSize = computed(() => ({
  rows: hoveredTableSize.value.rows,
  cols: Math.min(hoveredTableSize.value.cols, maxTableColumns.value),
}))
let editorResizeObserver: ResizeObserver | undefined

const activeBlockLabel = computed(() => {
  if (!props.editor || props.editor.isDestroyed) return '正文'
  if (props.editor.isActive('heading', { level: 1 })) return '标题 1'
  if (props.editor.isActive('heading', { level: 2 })) return '标题 2'
  if (props.editor.isActive('heading', { level: 3 })) return '标题 3'
  if (props.editor.isActive('heading', { level: 4 })) return '标题 4'
  return '正文'
})

const activeTextAlign = computed<'left' | 'center' | 'right'>(() => {
  if (!props.editor || props.editor.isDestroyed) return 'left'
  const blockType = props.editor.isActive('heading') ? 'heading' : 'paragraph'
  const align = props.editor.getAttributes(blockType).textAlign
  if (align === 'center' || align === 'right') return align
  return 'left'
})

function setBlockType(kind: 'p' | 'h1' | 'h2' | 'h3' | 'h4') {
  if (!props.editor) return
  const chain = props.editor.chain().focus()
  if (kind === 'p') chain.setParagraph().run()
  else if (kind === 'h1') chain.toggleHeading({ level: 1 }).run()
  else if (kind === 'h2') chain.toggleHeading({ level: 2 }).run()
  else if (kind === 'h3') chain.toggleHeading({ level: 3 }).run()
  else chain.toggleHeading({ level: 4 }).run()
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
  props.editor.chain().focus().unsetAllMarks().clearNodes().run()
}

function changeIndent(delta: 1 | -1) {
  if (!props.editor) return
  adjustEditorIndent(props.editor, delta)
}

function setTextColor(editor: Editor | null, color: string | null) {
  if (!editor) return
  editor.chain().focus().setMark('textStyle', { color }).run()
  colorMenuOpen.value = null
}

function setHighlightColor(editor: Editor | null, color: string | null) {
  if (!editor) return
  const chain = editor.chain().focus()
  if (color) chain.setHighlight({ color }).run()
  else chain.unsetHighlight().run()
  colorMenuOpen.value = null
}

function closeAllMenus() {
  colorMenuOpen.value = null
  tableMenuOpen.value = false
  blockMenuOpen.value = false
  alignMenuOpen.value = false
  insertMenuOpen.value = false
}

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

function refreshTableState() {
  if (!props.editor || props.editor.isDestroyed) {
    tableActive.value = false
    return
  }
  tableActive.value = Boolean(props.editor.isActive('table'))
}

function toggleTableMenu() {
  colorMenuOpen.value = null
  blockMenuOpen.value = false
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

function runTableCommand(command: 'addRowAfter' | 'deleteRow' | 'addColumnAfter' | 'deleteColumn' | 'deleteTable') {
  props.editor?.chain().focus()[command]().run()
}

function runInsert(kind: 'code' | 'mermaid' | 'table' | 'hr' | 'attachment' | 'diagram') {
  insertMenuOpen.value = false
  if (kind === 'code') props.editor?.chain().focus().toggleCodeBlock().run()
  else if (kind === 'mermaid') {
    props.editor?.chain().focus().insertContent({
      type: 'codeBlock',
      attrs: { language: 'mermaid' },
      content: [{ type: 'text', text: 'flowchart LR\n  A[开始] --> B[处理] --> C[完成]' }],
    }).run()
  }
  else if (kind === 'table') props.editor?.chain().focus().insertTable({ rows: 3, cols: 3, withHeaderRow: true }).run()
  else if (kind === 'hr') props.editor?.chain().focus().setHorizontalRule().run()
  else if (kind === 'attachment') emit('attachment')
  else emit('diagram')
}

function bindEditor(nextEditor: Editor | null, prevEditor?: Editor | null) {
  prevEditor?.off('transaction', refreshTableState)
  editorResizeObserver?.disconnect()
  editorResizeObserver = undefined
  if (!nextEditor || nextEditor.isDestroyed) {
    tableActive.value = false
    return
  }
  nextEditor.on('transaction', refreshTableState)
  refreshTableState()
  void nextTick(() => {
    if (props.editor !== nextEditor || nextEditor.isDestroyed || !nextEditor.view?.dom) return
    measureEditorWidth()
    editorResizeObserver = new ResizeObserver(measureEditorWidth)
    editorResizeObserver.observe(nextEditor.view.dom)
  })
}

watch(() => props.editor, (nextEditor, prevEditor) => {
  bindEditor(nextEditor, prevEditor)
})

onMounted(() => {
  document.addEventListener('click', closeAllMenus)
  bindEditor(props.editor)
})
onBeforeUnmount(() => {
  document.removeEventListener('click', closeAllMenus)
  props.editor?.off('transaction', refreshTableState)
  editorResizeObserver?.disconnect()
})
</script>

<template>
  <div class="editor-toolbar" :class="{ 'is-native-toolbar': nativeStyle, 'is-pending': !editor || disabled }" role="toolbar" aria-label="编辑工具栏">
    <template v-if="nativeStyle">
      <button type="button" title="撤销" aria-label="撤销" :disabled="!editor?.can().undo()" @mousedown.prevent @click="editor?.chain().focus().undo().run()"><IconArrowBackUp :size="15" /></button>
      <button type="button" title="重做" aria-label="重做" :disabled="!editor?.can().redo()" @mousedown.prevent @click="editor?.chain().focus().redo().run()"><IconArrowForwardUp :size="15" /></button>
      <span class="native-tb-sep" aria-hidden="true" />
      <div class="native-tb-dropdown-host" @click.stop>
        <button type="button" class="native-tb-block-trigger" title="段落与标题" aria-haspopup="menu" :aria-expanded="blockMenuOpen" @mousedown.prevent @click="blockMenuOpen = !blockMenuOpen; alignMenuOpen = false; colorMenuOpen = null; tableMenuOpen = false; insertMenuOpen = false">
          <IconTypography :size="14" />
          <span>{{ activeBlockLabel }}</span>
          <IconChevronDown :size="12" />
        </button>
        <div v-if="blockMenuOpen" class="note-native-popover-menu" role="menu" aria-label="切换段落类型">
          <button type="button" role="menuitem" class="note-native-popover-item" :class="{ selected: activeBlockLabel === '正文' }" @mousedown.prevent @click="setBlockType('p')">正文</button>
          <button type="button" role="menuitem" class="note-native-popover-item is-h1" :class="{ selected: activeBlockLabel === '标题 1' }" @mousedown.prevent @click="setBlockType('h1')">标题 1</button>
          <button type="button" role="menuitem" class="note-native-popover-item is-h2" :class="{ selected: activeBlockLabel === '标题 2' }" @mousedown.prevent @click="setBlockType('h2')">标题 2</button>
          <button type="button" role="menuitem" class="note-native-popover-item is-h3" :class="{ selected: activeBlockLabel === '标题 3' }" @mousedown.prevent @click="setBlockType('h3')">标题 3</button>
          <button type="button" role="menuitem" class="note-native-popover-item is-h4" :class="{ selected: activeBlockLabel === '标题 4' }" @mousedown.prevent @click="setBlockType('h4')">标题 4</button>
        </div>
      </div>
      <EditorFontSizeSelect :editor="editor" compact />
      <span class="native-tb-sep" aria-hidden="true" />
    </template>
    <template v-else>
      <button type="button" :class="{ active: editor?.isActive('heading', { level: 2 }) }" title="标题" aria-label="二级标题" @mousedown.prevent @click="editor?.chain().focus().toggleHeading({ level: 2 }).run()">H2</button>
      <EditorFontSizeSelect v-if="editor" :editor="editor" />
    </template>

    <button type="button" :class="{ active: editor?.isActive('bold') }" title="粗体 (Ctrl+B)" aria-label="粗体" @mousedown.prevent @click="editor?.chain().focus().toggleBold().run()"><strong>B</strong></button>
    <button type="button" :class="{ active: editor?.isActive('italic') }" title="斜体 (Ctrl+I)" aria-label="斜体" @mousedown.prevent @click="editor?.chain().focus().toggleItalic().run()"><em>I</em></button>
    <button type="button" :class="{ active: editor?.isActive('underline') }" title="下划线 (Ctrl+U)" aria-label="下划线" @mousedown.prevent @click="editor?.chain().focus().toggleUnderline().run()"><u>U</u></button>
    <button v-if="nativeStyle" type="button" :class="{ active: editor?.isActive('strike') }" title="删除线" aria-label="删除线" @mousedown.prevent @click="editor?.chain().focus().toggleStrike().run()"><IconStrikethrough :size="15" /></button>
    <button v-if="nativeStyle" type="button" title="行内代码" aria-label="行内代码" :class="{ active: editor?.isActive('code') }" @mousedown.prevent @click="editor?.chain().focus().toggleCode().run()"><IconCode :size="15" /></button>

    <div class="note-color-host" @click.stop>
      <button type="button" class="note-color-trigger native-tb-color-btn" title="文字颜色" aria-label="文字颜色" @mousedown.prevent @click="colorMenuOpen = colorMenuOpen === 'text' ? null : 'text'; blockMenuOpen = false; alignMenuOpen = false; tableMenuOpen = false; insertMenuOpen = false">
        <strong>A</strong>
        <span v-if="nativeStyle" class="native-tb-color-bar" aria-hidden="true" />
      </button>
      <section v-if="colorMenuOpen === 'text'" class="note-color-palette" aria-label="选择文字颜色">
        <button v-for="color in workFollowTextColors" :key="color.label" type="button" class="note-color-swatch" :class="{ default: !color.value }" :style="{ '--swatch-color': color.swatch }" :title="color.label" :aria-label="color.label" @mousedown.prevent @click="setTextColor(editor, color.value)"><span /></button>
      </section>
    </div>
    <div class="note-color-host" @click.stop>
      <button type="button" class="note-color-trigger" title="背景高亮" aria-label="背景高亮" @mousedown.prevent @click="colorMenuOpen = colorMenuOpen === 'highlight' ? null : 'highlight'; blockMenuOpen = false; alignMenuOpen = false; tableMenuOpen = false; insertMenuOpen = false"><IconHighlight :size="15" /></button>
      <section v-if="colorMenuOpen === 'highlight'" class="note-color-palette" aria-label="选择背景颜色">
        <button v-for="color in workFollowHighlightColors" :key="color.label" type="button" class="note-color-swatch" :class="{ default: !color.value }" :style="{ '--swatch-color': color.swatch }" :title="color.label" :aria-label="color.label" @mousedown.prevent @click="setHighlightColor(editor, color.value)"><span /></button>
      </section>
    </div>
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
      <button type="button" title="减少缩进 (Shift+Tab)" aria-label="减少缩进" @mousedown.prevent @click="changeIndent(-1)"><IconIndentDecrease :size="15" /></button>
      <button type="button" title="增加缩进 (Tab)" aria-label="增加缩进" @mousedown.prevent @click="changeIndent(1)"><IconIndentIncrease :size="15" /></button>
    </template>

    <span v-if="nativeStyle" class="native-tb-sep" aria-hidden="true" />
    <button type="button" title="无序列表" aria-label="无序列表" :class="{ active: editor?.isActive('bulletList') }" @mousedown.prevent @click="editor?.chain().focus().toggleBulletList().run()"><IconList :size="15" /></button>
    <button type="button" title="有序列表" aria-label="有序列表" :class="{ active: editor?.isActive('orderedList') }" @mousedown.prevent @click="editor?.chain().focus().toggleOrderedList().run()"><IconListNumbers :size="15" /></button>
    <button type="button" title="代办列表" aria-label="代办列表" :class="{ active: editor?.isActive('taskList') }" @mousedown.prevent @click="editor?.chain().focus().toggleTaskList().run()"><IconListCheck :size="15" /></button>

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
    <div v-if="tableActive" class="table-edit-controls" role="group" aria-label="调整表格行列">
      <button type="button" title="在下方添加一行" aria-label="在下方添加一行" @mousedown.prevent @click="runTableCommand('addRowAfter')"><IconTableRow :size="15" /><IconPlus class="table-control-sign" :size="9" /></button>
      <button type="button" title="删除当前行" aria-label="删除当前行" @mousedown.prevent @click="runTableCommand('deleteRow')"><IconTableRow :size="15" /><IconMinus class="table-control-sign" :size="9" /></button>
      <button type="button" title="在右侧添加一列" aria-label="在右侧添加一列" @mousedown.prevent @click="runTableCommand('addColumnAfter')"><IconTableColumn :size="15" /><IconPlus class="table-control-sign" :size="9" /></button>
      <button type="button" title="删除当前列" aria-label="删除当前列" @mousedown.prevent @click="runTableCommand('deleteColumn')"><IconTableColumn :size="15" /><IconMinus class="table-control-sign" :size="9" /></button>
      <button class="table-delete-button" type="button" title="删除整个表格" aria-label="删除整个表格" @mousedown.prevent @click="runTableCommand('deleteTable')"><IconTrash :size="15" /></button>
    </div>
    <button v-if="attachment" type="button" title="图片或附件" aria-label="图片或附件" @mousedown.prevent @click="emit('attachment')"><IconPaperclip :size="15" /></button>
    <button type="button" title="链接" aria-label="链接" @mousedown.prevent @click="emit('link')"><IconLink :size="15" /></button>
    <button v-if="diagram && !nativeStyle" type="button" title="流程图（drawio）" aria-label="插入流程图" @mousedown.prevent @click="emit('diagram')"><IconSitemap :size="15" /></button>

    <template v-if="nativeStyle">
      <span class="native-tb-sep" aria-hidden="true" />
      <div class="native-tb-dropdown-host" @click.stop>
        <button type="button" class="native-tb-insert-trigger" title="插入内容块" aria-haspopup="menu" :aria-expanded="insertMenuOpen" @mousedown.prevent @click="insertMenuOpen = !insertMenuOpen; blockMenuOpen = false; colorMenuOpen = null; tableMenuOpen = false">
          <IconPlus :size="13" />
          <span>插入</span>
          <IconChevronDown :size="11" />
        </button>
        <div v-if="insertMenuOpen" class="note-native-popover-menu align-right" role="menu" aria-label="插入内容块">
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('code')"><IconCode :size="14" />代码块</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('mermaid')"><IconSitemap :size="14" />Mermaid 图表</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('table')"><IconTable :size="14" />表格 (3×3)</button>
          <button v-if="diagram" type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('diagram')"><IconSitemap :size="14" />流程图 (drawio)</button>
          <button v-if="attachment" type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('attachment')"><IconPaperclip :size="14" />图片或附件</button>
          <button type="button" role="menuitem" class="note-native-popover-item" @mousedown.prevent @click="runInsert('hr')"><IconSeparatorHorizontal :size="14" />分割线</button>
        </div>
      </div>
    </template>
  </div>
</template>
