<script setup lang="ts">
import type { Editor as CoreEditor } from '@tiptap/core'
import { CellSelection, cellAround, findTable, rowIsHeader, TableMap } from '@tiptap/pm/tables'
import {
  IconAlignCenter,
  IconAlignLeft,
  IconAlignRight,
  IconColorSwatch,
  IconColumnInsertLeft,
  IconColumnInsertRight,
  IconColumnRemove,
  IconLayoutColumns,
  IconPlus,
  IconRowInsertBottom,
  IconRowInsertTop,
  IconRowRemove,
  IconTableRow,
  IconTrash,
} from '@tabler/icons-vue'
import { nextTick, onBeforeUnmount, ref, watch } from 'vue'

import EditorColorPalette from '@/components/editor/EditorColorPalette.vue'
import type { ColorChoice, EditorToneId } from '@/modules/editor/colors'
import { placeFloatingPanel } from '@/modules/editor/popoverPosition'

const props = defineProps<{
  editor: CoreEditor | null
  scrollContainer?: HTMLElement | null
}>()

const toolbarVisible = ref(false)
const toolbarEl = ref<HTMLElement | null>(null)
const cellColorOpen = ref(false)
const cellColorBtn = ref<HTMLElement | null>(null)
const cellColorPanel = ref<HTMLElement | null>(null)
const currentCellTone = ref<EditorToneId | null>(null)
const activeColAlign = ref<'left' | 'center' | 'right' | null>(null)
const headerActive = ref(false)

// Edge controls
const rowEdgeStyle = ref<Record<string, string> | null>(null)
const colEdgeStyle = ref<Record<string, string> | null>(null)
const rowSelectStyle = ref<Record<string, string> | null>(null)
const colSelectStyle = ref<Record<string, string> | null>(null)

let hoveredTable: HTMLElement | null = null
let hoveredCell: HTMLElement | null = null
let rafId = 0
let toolbarRafId = 0
let lastTableRectKey = ''

function activeColumn(editor: CoreEditor) {
  const { selection } = editor.state as any
  const cell = selection.$headCell ?? cellAround(selection.$head)
  const table = cell && findTable(cell)
  if (!table) return null
  const map = TableMap.get(table.node)
  const col = map.colCount(cell.pos - table.start)
  const cells = new Set<number>()
  for (let row = 0; row < map.height; row += 1) cells.add(map.map[row * map.width + col])
  return { table, cells }
}

function setColumnAlign(align: 'left' | 'center' | 'right') {
  const ed = props.editor
  if (!ed || !ed.isEditable) return
  const col = activeColumn(ed)
  if (!col) return
  const tr = ed.state.tr
  for (const cellPos of col.cells) {
    const cell = col.table.node.nodeAt(cellPos)
    if (cell) tr.setNodeMarkup(col.table.start + cellPos, undefined, { ...cell.attrs, align: align === 'left' ? null : align })
  }
  ed.view.dispatch(tr.setMeta('uiEvent', 'table'))
  ed.commands.focus()
  syncToolbar(true)
}

function runCommand(
  cmd:
    | 'addRowBefore'
    | 'addRowAfter'
    | 'addColumnBefore'
    | 'addColumnAfter'
    | 'deleteRow'
    | 'deleteColumn'
    | 'toggleHeaderRow'
    | 'mergeOrSplit'
    | 'deleteTable',
) {
  const ed = props.editor
  if (!ed || !ed.isEditable) return
  cellColorOpen.value = false
  ed.chain().focus()[cmd]().run()
  syncToolbar()
}

async function toggleCellColor() {
  const ed = props.editor
  if (!ed || !ed.isEditable) return
  cellColorOpen.value = !cellColorOpen.value
  if (!cellColorOpen.value) return
  const selection = ed.state.selection as any
  const cell = selection.$headCell ?? cellAround(selection.$head)
  const tone = cell ? ed.state.doc.nodeAt(cell.pos)?.attrs.backgroundColor : null
  currentCellTone.value = tone || null
  await nextTick()
  if (cellColorPanel.value && cellColorBtn.value) {
    placeFloatingPanel(cellColorPanel.value, cellColorBtn.value.getBoundingClientRect())
  }
}

function applyCellColor(choice: ColorChoice | null) {
  const ed = props.editor
  cellColorOpen.value = false
  if (!ed || !ed.isEditable) return
  ed.chain().focus().setCellAttribute('backgroundColor', choice?.tone ?? null).run()
}

function syncToolbar(forceReposition = false) {
  const ed = props.editor
  if (!ed || ed.isDestroyed || !ed.isEditable) {
    toolbarVisible.value = false
    cellColorOpen.value = false
    lastTableRectKey = ''
    return
  }
  const selection = ed.state.selection as any
  const selectedTable = findTable(selection.$headCell ?? selection.$head)
  if (!selectedTable) {
    toolbarVisible.value = false
    cellColorOpen.value = false
    lastTableRectKey = ''
    return
  }
  const el = ed.view.nodeDOM(selectedTable.pos) as HTMLElement | null
  if (!el?.isConnected) {
    toolbarVisible.value = false
    lastTableRectKey = ''
    return
  }
  const rect = el.getBoundingClientRect()
  if (rect.bottom <= 0 || rect.top >= window.innerHeight) {
    toolbarVisible.value = false
    lastTableRectKey = ''
    return
  }

  const col = activeColumn(ed)
  if (col) {
    const aligns = new Set([...col.cells].map((p) => String(col.table.node.nodeAt(p)?.attrs.align || 'left')))
    activeColAlign.value = aligns.size === 1 ? ([...aligns][0] as 'left' | 'center' | 'right') : null
  } else {
    activeColAlign.value = null
  }
  headerActive.value = rowIsHeader(TableMap.get(selectedTable.node), selectedTable.node, 0)
  const wasVisible = toolbarVisible.value
  toolbarVisible.value = true
  const rectKey = `${Math.round(rect.left)},${Math.round(rect.top)},${Math.round(rect.width)},${Math.round(rect.height)}`
  if (forceReposition || !wasVisible || rectKey !== lastTableRectKey) {
    lastTableRectKey = rectKey
    void nextTick(() => {
      if (toolbarEl.value) placeFloatingPanel(toolbarEl.value, rect, { preferAbove: true, gap: 8 })
    })
  }
}

function onEditorTransaction(payload?: { transaction?: { docChanged?: boolean; selectionSet?: boolean; getMeta?: (key: string) => unknown } }) {
  const tr = payload?.transaction
  if (tr && !tr.selectionSet && !tr.docChanged && !tr.getMeta?.('uiEvent')) return
  if (toolbarRafId) return
  toolbarRafId = requestAnimationFrame(() => {
    toolbarRafId = 0
    syncToolbar(false)
  })
}

function updateEdgeControls() {
  const ed = props.editor
  if (!ed || ed.isDestroyed || !ed.isEditable || !hoveredTable?.isConnected) {
    rowEdgeStyle.value = null
    colEdgeStyle.value = null
    rowSelectStyle.value = null
    colSelectStyle.value = null
    return
  }
  const rect = hoveredTable.getBoundingClientRect()
  const bounds = props.scrollContainer?.getBoundingClientRect() ?? {
    left: 0,
    top: 0,
    right: window.innerWidth,
    bottom: window.innerHeight,
  }
  const left = Math.max(rect.left, bounds.left)
  const top = Math.max(rect.top, bounds.top)
  const right = Math.min(rect.right, bounds.right)
  const bottom = Math.min(rect.bottom, bounds.bottom)
  const edgeGap = 4

  rowEdgeStyle.value = rect.bottom + edgeGap + 16 <= bounds.bottom && rect.bottom >= bounds.top && right > left
    ? { left: `${Math.round(left)}px`, top: `${Math.round(rect.bottom + edgeGap)}px`, width: `${Math.round(right - left)}px` }
    : null

  colEdgeStyle.value = rect.right + edgeGap + 16 <= bounds.right && rect.right >= bounds.left && bottom > top
    ? { left: `${Math.round(rect.right + edgeGap)}px`, top: `${Math.round(top)}px`, height: `${Math.round(bottom - top)}px` }
    : null

  if (hoveredCell?.isConnected && hoveredTable.contains(hoveredCell)) {
    const cellRect = hoveredCell.getBoundingClientRect()
    const rowTop = Math.max(cellRect.top, bounds.top)
    const rowBottom = Math.min(cellRect.bottom, bounds.bottom)
    const colLeft = Math.max(cellRect.left, bounds.left)
    const colRight = Math.min(cellRect.right, bounds.right)
    rowSelectStyle.value = rowTop < rowBottom && rect.left - 10 >= bounds.left
      ? { left: `${Math.round(rect.left - 10)}px`, top: `${Math.round(rowTop)}px`, height: `${Math.round(rowBottom - rowTop)}px` }
      : null
    colSelectStyle.value = colLeft < colRight && rect.top - 10 >= bounds.top
      ? { top: `${Math.round(rect.top - 10)}px`, left: `${Math.round(colLeft)}px`, width: `${Math.round(colRight - colLeft)}px` }
      : null
  } else {
    rowSelectStyle.value = null
    colSelectStyle.value = null
  }
}

function appendEdge(isColumn: boolean) {
  const ed = props.editor
  if (!ed || !ed.isEditable || !hoveredTable?.isConnected) return
  const lastCell = hoveredTable.querySelector('tr:last-child > :last-child')
  if (!lastCell) return
  try {
    const start = ed.view.posAtDOM(lastCell, 0)
    ed.chain().focus().setTextSelection(start + 1)[isColumn ? 'addColumnAfter' : 'addRowAfter']().run()
    requestAnimationFrame(updateEdgeControls)
  } catch {
    // Ignore detached DOM errors.
  }
}

function selectEdge(isColumn: boolean) {
  const ed = props.editor
  if (!ed || !ed.isEditable || !hoveredCell?.isConnected) return
  try {
    const cell = cellAround(ed.state.doc.resolve(ed.view.posAtDOM(hoveredCell, 0)))
    if (!cell) return
    const sel = isColumn ? CellSelection.colSelection(cell) : CellSelection.rowSelection(cell)
    ed.view.dispatch(ed.state.tr.setSelection(sel).setMeta('addToHistory', false))
    ed.view.focus()
  } catch {
    // Ignore detached DOM errors.
  }
}

function onPointerMove(event: PointerEvent) {
  const ed = props.editor
  if (!ed || ed.isDestroyed || !ed.isEditable) return
  const target = event.target as HTMLElement | null
  if (target?.closest('.wf-table-edge, .wf-table-select-edge, .wf-table-tools')) return
  const wrapper = target?.closest<HTMLElement>('.tableWrapper') ?? null
  if (wrapper && !ed.view.dom.contains(wrapper)) return
  const cell = wrapper ? (target?.closest<HTMLElement>('td, th') ?? (wrapper === hoveredTable ? hoveredCell : null)) : null
  if (wrapper !== hoveredTable || cell !== hoveredCell) {
    hoveredTable = wrapper
    hoveredCell = cell
    cancelAnimationFrame(rafId)
    rafId = requestAnimationFrame(updateEdgeControls)
  }
}

function onScrollOrResize() {
  cancelAnimationFrame(rafId)
  rafId = requestAnimationFrame(() => {
    syncToolbar(true)
    updateEdgeControls()
  })
}

function onDocDown(event: PointerEvent) {
  if (!cellColorOpen.value) return
  const target = event.target as Node | null
  if (!cellColorPanel.value?.contains(target) && !cellColorBtn.value?.contains(target)) {
    cellColorOpen.value = false
  }
}

watch(() => props.editor, (nextEd, prevEd) => {
  prevEd?.off('transaction', onEditorTransaction)
  if (toolbarRafId) {
    cancelAnimationFrame(toolbarRafId)
    toolbarRafId = 0
  }
  if (nextEd && !nextEd.isDestroyed) {
    nextEd.on('transaction', onEditorTransaction)
    syncToolbar(true)
  } else {
    toolbarVisible.value = false
    lastTableRectKey = ''
  }
}, { immediate: true })

watch(() => props.scrollContainer, (nextEl, prevEl) => {
  prevEl?.removeEventListener('scroll', onScrollOrResize)
  nextEl?.addEventListener('scroll', onScrollOrResize, { passive: true })
}, { immediate: true })

document.addEventListener('pointermove', onPointerMove)
document.addEventListener('pointerdown', onDocDown, true)
window.addEventListener('resize', onScrollOrResize, { passive: true })

onBeforeUnmount(() => {
  cancelAnimationFrame(rafId)
  cancelAnimationFrame(toolbarRafId)
  props.editor?.off('transaction', onEditorTransaction)
  props.scrollContainer?.removeEventListener('scroll', onScrollOrResize)
  document.removeEventListener('pointermove', onPointerMove)
  document.removeEventListener('pointerdown', onDocDown, true)
  window.removeEventListener('resize', onScrollOrResize)
})
</script>

<template>
  <Teleport to="body">
    <div
      v-if="toolbarVisible"
      ref="toolbarEl"
      class="wf-floating-panel wf-table-tools"
      role="toolbar"
      aria-label="表格操作"
      @mousedown.prevent
    >
      <button type="button" title="上方插入行" aria-label="上方插入行" @click="runCommand('addRowBefore')"><IconRowInsertTop :size="14" /></button>
      <button type="button" title="下方插入行" aria-label="下方插入行" @click="runCommand('addRowAfter')"><IconRowInsertBottom :size="14" /></button>
      <button type="button" title="左侧插入列" aria-label="左侧插入列" @click="runCommand('addColumnBefore')"><IconColumnInsertLeft :size="14" /></button>
      <button type="button" title="右侧插入列" aria-label="右侧插入列" @click="runCommand('addColumnAfter')"><IconColumnInsertRight :size="14" /></button>
      <button type="button" title="删除当前行" aria-label="删除当前行" @click="runCommand('deleteRow')"><IconRowRemove :size="14" /></button>
      <button type="button" title="删除当前列" aria-label="删除当前列" @click="runCommand('deleteColumn')"><IconColumnRemove :size="14" /></button>
      <span class="wf-floating-sep" aria-hidden="true" />
      <button type="button" :class="{ active: activeColAlign === 'left' }" title="列左对齐" aria-label="列左对齐" @click="setColumnAlign('left')"><IconAlignLeft :size="14" /></button>
      <button type="button" :class="{ active: activeColAlign === 'center' }" title="列居中" aria-label="列居中" @click="setColumnAlign('center')"><IconAlignCenter :size="14" /></button>
      <button type="button" :class="{ active: activeColAlign === 'right' }" title="列右对齐" aria-label="列右对齐" @click="setColumnAlign('right')"><IconAlignRight :size="14" /></button>
      <span class="wf-floating-sep" aria-hidden="true" />
      <button type="button" :class="{ active: headerActive }" title="切换首行表头" aria-label="切换首行表头" @click="runCommand('toggleHeaderRow')"><IconTableRow :size="14" /></button>
      <button ref="cellColorBtn" type="button" :class="{ active: cellColorOpen }" title="单元格底色" aria-label="单元格底色" @click="toggleCellColor"><IconColorSwatch :size="14" /></button>
      <button type="button" title="合并或拆分单元格" aria-label="合并或拆分单元格" @click="runCommand('mergeOrSplit')"><IconLayoutColumns :size="14" /></button>
      <span class="wf-floating-sep" aria-hidden="true" />
      <button type="button" class="is-danger" title="删除表格" aria-label="删除表格" @click="runCommand('deleteTable')"><IconTrash :size="14" /></button>
    </div>

    <div v-if="cellColorOpen" ref="cellColorPanel" class="wf-floating-panel wf-color-popover-host" @mousedown.prevent>
      <EditorColorPalette
        axis="background"
        label="单元格底色"
        :current-tone="currentCellTone"
        @select="applyCellColor"
      />
    </div>

    <button
      v-if="rowEdgeStyle"
      type="button"
      class="wf-table-edge is-row"
      :style="rowEdgeStyle"
      title="末尾添加一行"
      aria-label="末尾添加一行"
      @mousedown.prevent
      @click="appendEdge(false)"
    >
      <IconPlus :size="11" />
    </button>
    <button
      v-if="colEdgeStyle"
      type="button"
      class="wf-table-edge is-col"
      :style="colEdgeStyle"
      title="末尾添加一列"
      aria-label="末尾添加一列"
      @mousedown.prevent
      @click="appendEdge(true)"
    >
      <IconPlus :size="11" />
    </button>
    <button
      v-if="rowSelectStyle"
      type="button"
      class="wf-table-select-edge is-row"
      :style="rowSelectStyle"
      title="选中整行"
      aria-label="选中整行"
      @mousedown.prevent
      @click="selectEdge(false)"
    />
    <button
      v-if="colSelectStyle"
      type="button"
      class="wf-table-select-edge is-col"
      :style="colSelectStyle"
      title="选中整列"
      aria-label="选中整列"
      @mousedown.prevent
      @click="selectEdge(true)"
    />
  </Teleport>
</template>
