import type { Editor } from '@tiptap/core'
import { DOMParser as ProseMirrorDOMParser, DOMSerializer, Fragment, Slice, type Node as ProseMirrorNode } from '@tiptap/pm/model'
import type { EditorView } from '@tiptap/pm/view'
import DOMPurify from 'dompurify'
import MarkdownIt from 'markdown-it'
import { MarkdownSerializer, MarkdownSerializerState, defaultMarkdownSerializer } from 'prosemirror-markdown'

import { escapeHtml, highlightCodeToHtml } from './codeHighlight'

const alertMarker = /^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\](?:[ \t]+([^\n\r]*))?[ \t]*(?:\r?\n|$)/i
const fenceFilenameRe = /(?:^|\s)filename=("(?:\\.|[^"\\])*")/

function createMarkdownParser(allowHtml: boolean): MarkdownIt {
  const md = new MarkdownIt({ html: allowHtml, linkify: true })

  // GitHub-style alerts (> [!NOTE] / [!TIP] / [!IMPORTANT] / [!WARNING] / [!CAUTION])
  md.core.ruler.after('block', 'workfollow_alerts', ({ tokens }) => {
    for (let i = 0; i < tokens.length - 2; i += 1) {
      const open = tokens[i]
      const first = tokens[i + 2]
      if (open.type !== 'blockquote_open' || tokens[i + 1].type !== 'paragraph_open' || first.type !== 'inline') continue
      const match = first.content.match(alertMarker)
      if (!match) continue
      open.attrSet('data-callout', match[1].toLowerCase())
      const customTitle = match[2]?.trim() || ''
      const body = first.content.slice(match[0].length)
      const hasFollowingBlock = tokens[i + 4]?.type !== 'blockquote_close'
      if (customTitle && !body.trim() && !hasFollowingBlock) {
        first.content = customTitle
      } else {
        if (customTitle) open.attrSet('data-callout-title', customTitle)
        if (!body.trim() && hasFollowingBlock) {
          tokens.splice(i + 1, 3)
        } else {
          first.content = body
        }
      }
    }
  })

  // Task list items (- [ ] / - [x])
  md.core.ruler.after('inline', 'workfollow_task_lists', ({ tokens }) => {
    for (let i = 2; i < tokens.length; i += 1) {
      const token = tokens[i]
      if (token.type !== 'inline' || tokens[i - 1]?.type !== 'paragraph_open' || tokens[i - 2]?.type !== 'list_item_open') continue
      const match = token.content.match(/^\[([ xX])\]\s+/)
      if (!match) continue
      const checked = match[1].toLowerCase() === 'x'
      token.content = token.content.slice(match[0].length)
      if (token.children && token.children[0]?.type === 'text') {
        token.children[0].content = token.children[0].content.replace(/^\[([ xX])\]\s+/, '')
      }
      tokens[i - 2].attrSet('data-type', 'taskItem')
      tokens[i - 2].attrSet('data-checked', String(checked))
      // Mark parent ul as taskList
      for (let j = i - 3; j >= 0; j -= 1) {
        if (tokens[j].type === 'bullet_list_open') {
          tokens[j].attrSet('data-type', 'taskList')
          break
        }
        if (tokens[j].type === 'ordered_list_open') break
      }
    }
  })

  // Block math ($$ ... $$)
  md.block.ruler.after('fence', 'workfollow_math_block', (state, startLine, endLine, silent) => {
    const startPos = state.bMarks[startLine] + state.tShift[startLine]
    const maxPos = state.eMarks[startLine]
    const firstLine = state.src.slice(startPos, maxPos).trim()
    if (!firstLine.startsWith('$$')) return false
    if (silent) return true

    let content = ''
    let nextLine = startLine
    if (firstLine.length > 4 && firstLine.endsWith('$$')) {
      content = firstLine.slice(2, -2).trim()
      nextLine = startLine + 1
    } else {
      const rest = firstLine.slice(2).trim()
      const lines: string[] = rest ? [rest] : []
      let found = false
      for (let line = startLine + 1; line < endLine; line += 1) {
        const lineStart = state.bMarks[line] + state.tShift[line]
        const lineMax = state.eMarks[line]
        const text = state.src.slice(lineStart, lineMax)
        if (text.trim().endsWith('$$')) {
          const before = text.trim().slice(0, -2).trim()
          if (before) lines.push(before)
          nextLine = line + 1
          found = true
          break
        }
        lines.push(text)
      }
      if (!found) return false
      content = lines.join('\n').trim()
    }
    const token = state.push('math_block', 'div', 0)
    token.content = content
    token.map = [startLine, nextLine]
    state.line = nextLine
    return true
  })

  // Inline math ($...$)
  md.inline.ruler.after('escape', 'workfollow_math_inline', (state, silent) => {
    const pos = state.pos
    if (state.src[pos] !== '$' || state.src[pos + 1] === '$') return false
    if (pos > 0 && state.src[pos - 1] === '\\') return false
    const close = state.src.indexOf('$', pos + 1)
    if (close < 0 || close === pos + 1) return false
    const inner = state.src.slice(pos + 1, close)
    if (/\n/.test(inner) || /^\s|\s$/.test(inner)) return false
    if (/^\d+(?:[.,]\d+)*$/.test(inner.trim())) return false
    if (!silent) {
      const token = state.push('math_inline', 'span', 0)
      token.content = inner
    }
    state.pos = close + 1
    return true
  })

  md.renderer.rules.math_block = (tokens, idx) =>
    `<div data-latex="${escapeHtml(tokens[idx].content)}">${escapeHtml(tokens[idx].content)}</div>\n`
  md.renderer.rules.math_inline = (tokens, idx) =>
    `<span data-latex="${escapeHtml(tokens[idx].content)}">${escapeHtml(tokens[idx].content)}</span>`

  const defaultFence = md.renderer.rules.fence
  md.renderer.rules.fence = (tokens, idx, options, env, self) => {
    const token = tokens[idx]
    const info = token.info.trim()
    const language = info.split(/\s+/)[0] ?? ''
    const flags = info.slice(language.length)
    const filenameMatch = flags.match(fenceFilenameRe)
    const restFlags = (filenameMatch ? flags.replace(filenameMatch[0], '') : flags).trim().split(/\s+/)
    const numbered = restFlags.includes('linenumbers')
    const wrap = restFlags.includes('wrap')
    if (!filenameMatch && !numbered && !wrap) {
      return defaultFence ? defaultFence(tokens, idx, options, env, self) : `<pre><code>${escapeHtml(token.content)}</code></pre>\n`
    }
    let filename = ''
    if (filenameMatch) {
      try { filename = String(JSON.parse(filenameMatch[1])) } catch { filename = '' }
    }
    const lang = language === 'text' ? '' : language
    return `<pre data-language="${escapeHtml(lang)}" data-filename="${escapeHtml(filename)}" data-line-numbers="${numbered}" data-wrap="${wrap}"><code${lang ? ` class="language-${escapeHtml(lang)}"` : ''}>${escapeHtml(token.content)}</code></pre>\n`
  }

  return md
}

const noteMarkdownParser = createMarkdownParser(true)
const slideMarkdownParser = createMarkdownParser(false)
slideMarkdownParser.options.highlight = (str: string, lang: string) => highlightCodeToHtml(str, lang)

const SANITIZE_CONFIG = {
  USE_PROFILES: { html: true },
  ADD_ATTR: [
    'data-callout', 'data-callout-title', 'data-latex', 'data-display',
    'data-toggle-body', 'data-type', 'data-checked', 'data-caption',
    'data-indent', 'data-align', 'data-note-columns', 'data-note-column', 'data-ratios',
    'data-ink-tone', 'data-highlight-tone', 'data-block-bg', 'data-cell-bg',
    'data-note-date', 'data-note-tag', 'data-wiki-link', 'data-kind', 'data-target-id',
    'data-note-file', 'data-attachment-id', 'data-bytes', 'data-name',
    'data-note-bookmark', 'data-title', 'data-description', 'data-favicon',
    'data-language', 'data-filename', 'data-line-numbers', 'data-wrap',
    'data-image-width', 'data-image-align', 'data-image-caption',
    'data-task-link', 'data-note-link', 'data-task-reference', 'data-task-id', 'data-note-id',
  ],
}

export function markdownToDom(source: string): HTMLDivElement {
  const container = document.createElement('div')
  container.innerHTML = DOMPurify.sanitize(noteMarkdownParser.render(source), SANITIZE_CONFIG)
  for (const code of container.querySelectorAll('pre > code')) {
    const langClass = [...code.classList].find((cls) => cls.startsWith('language-'))
    if (langClass && code.parentElement && !code.parentElement.dataset.language) {
      code.parentElement.dataset.language = langClass.slice(9)
    }
    if (code.textContent?.endsWith('\n')) {
      code.textContent = code.textContent.slice(0, -1)
    }
  }
  for (const el of [...container.querySelectorAll('p > :is(a[data-note-file], a[data-note-bookmark], img[src])')]) {
    const parent = el.parentElement
    if (!parent) continue
    if (el.tagName === 'IMG') {
      if (!parent.textContent?.trim() && parent.children.length === 1) parent.replaceWith(el)
    } else if (parent.children.length === 1 && parent.textContent?.trim() === el.textContent?.trim()) {
      parent.replaceWith(el)
    }
  }
  return container
}

export { looksLikeMarkdown } from './markdownDetect'

export function pasteMarkdownIntoView(view: EditorView, text: string): boolean {
  const container = markdownToDom(text)
  const parser = ProseMirrorDOMParser.fromSchema(view.state.schema)
  const parsed = parser.parseSlice(container, { context: view.state.selection.$from })
  const hasStyledBlock = [...container.children].some((el) =>
    el.matches(':is(p,h1,h2,h3,h4,h5,h6)[data-indent], :is(p,h1,h2,h3,h4,h5,h6)[data-align], [data-block-bg], [data-callout], [data-note-columns], details'),
  )
  const slice = hasStyledBlock ? new Slice(parsed.content, 0, 0) : parsed
  if (!slice.size) return false
  view.dispatch(view.state.tr.replaceSelection(slice).scrollIntoView())
  return true
}

export function parseMarkdownToDoc(editor: Editor, source: string): ProseMirrorNode {
  const container = markdownToDom(source)
  const parsed = ProseMirrorDOMParser.fromSchema(editor.schema).parseSlice(container).content
  const content = parsed.size ? parsed : Fragment.from(editor.schema.nodes.paragraph.create())
  return editor.schema.topNodeType.createChecked(null, content)
}

const HIDDEN_METADATA_ATTRS = ['blockId']

function nodesEquivalentForMetadata(a: ProseMirrorNode, b: ProseMirrorNode): boolean {
  return a.type === b.type
    && a.textContent === b.textContent
    && a.childCount === b.childCount
    && ['src', 'href', 'latex', 'label', 'kind', 'level', 'language', 'taskId', 'targetId', 'attachmentId'].every(
      (key) => (a.attrs[key] ?? null) === (b.attrs[key] ?? null),
    )
}

export function reattachSourceMetadata(oldNode: ProseMirrorNode | undefined, nextNode: ProseMirrorNode): ProseMirrorNode {
  if (!oldNode || oldNode.type !== nextNode.type || nextNode.isText) return nextNode
  const originals: ProseMirrorNode[] = []
  const changed: ProseMirrorNode[] = []
  oldNode.forEach((child) => originals.push(child))
  nextNode.forEach((child) => changed.push(child))
  const seen = new Set<number>()
  const indices = changed.map((child, idx) => {
    const match = !seen.has(idx) && originals[idx] && nodesEquivalentForMetadata(originals[idx], child)
      ? idx
      : originals.findIndex((orig, i) => !seen.has(i) && nodesEquivalentForMetadata(orig, child))
    if (match >= 0) seen.add(match)
    return match
  })
  const content = changed.map((child, idx) => {
    const exact = indices[idx]
    const closest = exact >= 0 ? exact : (!seen.has(idx) && originals[idx]?.type === child.type ? idx : -1)
    return reattachSourceMetadata(originals[closest], child)
  })
  const attrs = { ...nextNode.attrs }
  for (const key of HIDDEN_METADATA_ATTRS) {
    if (Object.prototype.hasOwnProperty.call(attrs, key) && !attrs[key] && oldNode.attrs[key] != null) {
      attrs[key] = oldNode.attrs[key]
    }
  }
  return nextNode.type.create(attrs, Fragment.fromArray(content), nextNode.marks)
}

function serializeNodeToHtml(node: ProseMirrorNode): string {
  const dom = DOMSerializer.fromSchema(node.type.schema).serializeNode(node)
  if (dom instanceof HTMLElement) return dom.outerHTML
  const wrap = document.createElement('div')
  wrap.append(dom)
  return wrap.innerHTML
}

const baseNodes = defaultMarkdownSerializer.nodes
const baseMarks = defaultMarkdownSerializer.marks
const safeHex = (v: unknown) => (typeof v === 'string' && /^#[\da-f]{3}(?:[\da-f]{3})?$/i.test(v) ? v : '')
const toneAttr = (name: string, tone: unknown) => (typeof tone === 'string' && /^[a-z]+$/.test(tone) ? ` data-${name}-tone="${tone}"` : '')

export function documentToMarkdown(doc: ProseMirrorNode, options: { sourceMode?: boolean } = {}): string {
  const sourceMode = Boolean(options.sourceMode)

  const marks: Record<string, any> = {
    bold: baseMarks.strong,
    italic: baseMarks.em,
    code: baseMarks.code,
    link: baseMarks.link,
    strike: { open: '~~', close: '~~', mixable: true, expelEnclosingWhitespace: true },
    underline: { open: '<u>', close: '</u>', mixable: true },
    highlight: {
      open: (_: unknown, mark: any) => {
        const bg = safeHex(mark.attrs?.color)
        const style = bg ? ` style="background-color:${bg}"` : ''
        return `<mark${style}${toneAttr('highlight', mark.attrs?.tone)}>`
      },
      close: '</mark>',
    },
    textStyle: {
      open: (_: unknown, mark: any) => {
        const color = safeHex(mark.attrs?.color)
        const fontSize = typeof mark.attrs?.fontSize === 'string' ? mark.attrs.fontSize : ''
        const styles = [color ? `color:${color}` : '', fontSize ? `font-size:${fontSize}` : ''].filter(Boolean).join(';')
        const styleAttr = styles ? ` style="${styles}"` : ''
        return `<span${styleAttr}${toneAttr('ink', mark.attrs?.tone)}>`
      },
      close: '</span>',
    },
    taskLink: {
      open: (_: unknown, mark: any) => `<span data-task-link="" data-task-id="${escapeHtml(String(mark.attrs?.taskId ?? ''))}">`,
      close: '</span>',
    },
    noteLink: {
      open: (_: unknown, mark: any) => `<span data-note-link="" data-note-id="${escapeHtml(String(mark.attrs?.noteId ?? ''))}">`,
      close: '</span>',
    },
  }

  const rawNodes: Record<string, (state: MarkdownSerializerState, node: ProseMirrorNode, parent: ProseMirrorNode, index: number) => void> = {
    text: baseNodes.text,
    heading: baseNodes.heading,
    blockquote: baseNodes.blockquote,
    paragraph(state, node) {
      if (sourceMode && !node.content.size) {
        state.write('<p></p>')
        state.closeBlock(node)
      } else {
        baseNodes.paragraph(state, node, node, 0)
      }
    },
    horizontalRule: baseNodes.horizontal_rule,
    hardBreak: baseNodes.hard_break,
    listItem: baseNodes.list_item,
    taskItem: baseNodes.list_item,
    bulletList: (state, node) => state.renderList(node, '  ', () => '- '),
    orderedList(state, node) {
      const start = Number(node.attrs.start) || 1
      const width = String(start + node.childCount - 1).length
      state.renderList(node, ' '.repeat(width + 2), (i) => `${String(start + i).padStart(width, ' ')}. `)
    },
    taskList: (state, node) => state.renderList(node, '  ', (i) => (node.child(i).attrs.checked ? '- [x] ' : '- [ ] ')),
    codeBlock(state, node) {
      const maxTicks = (node.textContent.match(/`+/g) ?? []).reduce((m, run) => Math.max(m, run.length + 1), 3)
      const fence = '`'.repeat(maxTicks)
      const lang = String(node.attrs.language || '').replace(/[`\r\n]/g, '')
      const flags = [
        node.attrs.lineNumbers ? 'linenumbers' : '',
        node.attrs.wrap ? 'wrap' : '',
        node.attrs.filename ? `filename=${JSON.stringify(String(node.attrs.filename).replace(/[\r\n]/g, ''))}` : '',
      ].filter(Boolean).join(' ')
      state.write(`${fence}${flags ? `${lang || 'text'} ${flags}` : lang}\n`)
      state.text(node.textContent, false)
      state.write(`\n${fence}`)
      state.closeBlock(node)
    },
    callout(state, node) {
      state.wrapBlock('> ', null, node, () => {
        const title = String(node.attrs.title || '').replace(/[\r\n]+/g, ' ').trim()
        state.write(`[!${String(node.attrs.kind || 'note').toUpperCase()}]${title ? ` ${title}` : ''}\n`)
        state.renderContent(node)
      })
    },
    toggle(state, node) {
      state.write(`<details${node.attrs.collapsed ? '' : ' open'}><summary>${escapeHtml(String(node.attrs.label || '折叠内容'))}</summary>\n<div data-toggle-body="true">\n\n`)
      state.renderContent(node)
      state.write('\n\n</div>\n</details>')
      state.closeBlock(node)
    },
    mathInline(state, node) {
      const delim = node.attrs.display ? '$$' : '$'
      state.write(`${delim}${String(node.attrs.latex ?? '')}${delim}`)
    },
    mathBlock(state, node) {
      state.write(`$$\n${String(node.attrs.latex ?? '')}\n$$`)
      state.closeBlock(node)
    },
    image(state, node) {
      const src = String(node.attrs.src ?? '')
      if (!src) return
      if (sourceMode && (node.attrs.width || node.attrs.align || node.attrs.caption || node.attrs.attachmentId)) {
        state.write(serializeNodeToHtml(node))
      } else {
        state.write(`![${state.esc(String(node.attrs.alt ?? ''))}](${src})`)
      }
      state.closeBlock(node)
    },
    diagramBlock(state, node) {
      if (sourceMode) {
        state.write(serializeNodeToHtml(node))
      } else {
        const previewId = String(node.attrs.previewAttachmentId ?? '')
        const title = String(node.attrs.title || '流程图')
        if (previewId) state.write(`![${state.esc(title)}](/api/attachments/${previewId}?v=${Number(node.attrs.revision) || 1})`)
      }
      state.closeBlock(node)
    },
    taskReference(state, node) {
      if (sourceMode) state.write(serializeNodeToHtml(node))
      else state.write(`[[${String(node.attrs.taskId ?? '待办')}]]`)
      state.closeBlock(node)
    },
    columns(state, node) {
      state.write(serializeNodeToHtml(node))
      state.closeBlock(node)
    },
    column(state, node) {
      state.renderContent(node)
    },
    dateChip(state, node) {
      state.write(sourceMode ? serializeNodeToHtml(node) : String(node.attrs.date ?? ''))
    },
    inlineTag(state, node) {
      if (sourceMode) state.write(serializeNodeToHtml(node))
      else state.text(`#${String(node.attrs.name ?? '')}`)
    },
    wikiLink(state, node) {
      if (sourceMode) state.write(serializeNodeToHtml(node))
      else state.write(`[[${String(node.attrs.title ?? '未命名')}]]`)
    },
    fileCard(state, node) {
      if (sourceMode) state.write(serializeNodeToHtml(node))
      else state.write(`[${state.esc(String(node.attrs.name || '附件'))}](${String(node.attrs.url || '')})`)
      state.closeBlock(node)
    },
    bookmark(state, node) {
      if (sourceMode) state.write(serializeNodeToHtml(node))
      else state.write(`[${state.esc(String(node.attrs.title || node.attrs.href || '书签'))}](${String(node.attrs.href || '')})`)
      state.closeBlock(node)
    },
    table(state, node) {
      let rich = false
      node.firstChild?.forEach((cell) => { if (cell.type.name !== 'tableHeader') rich = true })
      node.descendants((cell) => {
        if (cell.attrs.backgroundColor || cell.attrs.colspan > 1 || cell.attrs.rowspan > 1 || cell.attrs.colwidth) rich = true
      })
      if (rich && sourceMode) {
        state.write(serializeNodeToHtml(node))
        state.closeBlock(node)
        return
      }
      const rows: string[][] = []
      const cellSerializer = new MarkdownSerializer(nodes, marks, { hardBreakNodeName: 'hardBreak' })
      node.forEach((row) => {
        const cells: string[] = []
        row.forEach((cell) => {
          const out = cellSerializer.serialize(cell, { tightLists: true })
          cells.push(out.trim().replace(/(?<!\\)\|/g, '\\|').replace(/\n+/g, '<br>'))
        })
        rows.push(cells)
      })
      if (!rows.length) return
      const alignment: string[] = []
      node.firstChild?.forEach((cell) => {
        const align = String(cell.attrs.align ?? '')
        alignment.push(align === 'center' ? ':---:' : align === 'right' ? '---:' : align === 'left' ? ':---' : '---')
      })
      rows.splice(1, 0, alignment)
      for (const row of rows) state.write(`| ${row.join(' | ')} |\n`)
      state.closeBlock(node)
    },
  }

  const nodes: Record<string, any> = {}
  for (const [name, fn] of Object.entries(rawNodes)) {
    nodes[name] = (state: MarkdownSerializerState, node: ProseMirrorNode, parent: ProseMirrorNode, index: number) => {
      if (
        sourceMode
        && node.isBlock
        && (
          node.attrs.bg
          || ((name === 'paragraph' || name === 'heading') && (node.attrs.textAlign || node.attrs.indent))
          || ((name === 'bulletList' || name === 'orderedList' || name === 'taskList') && node.attrs.indent)
        )
      ) {
        state.write(serializeNodeToHtml(node))
        state.closeBlock(node)
      } else {
        fn(state, node, parent, index)
      }
    }
  }

  return `${new MarkdownSerializer(nodes, marks, { hardBreakNodeName: 'hardBreak' }).serialize(doc, { tightLists: true }).trimEnd()}\n`
}

export function renderCarouselSlideHtml(source: string): string {
  return DOMPurify.sanitize(slideMarkdownParser.render(source), { USE_PROFILES: { html: true } })
}
