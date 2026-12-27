import type { Editor as CoreEditor } from '@tiptap/core'

import { createColumnLayoutJson, formatLocalIsoDate } from './richBlocks'

export type WorkFollowSlashCommand =
  | 'paragraph'
  | 'h1'
  | 'h2'
  | 'h3'
  | 'h4'
  | 'h5'
  | 'h6'
  | 'ul'
  | 'ol'
  | 'check'
  | 'quote'
  | 'table'
  | 'code'
  | 'mermaid'
  | 'carousel'
  | 'mathBlock'
  | 'diagram'
  | 'importExcel'
  | 'attachment'
  | 'fileCard'
  | 'callout'
  | 'toggle'
  | 'twoColumns'
  | 'threeColumns'
  | 'dateChip'
  | 'hr'
  | 'link'
  | 'subtask'
  | 'tag'
  | 'relation'
  | 'createTask'
  | 'linkTask'

export type SlashCommandGroup = '基础块' | '媒体与图表' | '高级结构' | '任务与关联'

export interface WorkFollowSlashCommandItem {
  type: WorkFollowSlashCommand
  label: string
  mark: string
  group: SlashCommandGroup
  keywords: string
  hint?: string
  noteOnly?: boolean
  deepHeading?: boolean
}

/** Shared slash-command catalog across notes, knowledge base, templates, and tasks. */
export const workFollowSlashCommands: WorkFollowSlashCommandItem[] = [
  { type: 'paragraph', label: '正文', mark: 'T', group: '基础块', keywords: 'paragraph text p zhengwen wenben 正文 段落' },
  { type: 'h1', label: '一级标题', mark: 'H1', group: '基础块', keywords: 'heading h1 biaoti yiji 标题 一级', hint: '#' },
  { type: 'h2', label: '二级标题', mark: 'H2', group: '基础块', keywords: 'heading h2 biaoti erji 标题 二级', hint: '##' },
  { type: 'h3', label: '三级标题', mark: 'H3', group: '基础块', keywords: 'heading h3 biaoti sanji 标题 三级', hint: '###' },
  { type: 'h4', label: '四级标题', mark: 'H4', group: '基础块', keywords: 'heading h4 biaoti siji 标题 四级', hint: '####', deepHeading: true },
  { type: 'h5', label: '五级标题', mark: 'H5', group: '基础块', keywords: 'heading h5 biaoti wuji 标题 五级', hint: '#####', deepHeading: true },
  { type: 'h6', label: '六级标题', mark: 'H6', group: '基础块', keywords: 'heading h6 biaoti liuji 标题 六级', hint: '######', deepHeading: true },
  { type: 'ul', label: '无序列表', mark: '•', group: '基础块', keywords: 'bullet ul list wuxu liebiao 列表', hint: '-' },
  { type: 'ol', label: '有序列表', mark: '1.', group: '基础块', keywords: 'ordered ol numbered list youxu liebiao 列表', hint: '1.' },
  { type: 'check', label: '检查清单', mark: '☑', group: '基础块', keywords: 'task checklist todo check qingdan jiancha 清单 待办', hint: '[ ]' },
  { type: 'quote', label: '引用', mark: '❝', group: '基础块', keywords: 'blockquote quote yinyong 引用', hint: '>' },
  { type: 'table', label: '表格', mark: '▦', group: '基础块', keywords: 'table grid biaoge 表格' },

  { type: 'code', label: '代码块', mark: '</>', group: '媒体与图表', keywords: 'code fence snippet daima 代码', hint: '```' },
  { type: 'mermaid', label: 'Mermaid 图表', mark: '◫', group: '媒体与图表', keywords: 'mermaid diagram flowchart sequence liuchengtu 图表 流程图' },
  { type: 'carousel', label: '幻灯片轮播', mark: '◧', group: '媒体与图表', keywords: 'carousel slides ppt lunbo huandengpian 轮播 幻灯片' },
  { type: 'mathBlock', label: '数学公式', mark: '∑', group: '媒体与图表', keywords: 'math latex katex equation shuxue gongshi 数学 公式', hint: '$$' },
  { type: 'diagram', label: '流程图 (drawio)', mark: '◇', group: '媒体与图表', keywords: 'drawio diagram flowchart liuchengtu 流程图 绘图' },
  { type: 'importExcel', label: '导入 Excel / CSV', mark: '⤓', group: '媒体与图表', keywords: 'excel xlsx csv spreadsheet daoru 导入 表格' },
  { type: 'attachment', label: '图片或附件', mark: '↥', group: '媒体与图表', keywords: 'image photo picture upload attachment tupian fujian 图片 附件' },
  { type: 'fileCard', label: '文件卡片', mark: '📎', group: '媒体与图表', keywords: 'file card attachment wenjian kapian 文件 卡片' },

  { type: 'callout', label: '提示卡片', mark: 'ℹ', group: '高级结构', keywords: 'callout alert note tip warning info tishi kapian 提示 卡片', hint: '> [!NOTE]' },
  { type: 'toggle', label: '折叠块', mark: '▸', group: '高级结构', keywords: 'toggle details collapse fold zhedie 折叠', hint: '>>>' },
  { type: 'twoColumns', label: '两栏布局', mark: '▥', group: '高级结构', keywords: 'columns two split fenlan lianglan 分栏 两栏' },
  { type: 'threeColumns', label: '三栏布局', mark: '▤', group: '高级结构', keywords: 'columns three split fenlan sanlan 分栏 三栏' },
  { type: 'dateChip', label: '日期芯片', mark: '📅', group: '高级结构', keywords: 'date today riqi jintian 日期 今天', hint: '@今天' },
  { type: 'hr', label: '水平分割线', mark: '—', group: '高级结构', keywords: 'divider hr rule line fengexian 分割线', hint: '---' },
  { type: 'link', label: '超链接', mark: '↗', group: '高级结构', keywords: 'link url href lianjie 链接' },

  { type: 'createTask', label: '创建待办', mark: '✓', group: '任务与关联', keywords: 'create task todo chuangjian daiban 创建 待办', noteOnly: true },
  { type: 'linkTask', label: '关联已有待办', mark: '↗', group: '任务与关联', keywords: 'link task todo guanlian daiban 关联 待办', noteOnly: true },
  { type: 'subtask', label: '子待办', mark: '↳', group: '任务与关联', keywords: 'subtask child zidaiban 子待办' },
  { type: 'tag', label: '行内标签', mark: '#', group: '任务与关联', keywords: 'tag hash biaoqian 标签', hint: '#' },
  { type: 'relation', label: '双链笔记 / 待办', mark: '[[', group: '任务与关联', keywords: 'wiki relation link shuanglian guanlian 双链 关联', hint: '[[' },
]

export function filterSlashCommands(commands: WorkFollowSlashCommandItem[], rawQuery: string): WorkFollowSlashCommandItem[] {
  const query = rawQuery.trim().toLowerCase()
  const exact = query.replace(/\s+/g, '')
  const showDeepHeadings = /^(?:(?:h|heading|标题)[4-6]|#{4,6}|(?:四|五|六)级)$/i.test(exact)

  return commands.filter((cmd) => {
    if (cmd.deepHeading && !showDeepHeadings) return false
    if (!query) return true
    const labelClean = cmd.label.toLowerCase().replace(/\s+/g, '')
    if (labelClean.includes(exact)) return true
    if (cmd.type.toLowerCase().includes(exact)) return true
    if (cmd.keywords.toLowerCase().includes(query)) return true
    if (cmd.hint && cmd.hint.toLowerCase() === exact) return true
    return false
  })
}

/**
 * Execute block-insertion slash commands shared by notes, knowledge base, templates, and tasks.
 * Returns true if handled; host-specific commands (link, attachment, fileCard, diagram, importExcel,
 * createTask, linkTask, subtask, tag, relation) return false so the host handles them directly.
 */
export function applyCommonSlashCommand(editor: CoreEditor, type: WorkFollowSlashCommand): boolean {
  const chain = editor.chain().focus()
  if (type === 'paragraph') { chain.setParagraph().run(); return true }
  if (type === 'h1') { chain.toggleHeading({ level: 1 }).run(); return true }
  if (type === 'h2') { chain.toggleHeading({ level: 2 }).run(); return true }
  if (type === 'h3') { chain.toggleHeading({ level: 3 }).run(); return true }
  if (type === 'h4') { chain.toggleHeading({ level: 4 }).run(); return true }
  if (type === 'h5') { chain.toggleHeading({ level: 5 }).run(); return true }
  if (type === 'h6') { chain.toggleHeading({ level: 6 }).run(); return true }
  if (type === 'ul') { chain.toggleBulletList().run(); return true }
  if (type === 'ol') { chain.toggleOrderedList().run(); return true }
  if (type === 'check') { chain.toggleTaskList().run(); return true }
  if (type === 'quote') { chain.toggleBlockquote().run(); return true }
  if (type === 'code') { chain.toggleCodeBlock().run(); return true }
  if (type === 'hr') { chain.setHorizontalRule().run(); return true }
  if (type === 'table') { chain.insertTable({ rows: 3, cols: 3, withHeaderRow: true }).run(); return true }
  if (type === 'mermaid') {
    chain.insertContent({
      type: 'codeBlock',
      attrs: { language: 'mermaid' },
      content: [{ type: 'text', text: 'flowchart LR\n  A[开始] --> B[处理] --> C[完成]' }],
    }).run()
    return true
  }
  if (type === 'carousel') {
    chain.insertContent({
      type: 'codeBlock',
      attrs: { language: 'carousel' },
      content: [{ type: 'text', text: '# 第一页\n\n内容摘要\n\n<!-- slide -->\n\n# 第二页\n\n更多内容' }],
    }).run()
    return true
  }
  if (type === 'mathBlock') {
    chain.insertContent({ type: 'mathBlock', attrs: { latex: '' } }).run()
    window.requestAnimationFrame(() => {
      const btns = editor.view.dom.querySelectorAll<HTMLButtonElement>('.wf-math-block .wf-math-btn')
      btns[btns.length - 1]?.click()
    })
    return true
  }
  if (type === 'callout') {
    chain.insertContent({ type: 'callout', attrs: { kind: 'note' }, content: [{ type: 'paragraph' }] }).run()
    return true
  }
  if (type === 'toggle') {
    chain.insertContent({ type: 'toggle', attrs: { label: '', collapsed: false }, content: [{ type: 'paragraph' }] }).run()
    return true
  }
  if (type === 'twoColumns') {
    chain.insertContent(createColumnLayoutJson(2)).run()
    return true
  }
  if (type === 'threeColumns') {
    chain.insertContent(createColumnLayoutJson(3)).run()
    return true
  }
  if (type === 'dateChip') {
    chain.insertContent({ type: 'dateChip', attrs: { date: formatLocalIsoDate() } }).run()
    return true
  }
  return false
}
