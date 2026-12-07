export interface KnowledgeSnapshot {
  title: string
  contentJson: Record<string, unknown>
  attachmentIds: string[]
  categoryId?: string | null
  tags?: string[]
}

export interface SnapshotNode {
  type: string
  text?: string
  attrs?: Record<string, unknown>
  content?: SnapshotNode[]
  marks?: SnapshotNode[]
}

export function snapshotNodes(nodes: unknown): SnapshotNode[] {
  return Array.isArray(nodes)
    ? nodes.filter((node): node is SnapshotNode => Boolean(node && typeof node.type === 'string'))
    : []
}

export function snapshotText(node: SnapshotNode): string {
  if (node.type === 'hardBreak') return '\n'
  if (node.type === 'text') return typeof node.text === 'string' ? node.text : ''
  return snapshotNodes(node.content).map(snapshotText).join('')
}

type ParagraphChange = { kind: 'added'; after: string } | { kind: 'deleted'; before: string }
  | { kind: 'modified'; before: string; after: string }

const comparableTypes = new Set(['paragraph', 'heading', 'codeBlock'])
const maximumMatrixCells = 250_000

// Block identity is editor metadata. Object key order does not change a document.
function structuralValue(value: unknown): string {
  if (Array.isArray(value)) return '[' + value.map(structuralValue).join(',') + ']'
  if (value && typeof value === 'object') {
    return '{' + Object.entries(value).filter(([key]) => key !== 'blockId')
      .sort(([left], [right]) => left.localeCompare(right))
      .map(([key, entry]) => JSON.stringify(key) + ':' + structuralValue(entry)).join(',') + '}'
  }
  return JSON.stringify(value) ?? ''
}

function blocks(snapshot: KnowledgeSnapshot) {
  return snapshotNodes(snapshot.contentJson.content).map((node) => {
    const text = snapshotText(node)
    const comparable = comparableTypes.has(node.type)
      && snapshotNodes(node.content).every((child) => child.type === 'text' || child.type === 'hardBreak')
    const structure = structuralValue(node)
    return { node, text, comparable, structure, key: comparable ? 'text:' + text : 'block:' + structure }
  })
}

type Block = ReturnType<typeof blocks>[number]

function similar(left: Block, right: Block): boolean {
  if (left.node.attrs?.blockId && left.node.attrs.blockId === right.node.attrs?.blockId) return true
  const characters = (value: string) => Array.from(value.slice(0, 240))
  const before = characters(left.text)
  const after = characters(right.text)
  const runs = (items: string[]) => new Set(items.slice(1).map((value, index) => items[index] + value))
  const oldRuns = runs(before)
  const newRuns = runs(after)
  const shared = [...oldRuns].filter((run) => newRuns.has(run)).length
  if (shared > 0) return shared * 2 >= Math.max(oldRuns.size, newRuns.size)
  return before.length >= 2 && after.length >= 2 && Math.max(before.length, after.length) <= 6
    && (before[0] === after[0] || before.at(-1) === after.at(-1))
}

function attachmentChanges(before: string[], after: string[]) {
  const oldIds = new Set(before)
  const newIds = new Set(after)
  return { added: [...newIds].filter((id) => !oldIds.has(id)).length, removed: [...oldIds].filter((id) => !newIds.has(id)).length }
}

export function compareKnowledgeSnapshots(before: KnowledgeSnapshot, after: KnowledgeSnapshot) {
  const oldBlocks = blocks(before)
  const newBlocks = blocks(after)
  const changes: ParagraphChange[] = []
  let structureChanged = false
  const titleChanged = before.title !== after.title
  const metadataChanged = before.categoryId !== undefined && after.categoryId !== undefined
    && (before.categoryId !== after.categoryId || structuralValue(before.tags) !== structuralValue(after.tags))
  const attachments = attachmentChanges(before.attachmentIds, after.attachmentIds)

  const checkMatch = (left: Block, right: Block) => {
    structureChanged ||= left.structure !== right.structure
  }
  function recordGap(left: Block[], right: Block[]) {
    const removed = left.filter((block) => block.comparable && block.text.trim())
    const added = right.filter((block) => block.comparable && block.text.trim())
    const hasComplexContent = (block: Block) => !block.comparable || !block.text.trim()
      || block.node.type !== 'paragraph'
      || snapshotNodes(block.node.content).some((node) => node.type !== 'text' || snapshotNodes(node.marks).length)
    structureChanged ||= [...left, ...right].some(hasComplexContent)
    // Look a few blocks ahead so an inserted or removed paragraph does not
    // prevent a nearby edit from being paired. Unknown pairs remain separate.
    let nextIndex = 0
    for (const block of removed) {
      const offset = added.slice(nextIndex, nextIndex + 4).findIndex((next) => similar(block, next))
      if (offset < 0) {
        changes.push({ kind: 'deleted', before: block.text })
        continue
      }
      for (let skipped = 0; skipped < offset; skipped++) {
        changes.push({ kind: 'added', after: added[nextIndex++].text })
      }
      changes.push({ kind: 'modified', before: block.text, after: added[nextIndex++].text })
    }
    for (; nextIndex < added.length; nextIndex++) {
      changes.push({ kind: 'added', after: added[nextIndex].text })
    }
  }

  let start = 0
  let endBefore = oldBlocks.length
  let endAfter = newBlocks.length
  while (start < endBefore && start < endAfter && oldBlocks[start].key === newBlocks[start].key) {
    checkMatch(oldBlocks[start], newBlocks[start])
    start++
  }
  while (start < endBefore && start < endAfter && oldBlocks[endBefore - 1].key === newBlocks[endAfter - 1].key) {
    checkMatch(oldBlocks[--endBefore], newBlocks[--endAfter])
  }

  const beforeGap = oldBlocks.slice(start, endBefore)
  const afterGap = newBlocks.slice(start, endAfter)
  const width = afterGap.length + 1
  const cells = (beforeGap.length + 1) * width
  const limited = beforeGap.length > 0 && afterGap.length > 0 && cells > maximumMatrixCells
  if (!limited) {
    const lengths = new Uint32Array(cells)
    for (let i = beforeGap.length - 1; i >= 0; i--) {
      for (let j = afterGap.length - 1; j >= 0; j--) {
        lengths[i * width + j] = beforeGap[i].key === afterGap[j].key
          ? 1 + lengths[(i + 1) * width + j + 1]
          : Math.max(lengths[(i + 1) * width + j], lengths[i * width + j + 1])
      }
    }
    let i = 0
    let j = 0
    let previousBefore = 0
    let previousAfter = 0
    while (i < beforeGap.length && j < afterGap.length) {
      if (beforeGap[i].key === afterGap[j].key) {
        recordGap(beforeGap.slice(previousBefore, i), afterGap.slice(previousAfter, j))
        checkMatch(beforeGap[i++], afterGap[j++])
        previousBefore = i
        previousAfter = j
      } else if (lengths[(i + 1) * width + j] >= lengths[i * width + j + 1]) {
        i++
      } else {
        j++
      }
    }
    recordGap(beforeGap.slice(previousBefore), afterGap.slice(previousAfter))
  }
  return { changes, titleChanged, attachments, structureChanged, metadataChanged, limited }
}

export function changedText(before: string, after: string) {
  const left = Array.from(before)
  const right = Array.from(after)
  let prefix = 0
  let suffix = 0
  const length = Math.min(left.length, right.length)
  while (prefix < length && left[prefix] === right[prefix]) prefix++
  while (prefix + suffix < length && left[left.length - suffix - 1] === right[right.length - suffix - 1]) suffix++
  return {
    prefix: left.slice(0, prefix).join(''),
    before: left.slice(prefix, left.length - suffix).join(''),
    after: right.slice(prefix, right.length - suffix).join(''),
    suffix: left.slice(left.length - suffix).join(''),
  }
}
