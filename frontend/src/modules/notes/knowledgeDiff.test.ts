import { describe, expect, it } from 'vitest'

import { changedText, compareKnowledgeSnapshots, type KnowledgeSnapshot } from './knowledgeDiff'

const text = (value: string) => ({ type: 'text', text: value })
const paragraph = (value: string) => ({ type: 'paragraph', content: [text(value)] })
const snapshot = (content: unknown[], patch: Partial<KnowledgeSnapshot> = {}): KnowledgeSnapshot => ({
  title: '知识标题', contentJson: { type: 'doc', content }, attachmentIds: [], ...patch,
})

describe('knowledge snapshot comparison', () => {
  it('omits repeated unchanged paragraphs and identifies edits, insertions and removals', () => {
    const before = snapshot(['相同', '交付时间为周一，地点为东区。', '废弃条款', '相同'].map(paragraph))
    const after = snapshot(['相同', '新增验收标准', '交付时间为周四，地点为西区。', '相同'].map(paragraph))
    expect(compareKnowledgeSnapshots(before, after).changes).toEqual([
      { kind: 'added', after: '新增验收标准' },
      { kind: 'modified', before: '交付时间为周一，地点为东区。', after: '交付时间为周四，地点为西区。' },
      { kind: 'deleted', before: '废弃条款' },
    ])
    expect(changedText('交付时间为周一。', '交付时间为周四。')).toEqual({
      prefix: '交付时间为周', before: '一', after: '四', suffix: '。',
    })
  })

  it('distinguishes title, format, structure, and attachments from unchanged text', () => {
    const before = snapshot([paragraph('正文'), { type: 'table', content: [] }], { attachmentIds: ['old'] })
    const after = snapshot([
      { ...paragraph('正文'), content: [{ ...text('正文'), marks: [{ type: 'bold' }] }] },
      { type: 'table', content: [{ type: 'tableRow' }] },
    ], { title: '新标题', attachmentIds: ['new', 'new'] })
    expect(compareKnowledgeSnapshots(before, after)).toMatchObject({
      titleChanged: true, structureChanged: true, changes: [], attachments: { added: 1, removed: 1 },
    })
  })

  it('ignores editor block identifiers while reporting a changed blank block', () => {
    const before = snapshot([{ ...paragraph('正文'), attrs: { blockId: 'first' } }])
    const after = snapshot([{ ...paragraph('正文'), attrs: { blockId: 'second' } }])
    expect(compareKnowledgeSnapshots(before, after)).toMatchObject({ changes: [], structureChanged: false })
    expect(compareKnowledgeSnapshots(snapshot([]), snapshot([paragraph('')]))).toMatchObject({
      changes: [], structureChanged: true,
    })
  })

  it('limits unmatched large inputs without falsely reporting identical documents', () => {
    const before = snapshot(Array.from({ length: 600 }, (_, i) => paragraph(`旧段落 ${i}`)))
    const after = snapshot(Array.from({ length: 600 }, (_, i) => paragraph(`新段落 ${i}`)))
    expect(compareKnowledgeSnapshots(before, after)).toMatchObject({ changes: [], limited: true })
    expect(compareKnowledgeSnapshots(before, before)).toMatchObject({ changes: [], limited: false })
  })
})
