<script setup lang="ts">
import { defineComponent, h, type VNodeChild } from 'vue'

import { snapshotNodes, snapshotText, type SnapshotNode } from '@/modules/notes/knowledgeDiff'

defineProps<{ content: Record<string, unknown>; attachmentCount?: number }>()

const tags: Record<string, string> = {
  paragraph: 'p', blockquote: 'blockquote', bulletList: 'ul', orderedList: 'ol', listItem: 'li',
  taskList: 'ul', taskItem: 'li', tableRow: 'tr', tableHeader: 'th', tableCell: 'td', hardBreak: 'br',
  horizontalRule: 'hr',
}
const markTags: Record<string, string> = {
  bold: 'strong', italic: 'em', strike: 's', underline: 'u', code: 'code', highlight: 'mark',
}
const embeddedLabels: Record<string, string> = {
  image: '图片', diagramBlock: '流程图', taskReference: '任务引用',
  fileCard: '文件', bookmark: '书签', mathBlock: '公式', mathInline: '公式',
  dateChip: '日期', wikiLink: '链接', inlineTag: '标签',
}

function renderNode(node: SnapshotNode): VNodeChild {
  const attrs = node.attrs ?? {}
  if (node.type === 'text') {
    return snapshotNodes(node.marks).reduce<VNodeChild>((child, mark) => {
      const tag = Object.hasOwn(markTags, mark.type) ? markTags[mark.type] : undefined
      const color = mark.attrs?.color
      const safeColor = typeof color === 'string' && /^#[\da-f]{3,8}$/i.test(color) ? color : undefined
      if (tag === 'mark') return h(tag, { style: { backgroundColor: safeColor } }, [child])
      if (tag) return h(tag, [child])
      if (mark.type === 'textStyle') return h('span', {
        style: { color: safeColor, fontSize: /^[\d.]+px$/.test(String(mark.attrs?.fontSize)) ? String(mark.attrs?.fontSize) : undefined },
      }, [child])
      return child
    }, snapshotText(node))
  }
  const embedded = Object.hasOwn(embeddedLabels, node.type) ? embeddedLabels[node.type] : undefined
  if (embedded) {
    const label = attrs.alt || attrs.title || attrs.name || attrs.latex || attrs.date || attrs.href
    const inline = ['taskReference', 'mathInline', 'dateChip', 'wikiLink', 'inlineTag'].includes(node.type)
    return h(inline ? 'span' : 'p', { class: 'snapshot-embedded' },
      typeof label === 'string' && label ? `[${embedded}] ${label}` : `[${embedded}]`)
  }
  if (node.type === 'callout') {
    const title = typeof attrs.title === 'string' && attrs.title ? attrs.title : String(attrs.kind ?? 'note').toUpperCase()
    return h('blockquote', { class: 'snapshot-callout' }, [
      h('p', [h('strong', title)]),
      ...snapshotNodes(node.content).map(renderNode),
    ])
  }
  if (node.type === 'toggle') {
    const label = typeof attrs.label === 'string' && attrs.label ? attrs.label : '折叠内容'
    return h('details', { open: true }, [
      h('summary', label),
      ...snapshotNodes(node.content).map(renderNode),
    ])
  }
  if (node.type === 'columns') {
    return h('div', { class: 'snapshot-columns' }, snapshotNodes(node.content).map(renderNode))
  }
  if (node.type === 'column') {
    return h('div', { class: 'snapshot-column' }, snapshotNodes(node.content).map(renderNode))
  }
  if (node.type === 'codeBlock') return h('pre', [h('code', snapshotText(node))])
  const children = snapshotNodes(node.content).map(renderNode)
  if (node.type === 'table') return h('div', { class: 'snapshot-table' }, [h('table', [h('tbody', children)])])
  if (node.type === 'heading') {
    const level = Number(attrs.level)
    return h(Number.isInteger(level) && level >= 1 && level <= 6 ? `h${level}` : 'h2', children)
  }
  if (node.type === 'taskItem') children.unshift(attrs.checked ? '☑ ' : '☐ ')
  const tag = Object.hasOwn(tags, node.type) ? tags[node.type] : undefined
  if (!tag) return h('div', [h('span', { class: 'snapshot-embedded' }, '[嵌入内容]'), ...children])
  const properties = node.type === 'orderedList' ? { start: Number(attrs.start) || 1 }
    : node.type === 'tableHeader' || node.type === 'tableCell'
      ? { colspan: Number(attrs.colspan) || 1, rowspan: Number(attrs.rowspan) || 1 }
      : null
  return h(tag, properties, children)
}

const SnapshotBlocks = defineComponent({
  props: { nodes: { type: Array<SnapshotNode>, required: true } },
  setup: (props) => () => props.nodes.map(renderNode),
})
</script>

<template>
  <div class="knowledge-snapshot-document">
    <SnapshotBlocks :nodes="snapshotNodes(content.content)" />
    <p v-if="!snapshotNodes(content.content).length" class="snapshot-embedded">正文为空。</p>
    <p v-if="attachmentCount" class="snapshot-embedded">此快照包含 {{ attachmentCount }} 个附件。</p>
  </div>
</template>

<style scoped>
.knowledge-snapshot-document {
  min-width: 0;
  overflow-wrap: anywhere;
  color: var(--color-text-primary);
  line-height: 1.7;
}

.knowledge-snapshot-document :deep(p) { margin: 0 0 var(--space-2); white-space: pre-wrap; }
.knowledge-snapshot-document :deep(pre) { padding: var(--space-3); overflow: auto; background: var(--color-bg-subtle); }
.knowledge-snapshot-document :deep(blockquote) { margin-inline: 0; padding-inline-start: var(--space-3); border-inline-start: 2px solid var(--color-border); }
.knowledge-snapshot-document :deep(.snapshot-table) { overflow-x: auto; }
.knowledge-snapshot-document :deep(table) { border-collapse: collapse; }
.knowledge-snapshot-document :deep(td), .knowledge-snapshot-document :deep(th) { border: 1px solid var(--color-border); padding: var(--space-2); }
.knowledge-snapshot-document :deep(.snapshot-embedded) { color: var(--color-text-secondary); }
</style>
