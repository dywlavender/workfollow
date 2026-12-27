import { Schema } from '@tiptap/pm/model'
import { EditorState, TextSelection } from '@tiptap/pm/state'
import { describe, expect, it } from 'vitest'

import { collectEmbeddedImageAttachmentIds } from './attachmentReferences'
import {
  CODE_LANGUAGE_OPTIONS,
  codeHighlightPluginKey,
  createCodeHighlightPlugin,
  ensureCodeLanguage,
  formatCodeLangLabel,
  highlightCodeToHtml,
  highlightCodeToHtmlAsync,
  normalizeCodeLang,
} from './codeHighlight'
import {
  EDITOR_PALETTE_SWATCHES,
  EDITOR_TONE_LIST,
  isEditorTone,
  isLightHex,
  normalizeHex,
} from './colors'
import {
  clearBlockFormatting,
  countWords,
  createPlainPasteTracker,
  editorIndent,
  indentableBackspaceOrEnter,
  pasteMatchingStyle,
  setParagraphStyle,
} from './editing'
import { findMatchesInDoc } from './findReplace'
import { exportNoteToHtml } from './htmlExport'
import { documentToMarkdown, looksLikeMarkdown, reattachSourceMetadata } from './markdownCodec'
import { noteToMarkdown } from './markdownExport'
import {
  formatFriendlyDate,
  formatLocalIsoDate,
  listItemMarkerAttrs,
  normalizeTagName,
  parseLocalIsoDate,
  quickDateChoices,
  WorkFollowBlockChrome,
} from './richBlocks'
import { createSectionFoldingPlugin, documentSections, toggleSection } from './sectionFolding'
import { filterSlashCommands, workFollowSlashCommands } from './slashCommands'
import { WorkFollowHighlight } from './tiptap'

const testSchema = new Schema({
  nodes: {
    doc: { content: 'block+' },
    paragraph: { group: 'block', content: 'inline*', attrs: { blockId: { default: null }, bg: { default: null }, indent: { default: null }, textAlign: { default: null } } },
    heading: { group: 'block', content: 'inline*', attrs: { level: { default: 1 }, blockId: { default: null }, bg: { default: null }, indent: { default: null }, textAlign: { default: null } } },
    blockquote: { group: 'block', content: 'block+', attrs: { bg: { default: null } } },
    codeBlock: {
      group: 'block',
      content: 'text*',
      code: true,
      marks: '',
      attrs: { language: { default: null }, filename: { default: null }, lineNumbers: { default: false }, wrap: { default: false }, blockId: { default: null } },
    },
    bulletList: { group: 'block', content: 'listItem+', attrs: { indent: { default: null }, bg: { default: null } } },
    orderedList: { group: 'block', content: 'listItem+', attrs: { start: { default: 1 }, indent: { default: null }, bg: { default: null } } },
    listItem: { content: 'paragraph block*' },
    taskList: { group: 'block', content: 'taskItem+', attrs: { indent: { default: null }, bg: { default: null } } },
    taskItem: { content: 'paragraph block*', attrs: { checked: { default: false } } },
    callout: { group: 'block', content: 'block+', attrs: { kind: { default: 'note' }, title: { default: '' }, blockId: { default: null } } },
    toggle: { group: 'block', content: 'block+', attrs: { label: { default: '' }, collapsed: { default: false }, blockId: { default: null } } },
    mathBlock: { group: 'block', atom: true, attrs: { latex: { default: '' } } },
    horizontalRule: { group: 'block', atom: true },
    hardBreak: { group: 'inline', inline: true, atom: true },
    mathInline: { group: 'inline', inline: true, atom: true, attrs: { latex: { default: '' } } },
    dateChip: { group: 'inline', inline: true, atom: true, attrs: { date: { default: '' } } },
    inlineTag: { group: 'inline', inline: true, atom: true, attrs: { name: { default: '' } } },
    wikiLink: { group: 'inline', inline: true, atom: true, attrs: { targetId: { default: '' }, kind: { default: 'note' }, title: { default: '' }, href: { default: '' } } },
    fileCard: { group: 'block', atom: true, attrs: { attachmentId: { default: '' }, url: { default: '' }, name: { default: '' }, size: { default: 0 } } },
    bookmark: { group: 'block', atom: true, attrs: { href: { default: '' }, title: { default: '' }, description: { default: '' }, favicon: { default: '' } } },
    text: { group: 'inline' },
  },
  marks: {
    bold: {},
    italic: {},
    underline: {},
    strike: {},
    code: {},
    textStyle: { attrs: { color: { default: null }, tone: { default: null }, fontSize: { default: null } } },
    highlight: { attrs: { color: { default: null }, tone: { default: null } } },
    link: { attrs: { href: { default: '' }, title: { default: null } } },
  },
})

describe('editor adaptive semantic colors', () => {
  it('exposes 11 semantic tones and 60 extended palette swatches', () => {
    expect(EDITOR_TONE_LIST).toHaveLength(11)
    expect(EDITOR_PALETTE_SWATCHES).toHaveLength(60)
    expect(isEditorTone('amber')).toBe(true)
    expect(isEditorTone('magenta')).toBe(false)
  })

  it('normalizes hex and rgb colors and detects light/dark contrast correctly', () => {
    expect(normalizeHex('#abc')).toBe('#aabbcc')
    expect(normalizeHex('  #FF00AA ')).toBe('#ff00aa')
    expect(normalizeHex('rgb(1, 2, 3)')).toBe('#010203')
    expect(normalizeHex('not-a-color')).toBeNull()
    expect(isLightHex('#ffe98a')).toBe(true)
    expect(isLightHex('#1f2937')).toBe(false)
  })
})

describe('code syntax highlighting & language catalog', () => {
  it('normalizes common aliases and formats labels', () => {
    expect(normalizeCodeLang('tsx')).toBe('typescript')
    expect(normalizeCodeLang('py')).toBe('python')
    expect(normalizeCodeLang('sh')).toBe('bash')
    expect(normalizeCodeLang('c++')).toBe('cpp')
    expect(normalizeCodeLang('yml')).toBe('yaml')
    expect(formatCodeLangLabel('ts')).toBe('TypeScript')
    expect(formatCodeLangLabel('')).toBe('纯文本')
    expect(CODE_LANGUAGE_OPTIONS.length).toBeGreaterThanOrEqual(30)
  })

  it('lazy-loads grammars on demand, produces themed wf-hl-* spans, and escapes HTML safely', async () => {
    expect(await ensureCodeLanguage('typescript')).toBe(true)
    const html = highlightCodeToHtml('const x = "<script>"', 'typescript')
    expect(html).toContain('wf-hl-keyword')
    expect(html).toContain('wf-hl-string')
    expect(html).not.toContain('<script>')
    expect(html).toContain('&lt;script&gt;')

    const rustHtml = await highlightCodeToHtmlAsync('fn main() { let n = 42; }', 'rust')
    expect(rustHtml).toContain('wf-hl-keyword')
    expect(rustHtml).toContain('wf-hl-number')
  })
})

describe('slash command fuzzy search', () => {
  it('matches Chinese labels, pinyin, English keywords, and shortcuts', () => {
    expect(filterSlashCommands(workFollowSlashCommands, 'tishi').some((c) => c.type === 'callout')).toBe(true)
    expect(filterSlashCommands(workFollowSlashCommands, 'callout').some((c) => c.type === 'callout')).toBe(true)
    expect(filterSlashCommands(workFollowSlashCommands, '公式').some((c) => c.type === 'mathBlock')).toBe(true)
    expect(filterSlashCommands(workFollowSlashCommands, 'col').some((c) => c.type === 'twoColumns')).toBe(true)
  })

  it('hides deep headings H4-H6 until explicitly searched', () => {
    const defaultList = filterSlashCommands(workFollowSlashCommands, '')
    expect(defaultList.some((c) => c.type === 'h4')).toBe(false)
    expect(filterSlashCommands(workFollowSlashCommands, 'h4').some((c) => c.type === 'h4')).toBe(true)
  })
})

describe('word count, list marker inheritance & date/tag helpers', () => {
  it('counts CJK characters and English words accurately', () => {
    const stats = countWords('工作流程 WorkFollow 2026 测试')
    expect(stats.count).toBe(8) // 6 CJK chars + 2 ASCII words
    expect(stats.minutes).toBeGreaterThanOrEqual(1)
  })

  it('inherits uniform tone/color and bold marks for list markers', () => {
    const boldMark = testSchema.marks.bold.create()
    const toneMark = testSchema.marks.textStyle.create({ tone: 'red' })
    const item = testSchema.node('listItem', null, [
      testSchema.node('paragraph', null, [testSchema.text('重点事项', [boldMark, toneMark])]),
    ])
    expect(listItemMarkerAttrs(item)).toEqual({
      'data-marker-tone': 'red',
      'data-marker-bold': 'true',
    })

    const mixedItem = testSchema.node('listItem', null, [
      testSchema.node('paragraph', null, [
        testSchema.text('前', [toneMark]),
        testSchema.text('后'),
      ]),
    ])
    expect(listItemMarkerAttrs(mixedItem)).toBeNull()
  })

  it('parses local ISO dates and normalizes inline tag names', () => {
    const now = new Date(2026, 4, 10, 12, 0, 0)
    expect(formatLocalIsoDate(now)).toBe('2026-05-10')
    expect(parseLocalIsoDate('2026-05-10')).not.toBeNull()
    expect(parseLocalIsoDate('2026-02-31')).toBeNull()
    expect(quickDateChoices(now)).toHaveLength(4)
    expect(formatFriendlyDate('2026-05-10')).toContain('5月10日')
    expect(normalizeTagName('#设计/评审 ')).toBe('设计/评审')
  })
})

describe('in-note find & heading section folding', () => {
  it('finds case-insensitive and exact matches across text blocks', () => {
    const doc = testSchema.node('doc', null, [
      testSchema.node('heading', { level: 1, blockId: 'h1' }, [testSchema.text('WorkFollow 架构')]),
      testSchema.node('paragraph', { blockId: 'p1' }, [testSchema.text('workfollow editor and WORKFOLLOW sync')]),
    ])
    expect(findMatchesInDoc(doc, 'workfollow', false)).toHaveLength(3)
    expect(findMatchesInDoc(doc, 'WorkFollow', true)).toHaveLength(1)
  })

  it('computes nested H1-H3 sections and toggles folding cleanly', () => {
    const doc = testSchema.node('doc', null, [
      testSchema.node('heading', { level: 1, blockId: 'sec-1' }, [testSchema.text('第一章')]),
      testSchema.node('paragraph', { blockId: 'p1' }, [testSchema.text('正文 1')]),
      testSchema.node('heading', { level: 2, blockId: 'sec-2' }, [testSchema.text('1.1 节')]),
      testSchema.node('paragraph', { blockId: 'p2' }, [testSchema.text('正文 2')]),
      testSchema.node('heading', { level: 1, blockId: 'sec-3' }, [testSchema.text('第二章')]),
      testSchema.node('paragraph', { blockId: 'p3' }, [testSchema.text('正文 3')]),
    ])
    const sections = documentSections(doc)
    expect(sections.get('sec-1')?.count).toBe(3)
    expect(sections.get('sec-2')?.count).toBe(1)
    expect(sections.get('sec-3')?.count).toBe(1)

    const plugin = createSectionFoldingPlugin()
    const state = EditorState.create({ doc, plugins: [plugin] })
    const tr = toggleSection(state, 'sec-1')
    expect(tr).not.toBeNull()
    const nextState = state.apply(tr!)
    expect(nextState.doc.eq(doc)).toBe(true) // Folding never mutates Yjs/ProseMirror doc
  })
})

describe('Markdown codec, metadata reattachment, Markdown/HTML export & attachment refs', () => {
  it('detects structured Markdown heuristics', () => {
    expect(looksLikeMarkdown('## 标题\n\n- 列表项')).toBe(true)
    expect(looksLikeMarkdown('> [!NOTE]\n> 提示内容')).toBe(true)
    expect(looksLikeMarkdown('普通的一段纯文本说明')).toBe(false)
  })

  it('serializes rich blocks to Markdown and preserves blockIds on reattachment', () => {
    const doc = testSchema.node('doc', null, [
      testSchema.node('heading', { level: 2, blockId: 'blk-h2' }, [testSchema.text('概览')]),
      testSchema.node('callout', { kind: 'warning', title: '注意', blockId: 'blk-call' }, [
        testSchema.node('paragraph', null, [testSchema.text('检查权限配置')]),
      ]),
      testSchema.node('codeBlock', { language: 'python', filename: 'app.py', lineNumbers: true, wrap: true }, [
        testSchema.text('print("hi")'),
      ]),
      testSchema.node('mathBlock', { latex: 'E = mc^2' }),
    ])
    const md = documentToMarkdown(doc, { sourceMode: true })
    expect(md).toContain('## 概览')
    expect(md).toContain('> [!WARNING] 注意')
    expect(md).toContain('```python linenumbers wrap filename="app.py"')
    expect(md).toContain('$$\nE = mc^2\n$$')

    const reparsed = testSchema.node('doc', null, [
      testSchema.node('heading', { level: 2, blockId: null }, [testSchema.text('概览')]),
      testSchema.node('callout', { kind: 'warning', title: '注意', blockId: null }, [
        testSchema.node('paragraph', null, [testSchema.text('检查权限配置')]),
      ]),
    ])
    const reattached = reattachSourceMetadata(doc, reparsed)
    expect(reattached.child(0).attrs.blockId).toBe('blk-h2')
    expect(reattached.child(1).attrs.blockId).toBe('blk-call')
  })

  it('exports all rich blocks to Markdown and standalone HTML cleanly', async () => {
    const contentJson = {
      type: 'doc',
      content: [
        { type: 'callout', attrs: { kind: 'tip', title: '小技巧' }, content: [{ type: 'paragraph', content: [{ type: 'text', text: '善用快捷键' }] }] },
        { type: 'toggle', attrs: { label: '展开详情', collapsed: false }, content: [{ type: 'paragraph', content: [{ type: 'text', text: '折叠内容' }] }] },
        { type: 'mathBlock', attrs: { latex: 'a^2 + b^2 = c^2' } },
        {
          type: 'paragraph',
          content: [
            { type: 'dateChip', attrs: { date: '2026-06-01' } },
            { type: 'text', text: ' ' },
            { type: 'wikiLink', attrs: { targetId: 'note-2', kind: 'note', title: '架构文档' } },
            { type: 'text', text: ' ' },
            { type: 'inlineTag', attrs: { name: '发布' } },
          ],
        },
        { type: 'fileCard', attrs: { attachmentId: 'att-file-1', url: '/api/attachments/att-file-1', name: '方案.pdf', size: 2048 } },
        { type: 'bookmark', attrs: { href: 'https://example.com', title: '示例网站', description: '用于测试' } },
      ],
    }

    const md = noteToMarkdown({ title: '测试文档', contentJson })
    expect(md).toContain('> [!TIP] 小技巧')
    expect(md).toContain('<summary>展开详情</summary>')
    expect(md).toContain('a^2 + b^2 = c^2')
    expect(md).toContain('[[架构文档]]')
    expect(md).toContain('#发布')
    expect(md).toContain('[方案.pdf](/api/attachments/att-file-1)')
    expect(md).toContain('[示例网站](https://example.com)')

    const html = await exportNoteToHtml({ title: '测试文档', contentJson })
    expect(html).toContain('<!doctype html>')
    expect(html).toContain('小技巧')
    expect(html).toContain('展开详情')
    expect(html).toContain('katex')
    expect(html).toContain('方案.pdf')
    expect(html).toContain('https://example.com')

    expect([...collectEmbeddedImageAttachmentIds(contentJson)]).toContain('att-file-1')
  })
})

describe('list & paragraph indentation and editing operations', () => {
  function mockView(doc: ReturnType<typeof testSchema.node>, from: number, to = from) {
    const view = {
      editable: true,
      state: EditorState.create({ schema: testSchema, doc, selection: TextSelection.create(doc, from, to) }),
      dispatch(tr: any) {
        view.state = view.state.apply(tr)
      },
      focus() {},
    }
    return view as any
  }

  it('indents first item at list level, nests second item, and outdents cleanly for bullet/ordered/task lists', () => {
    for (const [listType, itemType] of [
      ['bulletList', 'listItem'],
      ['orderedList', 'listItem'],
      ['taskList', 'taskItem'],
    ] as const) {
      const first = testSchema.node(itemType, null, [testSchema.node('paragraph', null, [testSchema.text('第一条')])])
      const second = testSchema.node(itemType, null, [testSchema.node('paragraph', null, [testSchema.text('第二条')])])
      const list = testSchema.node(listType, null, [first, second])
      const doc = testSchema.node('doc', null, [list])

      // 1. Tab on first item indents whole list instead of failing.
      const view = mockView(doc, 3)
      expect(editorIndent(view, 1)).toBe(true)
      expect(view.state.doc.child(0).type.name).toBe(listType)
      expect(view.state.doc.child(0).attrs.indent).toBe(1)

      // 2. Tab on second item nests into a sub-list via sinkListItem.
      const secondPos = 1 + first.nodeSize + 2
      view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, secondPos)))
      expect(editorIndent(view, 1)).toBe(true)
      expect(view.state.doc.child(0).childCount).toBe(1)
      expect(view.state.doc.child(0).child(0).lastChild?.type.name).toBe(listType)

      // 3. Shift+Tab on nested item un-nests it while keeping outer list indent.
      expect(editorIndent(view, -1)).toBe(true)
      expect(view.state.doc.child(0).childCount).toBe(2)
      expect(view.state.doc.child(0).attrs.indent).toBe(1)

      // 4. Shift+Tab on top-level item reduces outer list indent before lifting out.
      expect(editorIndent(view, -1)).toBe(true)
      expect(view.state.doc.child(0).type.name).toBe(listType)
      expect(view.state.doc.child(0).attrs.indent).toBeNull()

      // 5. Shift+Tab again lifts item out of list into a paragraph.
      expect(editorIndent(view, -1)).toBe(true)
      expect(view.state.doc.lastChild?.type.name).toBe('paragraph')

      // 6. Backspace at offset 0 of indented first list item outdents list first.
      const indentedList = testSchema.node(listType, { indent: 2 }, [first])
      const bsView = mockView(testSchema.node('doc', null, [indentedList]), 3)
      let prevented = false
      const handled = indentableBackspaceOrEnter(bsView, {
        key: 'Backspace',
        preventDefault() { prevented = true },
      } as KeyboardEvent)
      expect(handled).toBe(true)
      expect(prevented).toBe(true)
      expect(bsView.state.doc.child(0).attrs.indent).toBe(1)
    }
  })

  it('lifts only the active list item when switching to a heading and clears list indent in clearBlockFormatting', () => {
    const items = ['甲', '乙', '丙'].map((t) => testSchema.node('listItem', null, [testSchema.node('paragraph', null, [testSchema.text(t)])]))
    const doc = testSchema.node('doc', null, [testSchema.node('bulletList', { indent: 2 }, items)])
    let posSecond = 0
    doc.descendants((node, pos) => {
      if (node.isTextblock && node.textContent === '乙') posSecond = pos + 1
    })
    const view = mockView(doc, posSecond)
    expect(setParagraphStyle(view, 'h2')).toBe(true)
    expect(view.state.doc.childCount).toBe(3)
    expect(view.state.doc.child(0).type.name).toBe('bulletList')
    expect(view.state.doc.child(1).type.name).toBe('heading')
    expect(view.state.doc.child(1).attrs.level).toBe(2)
    expect(view.state.doc.child(1).textContent).toBe('乙')
    expect(view.state.doc.child(2).type.name).toBe('bulletList')

    const clearView = mockView(doc, 3, doc.content.size - 3)
    expect(clearBlockFormatting(clearView)).toBe(true)
    expect(clearView.state.doc.child(0).attrs.indent).toBeNull()
  })

  it('tracks Shift+Cmd/Ctrl+V plain paste and tags pasteMatchingStyle with uiEvent', () => {
    const tracker = createPlainPasteTracker()
    tracker.onKeyDown({ metaKey: true, shiftKey: false, altKey: false, key: 'v' } as KeyboardEvent)
    expect(tracker.consume()).toBe(false)

    tracker.onKeyDown({ metaKey: true, shiftKey: true, altKey: false, key: 'V' } as KeyboardEvent)
    expect(tracker.consume()).toBe(true)
    expect(tracker.consume()).toBe(false)
    tracker.destroy()

    const doc = testSchema.node('doc', null, [
      testSchema.node('paragraph', null, [testSchema.text('原文', [testSchema.marks.bold.create()])]),
    ])
    let capturedMeta: unknown
    const view = {
      editable: true,
      state: EditorState.create({ schema: testSchema, doc, selection: TextSelection.create(doc, 2) }),
      dispatch(tr: any) {
        capturedMeta = tr.getMeta('uiEvent')
        view.state = view.state.apply(tr)
      },
      focus() {},
    } as any
    expect(pasteMatchingStyle(view, '**不转粗体**')).toBe(true)
    expect(capturedMeta).toBe('paste')
    expect(view.state.doc.child(0).textContent).toBe('原**不转粗体**文')
  })

  it('suppresses inline light-mode background on semantic tone highlights while keeping hex contrast', () => {
    const addAttrs = WorkFollowHighlight.config.addAttributes as any
    const attrs = addAttrs.call({ parent: () => ({}) })
    expect(attrs.color.renderHTML({ color: '#f4e8bd', tone: 'amber' })).toEqual({})
    expect(attrs.tone.renderHTML({ tone: 'amber' })).toEqual({ 'data-highlight-tone': 'amber' })
    expect(attrs.contrast.renderHTML({ color: '#f4e8bd', tone: 'amber' })).toEqual({})
    expect(attrs.color.renderHTML({ color: '#1f2937', tone: null })).toEqual({
      'data-color': '#1f2937',
      style: 'background-color: #1f2937',
    })
    expect(attrs.contrast.renderHTML({ color: '#1f2937', tone: null })).toEqual({
      'data-highlight-contrast': 'light',
    })
    expect(attrs.contrast.renderHTML({ color: '#ffe98a', tone: null })).toEqual({
      'data-highlight-contrast': 'dark',
    })
  })
})

describe('incremental ProseMirror decoration performance & boundary correctness', () => {
  it('preserves neighboring block decorations and stays fast across 100 keystrokes in a 500-block doc', async () => {
    await ensureCodeLanguage('typescript')
    const blocks = []
    const bold = testSchema.marks.bold.create()
    const red = testSchema.marks.textStyle.create({ tone: 'red' })

    // 20 code blocks with line numbers + 100 colored list items + 380 paragraphs (including adjacent bg blocks)
    for (let i = 0; i < 20; i += 1) {
      blocks.push(
        testSchema.node('codeBlock', { language: 'typescript', lineNumbers: true }, [
          testSchema.text(`const v${i} = ${i}\nexport function f${i}() { return v${i} }`),
        ]),
      )
    }
    blocks.push(
      testSchema.node(
        'bulletList',
        null,
        Array.from({ length: 100 }, (_, i) =>
          testSchema.node('listItem', null, [
            testSchema.node('paragraph', null, [testSchema.text(`事项 ${i}`, [bold, red])]),
          ]),
        ),
      ),
    )
    blocks.push(testSchema.node('paragraph', { bg: 'amber' }, [testSchema.text('前一个带背景段落')]))
    blocks.push(testSchema.node('paragraph', null, [testSchema.text('正在输入的目标段落')]))
    blocks.push(testSchema.node('paragraph', { bg: 'blue' }, [testSchema.text('后一个带背景段落')]))
    for (let i = 0; i < 377; i += 1) {
      blocks.push(testSchema.node('paragraph', null, [testSchema.text(`普通正文段落 ${i}`)]))
    }

    const doc = testSchema.node('doc', null, blocks)
    const chromePlugins = (WorkFollowBlockChrome.config.addProseMirrorPlugins as any).call({})
    const codePlugin = createCodeHighlightPlugin()
    let state = EditorState.create({
      schema: testSchema,
      doc,
      plugins: [codePlugin, ...chromePlugins],
    })

    // Find the target paragraph between the two bg paragraphs.
    let targetPos = -1
    let amberPos = -1
    let bluePos = -1
    state.doc.forEach((node, offset) => {
      if (node.textContent === '前一个带背景段落') amberPos = offset
      if (node.textContent === '正在输入的目标段落') targetPos = offset + 1
      if (node.textContent === '后一个带背景段落') bluePos = offset
    })
    expect(targetPos).toBeGreaterThan(0)

    const initialCodeDecos = codeHighlightPluginKey.getState(state)?.find() ?? []
    expect(initialCodeDecos.length).toBeGreaterThan(0)

    // Measure 100 consecutive single-char keystrokes inside the target paragraph.
    const start = performance.now()
    for (let i = 0; i < 100; i += 1) {
      const tr = state.tr.insertText('a', targetPos + i)
      state = state.apply(tr)
    }
    const elapsedMs = performance.now() - start
    expect(elapsedMs).toBeLessThan(200)

    // Neighboring amber & blue bg decorations must still be intact!
    const chromePlugin = chromePlugins[0]
    const chromeSet = chromePlugin.getState(state)
    const amberDecos = chromeSet.find(amberPos, amberPos + state.doc.nodeAt(amberPos)!.nodeSize)
    expect(amberDecos.some((d: any) => d.type.attrs?.['data-block-bg'] === 'amber')).toBe(true)

    // Blue paragraph shifted right by 100 chars.
    const shiftedBluePos = bluePos + 100
    const blueDecos = chromeSet.find(shiftedBluePos, shiftedBluePos + state.doc.nodeAt(shiftedBluePos)!.nodeSize)
    expect(blueDecos.some((d: any) => d.type.attrs?.['data-block-bg'] === 'blue')).toBe(true)

    // Code block line-number widgets remain intact.
    const afterCodeDecos = codeHighlightPluginKey.getState(state)?.find() ?? []
    expect(afterCodeDecos.length).toBe(initialCodeDecos.length)

    // Editing inside the first codeBlock adds a new line-number widget incrementally.
    const firstCode = state.doc.child(0)
    const trCode = state.tr.insertText('\nconst extra = 1', firstCode.nodeSize - 1)
    state = state.apply(trCode)
    const updatedCodeDecos = codeHighlightPluginKey.getState(state)?.find() ?? []
    expect(updatedCodeDecos.length).toBeGreaterThan(initialCodeDecos.length)
  })
})
