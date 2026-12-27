import type { Editor as CoreEditor, Extensions } from '@tiptap/core'
import { Extension, Node } from '@tiptap/core'
import type { Plugin } from '@tiptap/pm/state'
import { findTable } from '@tiptap/pm/tables'
import CodeBlock from '@tiptap/extension-code-block'
import Highlight from '@tiptap/extension-highlight'
import Image from '@tiptap/extension-image'
import Link from '@tiptap/extension-link'
import Placeholder from '@tiptap/extension-placeholder'
import Table from '@tiptap/extension-table'
import TableCell from '@tiptap/extension-table-cell'
import TableHeader from '@tiptap/extension-table-header'
import TableRow from '@tiptap/extension-table-row'
import TaskItem from '@tiptap/extension-task-item'
import TaskList from '@tiptap/extension-task-list'
import TextStyle from '@tiptap/extension-text-style'
import Underline from '@tiptap/extension-underline'
import StarterKit from '@tiptap/starter-kit'
import { VueNodeViewRenderer } from '@tiptap/vue-3'

import CodeBlockNode from '@/components/editor/CodeBlockNode.vue'
import DiagramBlockNode from '@/components/editor/DiagramBlockNode.vue'
import ResizableImageNode from '@/components/editor/ResizableImageNode.vue'
import { createCodeHighlightPlugin } from '@/modules/editor/codeHighlight'
import { EDITOR_TONES, isEditorTone, isLightHex, toneDataAttribute } from '@/modules/editor/colors'
import { createLeadingParagraphPlugin, createNoteInputRulesExtension, editorIndent } from '@/modules/editor/editing'
import { findReplacePlugin } from '@/modules/editor/findReplace'
import { normalizeFontSize } from '@/modules/editor/fontSizing'
import { normalizeImageWidth } from '@/modules/editor/imageSizing'
import { multiBlockPlugin } from '@/modules/editor/multiSelect'
import {
  BookmarkNode,
  CalloutNode,
  ColumnNode,
  ColumnsNode,
  DateChipNode,
  FileCardNode,
  InlineTagNode,
  MathBlockNode,
  MathInlineNode,
  ToggleNode,
  WikiLinkNode,
  WorkFollowBlockChrome,
} from '@/modules/editor/richBlocks'
import { createSectionFoldingPlugin, paragraphFocusPlugin } from '@/modules/editor/sectionFolding'
import { TABLE_MIN_COLUMN_WIDTH } from '@/modules/editor/tableSizing'
import { NoteLinkMark, TaskLinkMark, TaskReferenceNode, WorkFollowBlockId } from '@/modules/editor/taskRelations'

export type WorkFollowImageAlign = 'left' | 'center' | 'right' | 'full'
const allowedImageAligns = new Set<WorkFollowImageAlign>(['left', 'center', 'right', 'full'])

// Keep the shared color & tone mark compatible with Tiptap 2.27.
export const WorkFollowTextStyle = TextStyle.extend({
  parseHTML() {
    return [
      {
        tag: 'span[data-ink-tone]',
        getAttrs: (element: HTMLElement) => (isEditorTone(element.dataset.inkTone) ? {} : false),
      },
      ...(this.parent?.() ?? []),
    ]
  },
  addAttributes() {
    return {
      ...this.parent?.(),
      tone: toneDataAttribute('ink-tone'),
      color: {
        default: null,
        parseHTML: (element: HTMLElement) => element.style.color || null,
        renderHTML: (attributes: { color?: string | null; tone?: string | null }) =>
          attributes.tone ? {} : (attributes.color ? { style: `color: ${attributes.color}` } : {}),
      },
      fontSize: {
        default: null,
        parseHTML: (element: HTMLElement) => normalizeFontSize(element.style.fontSize),
        renderHTML: (attributes: { fontSize?: string | null }) => {
          const fontSize = normalizeFontSize(attributes.fontSize)
          return fontSize ? { style: `font-size: ${fontSize}` } : {}
        },
      },
    }
  },
})

export const WorkFollowHighlight = Highlight.extend({
  addAttributes() {
    return {
      ...this.parent?.(),
      tone: toneDataAttribute('highlight-tone'),
      color: {
        default: null,
        parseHTML: (element: HTMLElement) => element.getAttribute('data-color') || element.style.backgroundColor || null,
        renderHTML: (attributes: { color?: string | null; tone?: string | null }) =>
          isEditorTone(attributes.tone)
            ? {}
            : (attributes.color ? { 'data-color': attributes.color, style: `background-color: ${attributes.color}` } : {}),
      },
      contrast: {
        default: null,
        parseHTML: () => null,
        renderHTML: (attributes: { color?: string | null; tone?: string | null }) =>
          !isEditorTone(attributes.tone) && typeof attributes.color === 'string' && attributes.color
            ? { 'data-highlight-contrast': isLightHex(attributes.color) ? 'dark' : 'light' }
            : {},
      },
    }
  },
})

export type WorkFollowTextAlignValue = 'left' | 'center' | 'right'

const allowedTextAligns = new Set<WorkFollowTextAlignValue>(['left', 'center', 'right'])

export const WorkFollowTextAlign = Extension.create({
  name: 'workFollowTextAlign',
  addGlobalAttributes() {
    return [
      {
        types: ['heading', 'paragraph'],
        attributes: {
          textAlign: {
            default: null,
            parseHTML: (element: HTMLElement) => {
              const value = (element.dataset.align || element.style.textAlign)?.trim().toLowerCase() as WorkFollowTextAlignValue | undefined
              return value && allowedTextAligns.has(value) ? value : null
            },
            renderHTML: (attributes: { textAlign?: WorkFollowTextAlignValue | null }) => {
              const value = attributes.textAlign
              return value && allowedTextAligns.has(value) && value !== 'left'
                ? { 'data-align': value, style: `text-align: ${value}` }
                : {}
            },
          },
        },
      },
    ]
  },
})

const MAX_INDENT_LEVEL = 6

export function adjustEditorIndent(editor: CoreEditor, delta: 1 | -1): boolean {
  if (editor.view) {
    const changed = editorIndent(editor.view, delta)
    editor.view.focus()
    return changed
  }
  if (editor.isActive('taskItem')) {
    return delta > 0
      ? editor.chain().focus().sinkListItem('taskItem').run()
      : editor.chain().focus().liftListItem('taskItem').run()
  }
  if (editor.isActive('listItem')) {
    return delta > 0
      ? editor.chain().focus().sinkListItem('listItem').run()
      : editor.chain().focus().liftListItem('listItem').run()
  }
  const target = editor.isActive('heading') ? 'heading' : 'paragraph'
  const current = Number(editor.getAttributes(target).indent) || 0
  const next = Math.max(0, Math.min(MAX_INDENT_LEVEL, current + delta))
  if (next === current) return false
  return editor.chain().focus().updateAttributes(target, { indent: next || null }).run()
}

const indentAttributeSpec = {
  default: null,
  parseHTML: (element: HTMLElement) => {
    const raw = element.getAttribute('data-indent')
    if (raw) {
      const parsed = Number.parseInt(raw, 10)
      if (Number.isFinite(parsed) && parsed > 0) return Math.min(MAX_INDENT_LEVEL, parsed)
    }
    return null
  },
  renderHTML: (attributes: { indent?: number | null }) => {
    const level = Number(attributes.indent) || 0
    return level > 0
      ? { 'data-indent': String(level), style: `--wf-indent: ${level}` }
      : {}
  },
}

export const WorkFollowIndent = Extension.create<{ isBusy: () => boolean }>({
  name: 'workFollowIndent',
  // Run ahead of StarterKit's ListItem, TaskItem, and Table so Tab/Shift-Tab
  // handles nested lists, first-item list indentation, code blocks, and tables
  // uniformly without ever ejecting keyboard focus out of the editor.
  priority: 1000,
  addOptions() {
    return {
      isBusy: () => false,
    }
  },
  addGlobalAttributes() {
    return [
      {
        types: ['heading', 'paragraph'],
        attributes: {
          indent: { ...indentAttributeSpec, keepOnSplit: true },
        },
      },
      {
        types: ['bulletList', 'orderedList', 'taskList'],
        attributes: {
          indent: { ...indentAttributeSpec, keepOnSplit: false },
        },
      },
    ]
  },
  addKeyboardShortcuts() {
    const runTab = (delta: 1 | -1) => {
      const editor = this.editor
      if (!editor.isEditable || !editor.view || this.options.isBusy()) return false
      const { $from } = editor.state.selection
      if ($from.parent.type.spec.code) {
        editorIndent(editor.view, delta)
        return true
      }
      if (findTable($from)) {
        if (delta > 0) return false
        editor.commands.goToPreviousCell()
        return true
      }
      editorIndent(editor.view, delta)
      return true
    }
    return {
      Tab: () => runTab(1),
      'Shift-Tab': () => runTab(-1),
    }
  },
})

/** Keep the binary identity, width, alignment, and caption beside an image. */
export const WorkFollowImage = Image.extend({
  addAttributes() {
    return {
      ...this.parent?.(),
      attachmentId: {
        default: null,
        parseHTML: (element: HTMLElement) => element.getAttribute('data-attachment-id'),
        renderHTML: (attributes: { attachmentId?: string | null }) => attributes.attachmentId
          ? { 'data-attachment-id': attributes.attachmentId }
          : {},
      },
      width: {
        default: null,
        parseHTML: (element: HTMLElement) => normalizeImageWidth(element.getAttribute('data-image-width')),
        renderHTML: (attributes: { width?: number | null }) => {
          const width = normalizeImageWidth(attributes.width)
          return width === null ? {} : { 'data-image-width': String(width), style: `width: ${width}%` }
        },
      },
      align: {
        default: null,
        parseHTML: (element: HTMLElement) => {
          const raw = element.getAttribute('data-image-align') as WorkFollowImageAlign | null
          return raw && allowedImageAligns.has(raw) && raw !== 'center' ? raw : null
        },
        renderHTML: (attributes: { align?: WorkFollowImageAlign | null }) => {
          const align = attributes.align
          return align && allowedImageAligns.has(align) && align !== 'center'
            ? { 'data-image-align': align }
            : {}
        },
      },
      caption: {
        default: null,
        parseHTML: (element: HTMLElement) => element.getAttribute('data-image-caption') || null,
        renderHTML: (attributes: { caption?: string | null }) =>
          attributes.caption ? { 'data-image-caption': attributes.caption } : {},
      },
    }
  },
  addNodeView() {
    return VueNodeViewRenderer(ResizableImageNode)
  },
  addStorage() {
    return {
      replaceImage: null as null | ((apply: (next: { src: string; alt: string; attachmentId: string }) => void) => void),
    }
  },
})

/**
 * 流程图块：图源 .drawio 与预览 PNG 各存一个附件，revision 同时承担
 * 乐观锁校验和预览 URL 缓存失效。
 */
export const DiagramBlock = Node.create({
  name: 'diagramBlock',
  group: 'block',
  atom: true,
  draggable: true,

  addAttributes() {
    return {
      sourceAttachmentId: {
        default: null,
        parseHTML: (element: HTMLElement) => element.getAttribute('data-source-id'),
        renderHTML: (attributes: { sourceAttachmentId?: string | null }) => attributes.sourceAttachmentId
          ? { 'data-source-id': attributes.sourceAttachmentId }
          : {},
      },
      previewAttachmentId: {
        default: null,
        parseHTML: (element: HTMLElement) => element.getAttribute('data-preview-id'),
        renderHTML: (attributes: { previewAttachmentId?: string | null }) => attributes.previewAttachmentId
          ? { 'data-preview-id': attributes.previewAttachmentId }
          : {},
      },
      revision: {
        default: 1,
        parseHTML: (element: HTMLElement) => Number(element.getAttribute('data-revision')) || 1,
        renderHTML: (attributes: { revision?: number | null }) => ({ 'data-revision': String(attributes.revision ?? 1) }),
      },
      width: {
        default: null,
        parseHTML: (element: HTMLElement) => normalizeImageWidth(element.getAttribute('data-diagram-width')),
        renderHTML: (attributes: { width?: number | null }) => {
          const width = normalizeImageWidth(attributes.width)
          return width === null ? {} : { 'data-diagram-width': String(width), style: `width: ${width}%` }
        },
      },
      title: {
        default: '流程图',
        parseHTML: (element: HTMLElement) => element.getAttribute('data-title') || '流程图',
        renderHTML: (attributes: { title?: string | null }) => ({ 'data-title': attributes.title || '流程图' }),
      },
    }
  },

  parseHTML() {
    return [{ tag: 'figure[data-diagram-block]' }]
  },

  renderHTML({ node }) {
    const attrs = node.attrs as {
      sourceAttachmentId?: string | null
      previewAttachmentId?: string | null
      revision?: number | null
      title?: string | null
    }
    const previewSrc = attrs.previewAttachmentId
      ? `/api/attachments/${attrs.previewAttachmentId}?v=${attrs.revision ?? 1}`
      : ''
    return [
      'figure',
      { 'data-diagram-block': '' },
      previewSrc
        ? ['img', { src: previewSrc, alt: attrs.title || '流程图' }]
        : ['span', { class: 'diagram-block-placeholder' }, attrs.title || '流程图'],
    ]
  },

  addNodeView() {
    return VueNodeViewRenderer(DiagramBlockNode)
  },

  addStorage() {
    return {
      openEditor: null as null | ((attrs: Record<string, unknown>, applyUpdate: (next: Record<string, unknown>) => void) => void),
      editingPresence: null as Record<string, { userName: string }> | null,
    }
  },
})

export const workFollowTextColors = [
  { label: '默认文字颜色', value: null, swatch: 'currentColor' },
  { label: '灰色文字', value: EDITOR_TONES.gray.ink, swatch: EDITOR_TONES.gray.ink },
  { label: '红色文字', value: EDITOR_TONES.red.ink, swatch: EDITOR_TONES.red.ink },
  { label: '橙色文字', value: EDITOR_TONES.orange.ink, swatch: EDITOR_TONES.orange.ink },
  { label: '黄色文字', value: EDITOR_TONES.amber.ink, swatch: EDITOR_TONES.amber.ink },
  { label: '绿色文字', value: EDITOR_TONES.green.ink, swatch: EDITOR_TONES.green.ink },
  { label: '蓝色文字', value: EDITOR_TONES.blue.ink, swatch: EDITOR_TONES.blue.ink },
  { label: '紫色文字', value: EDITOR_TONES.purple.ink, swatch: EDITOR_TONES.purple.ink },
] as const

export const workFollowHighlightColors = [
  { label: '无背景色', value: null, swatch: 'transparent' },
  { label: '灰色背景', value: EDITOR_TONES.gray.fill, swatch: EDITOR_TONES.gray.fill },
  { label: '红色背景', value: EDITOR_TONES.red.fill, swatch: EDITOR_TONES.red.fill },
  { label: '橙色背景', value: EDITOR_TONES.orange.fill, swatch: EDITOR_TONES.orange.fill },
  { label: '黄色背景', value: EDITOR_TONES.amber.fill, swatch: EDITOR_TONES.amber.fill },
  { label: '绿色背景', value: EDITOR_TONES.green.fill, swatch: EDITOR_TONES.green.fill },
  { label: '蓝色背景', value: EDITOR_TONES.blue.fill, swatch: EDITOR_TONES.blue.fill },
  { label: '紫色背景', value: EDITOR_TONES.purple.fill, swatch: EDITOR_TONES.purple.fill },
] as const

export function collapseAllEmptyParagraphs(editor: CoreEditor): boolean {
  const doc = editor.state.doc
  if (doc.childCount <= 1) return false
  const children = Array.from(doc.children)
  const isEmptyParagraph = (node: (typeof children)[number]) => (
    node.type.name === 'paragraph' && node.content.size === 0
  )
  const allEmpty = children.every(isEmptyParagraph)
  const tr = editor.state.tr
  if (allEmpty) {
    tr.delete(doc.firstChild!.nodeSize, doc.content.size)
    editor.view.dispatch(tr)
    return true
  }

  let leadingEmptySize = 0
  for (const child of children) {
    if (!isEmptyParagraph(child)) break
    leadingEmptySize += child.nodeSize
  }
  if (leadingEmptySize === 0) return false
  tr.delete(0, leadingEmptySize)
  editor.view.dispatch(tr)
  return true
}

export const WorkFollowCodeBlock = CodeBlock.extend({
  addAttributes() {
    return {
      ...this.parent?.(),
      filename: {
        default: null,
        parseHTML: (element: HTMLElement) => element.getAttribute('data-filename') || null,
        renderHTML: (attributes: { filename?: string | null }) => attributes.filename
          ? { 'data-filename': attributes.filename }
          : {},
      },
      lineNumbers: {
        default: false,
        parseHTML: (element: HTMLElement) => element.getAttribute('data-line-numbers') === 'true',
        renderHTML: (attributes: { lineNumbers?: boolean }) => attributes.lineNumbers
          ? { 'data-line-numbers': 'true' }
          : {},
      },
      wrap: {
        default: false,
        parseHTML: (element: HTMLElement) => element.getAttribute('data-wrap') === 'true',
        renderHTML: (attributes: { wrap?: boolean }) => attributes.wrap
          ? { 'data-wrap': 'true' }
          : {},
      },
    }
  },
  addNodeView() {
    return VueNodeViewRenderer(CodeBlockNode)
  },
})

export function createWorkFollowEditorExtensions(
  placeholder: string,
  options: {
    collaboration?: boolean
    isBusy?: () => boolean
    sectionFolding?: boolean
    leadingParagraph?: boolean
    multiSelect?: boolean
  } = {},
): Extensions {
  const isBusy = options.isBusy ?? (() => false)
  const starterKitOptions: Parameters<typeof StarterKit.configure>[0] = {
    heading: { levels: [1, 2, 3, 4, 5, 6] },
    codeBlock: false,
  }
  if (options.collaboration) starterKitOptions.history = false

  const plugins: Plugin<any>[] = [
    createCodeHighlightPlugin(isBusy),
    findReplacePlugin,
    paragraphFocusPlugin,
  ]
  if (options.sectionFolding !== false) plugins.push(createSectionFoldingPlugin(isBusy))
  if (options.leadingParagraph !== false) plugins.push(createLeadingParagraphPlugin(isBusy))
  if (options.multiSelect !== false) plugins.push(multiBlockPlugin)

  const editorRuntimeExtension = Extension.create({
    name: 'workFollowEditorRuntime',
    addProseMirrorPlugins() {
      return plugins
    },
  })

  return [
    StarterKit.configure(starterKitOptions),
    WorkFollowCodeBlock,
    WorkFollowBlockId,
    WorkFollowBlockChrome,
    createNoteInputRulesExtension(isBusy),
    editorRuntimeExtension,
    CalloutNode,
    ToggleNode,
    MathInlineNode,
    MathBlockNode,
    ColumnNode,
    ColumnsNode,
    DateChipNode,
    InlineTagNode,
    WikiLinkNode,
    FileCardNode,
    BookmarkNode,
    TaskLinkMark,
    NoteLinkMark,
    TaskReferenceNode,
    Underline,
    WorkFollowTextStyle,
    WorkFollowTextAlign,
    WorkFollowIndent.configure({ isBusy }),
    WorkFollowHighlight.configure({ multicolor: true }),
    Link.configure({ autolink: true, openOnClick: false }),
    WorkFollowImage.configure({ inline: false }),
    DiagramBlock,
    Placeholder.configure({
      placeholder: ({ editor, node, pos }) => {
        if (node.type.name !== 'paragraph') return ''
        if (pos === 0 && editor.state.doc.childCount === 1) return placeholder
        const { selection } = editor.state
        if (editor.isEditable && editor.isFocused && selection.empty && selection.$from.depth === 1 && selection.$from.before(1) === pos) {
          return '输入正文，或键入 / 插入块'
        }
        return ''
      },
      includeChildren: false,
      showOnlyCurrent: false,
    }),
    TaskList,
    TaskItem.configure({ nested: true }),
    Table.configure({ resizable: true, cellMinWidth: TABLE_MIN_COLUMN_WIDTH, allowTableNodeSelection: true }),
    TableRow,
    TableHeader,
    TableCell,
  ]
}
