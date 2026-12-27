import type { JSONContent } from '@tiptap/core'
import type katexType from 'katex'

import type { Attachment, Note } from '@/services/api'
import { escapeHtml, formatCodeLangLabel, highlightCodeToHtmlAsync } from './codeHighlight'
import { EDITOR_TONES, isEditorTone } from './colors'
import { loadKatex } from './katexLoader'
import { renderMermaidDiagram } from './mermaidRenderer'
import { CALLOUT_LABELS, type CalloutKind } from './richBlocks'

type DocNode = JSONContent & {
  attrs?: Record<string, unknown>
  content?: DocNode[]
  marks?: Array<{ type?: string; attrs?: Record<string, unknown> }>
  text?: string
}

function isRecord(v: unknown): v is Record<string, unknown> {
  return typeof v === 'object' && v !== null && !Array.isArray(v)
}

function childrenOf(node: DocNode): DocNode[] {
  return Array.isArray(node.content) ? node.content.filter(isRecord) as DocNode[] : []
}

function attrsOf(node: DocNode): Record<string, unknown> {
  return isRecord(node.attrs) ? node.attrs : {}
}

function safeCssColor(value: unknown): string {
  return typeof value === 'string' && /^(?:#[\da-f]{3,8}|rgba?\([^)]+\))$/i.test(value.trim()) ? value.trim() : ''
}

function docHasMath(node: DocNode): boolean {
  if (node.type === 'mathInline' || node.type === 'mathBlock') return true
  return childrenOf(node).some(docHasMath)
}

function renderInlineHtml(node: DocNode, katexApi: typeof katexType | null): string {
  if (node.type === 'text') {
    let html = escapeHtml(String(node.text ?? ''))
    for (const mark of node.marks ?? []) {
      const attrs = isRecord(mark.attrs) ? mark.attrs : {}
      if (mark.type === 'bold') html = `<strong>${html}</strong>`
      else if (mark.type === 'italic') html = `<em>${html}</em>`
      else if (mark.type === 'underline') html = `<u>${html}</u>`
      else if (mark.type === 'strike') html = `<s>${html}</s>`
      else if (mark.type === 'code') html = `<code>${html}</code>`
      else if (mark.type === 'link') {
        const href = typeof attrs.href === 'string' ? attrs.href.trim() : ''
        if (href) html = `<a href="${escapeHtml(href)}" target="_blank" rel="noopener noreferrer">${html}</a>`
      } else if (mark.type === 'highlight') {
        const tone = isEditorTone(attrs.tone) ? EDITOR_TONES[attrs.tone].fill : safeCssColor(attrs.color)
        html = `<mark${tone ? ` style="background:${tone}"` : ''}>${html}</mark>`
      } else if (mark.type === 'textStyle') {
        const ink = isEditorTone(attrs.tone) ? EDITOR_TONES[attrs.tone].ink : safeCssColor(attrs.color)
        const fs = typeof attrs.fontSize === 'string' && /^\d+px$/.test(attrs.fontSize) ? attrs.fontSize : ''
        const style = [ink ? `color:${ink}` : '', fs ? `font-size:${fs}` : ''].filter(Boolean).join(';')
        html = `<span${style ? ` style="${style}"` : ''}>${html}</span>`
      }
    }
    return html
  }
  if (node.type === 'hardBreak') return '<br>'
  if (node.type === 'mathInline') {
    const latex = String(attrsOf(node).latex ?? '')
    return latex
      ? (katexApi ? katexApi.renderToString(latex, { displayMode: false, throwOnError: false, strict: 'ignore' }) : escapeHtml(latex))
      : ''
  }
  if (node.type === 'dateChip') {
    return `<span class="wf-exp-chip">${escapeHtml(String(attrsOf(node).date ?? ''))}</span>`
  }
  if (node.type === 'inlineTag') {
    return `<span class="wf-exp-tag">#${escapeHtml(String(attrsOf(node).name ?? ''))}</span>`
  }
  if (node.type === 'wikiLink') {
    return `<span class="wf-exp-wiki">${escapeHtml(String(attrsOf(node).title || '未命名'))}</span>`
  }
  return childrenOf(node).map((child) => renderInlineHtml(child, katexApi)).join('')
}

function blockStyleAttr(attrs: Record<string, unknown>): string {
  const styles: string[] = []
  if (isEditorTone(attrs.bg)) styles.push(`background:${EDITOR_TONES[attrs.bg].fill};padding:6px 10px;border-radius:6px`)
  if (attrs.textAlign === 'center' || attrs.textAlign === 'right') styles.push(`text-align:${attrs.textAlign}`)
  const indent = Number(attrs.indent) || 0
  if (indent > 0) styles.push(`padding-inline-start:${indent * 2}em`)
  return styles.length ? ` style="${styles.join(';')}"` : ''
}

async function renderBlockHtml(node: DocNode, katexApi: typeof katexType | null): Promise<string> {
  const attrs = attrsOf(node)
  const children = childrenOf(node)
  const styleAttr = blockStyleAttr(attrs)
  const renderChild = (child: DocNode) => renderBlockHtml(child, katexApi)

  if (node.type === 'doc') {
    const parts = await Promise.all(children.map(renderChild))
    return parts.join('\n')
  }
  if (node.type === 'paragraph') {
    return `<p${styleAttr}>${children.map((child) => renderInlineHtml(child, katexApi)).join('') || '&nbsp;'}</p>`
  }
  if (node.type === 'heading') {
    const level = Math.max(1, Math.min(6, Number(attrs.level) || 2))
    return `<h${level}${styleAttr}>${children.map((child) => renderInlineHtml(child, katexApi)).join('')}</h${level}>`
  }
  if (node.type === 'blockquote') {
    const inner = (await Promise.all(children.map(renderChild))).join('\n')
    return `<blockquote${styleAttr}>${inner}</blockquote>`
  }
  if (node.type === 'callout') {
    const kind = (typeof attrs.kind === 'string' && Object.prototype.hasOwnProperty.call(CALLOUT_LABELS, attrs.kind)
      ? attrs.kind
      : 'note') as CalloutKind
    const title = typeof attrs.title === 'string' && attrs.title ? attrs.title : CALLOUT_LABELS[kind]
    const inner = (await Promise.all(children.map(renderChild))).join('\n')
    return `<aside class="wf-exp-callout kind-${kind}"><div class="wf-exp-callout-title">${escapeHtml(title)}</div>${inner}</aside>`
  }
  if (node.type === 'toggle') {
    const label = String(attrs.label || '折叠内容')
    const inner = (await Promise.all(children.map(renderChild))).join('\n')
    return `<details open class="wf-exp-toggle"><summary>${escapeHtml(label)}</summary><div class="wf-exp-toggle-body">${inner}</div></details>`
  }
  if (node.type === 'mathBlock') {
    const latex = String(attrs.latex ?? '')
    const rendered = latex
      ? (katexApi ? katexApi.renderToString(latex, { displayMode: true, throwOnError: false, strict: 'ignore' }) : escapeHtml(latex))
      : ''
    return `<div class="wf-exp-math">${rendered}</div>`
  }
  if (node.type === 'columns') {
    const cols = await Promise.all(children.map(async (col) => {
      const inner = (await Promise.all(childrenOf(col).map(renderChild))).join('\n')
      return `<div class="wf-exp-col">${inner}</div>`
    }))
    return `<div class="wf-exp-cols" style="grid-template-columns:repeat(${Math.max(1, cols.length)},minmax(0,1fr))">${cols.join('')}</div>`
  }
  if (node.type === 'bulletList' || node.type === 'orderedList' || node.type === 'taskList') {
    const tag = node.type === 'orderedList' ? 'ol' : 'ul'
    const cls = node.type === 'taskList' ? ' class="wf-exp-task-list"' : ''
    const indent = Number(attrs.indent) || 0
    const style = indent > 0 ? ` style="margin-inline-start:${indent * 24}px"` : ''
    const items = await Promise.all(children.map(async (item) => {
      const inner = (await Promise.all(childrenOf(item).map(renderChild))).join('\n')
      if (item.type === 'taskItem') {
        const checked = attrsOf(item).checked ? ' checked' : ''
        return `<li><input type="checkbox" disabled${checked}><div>${inner}</div></li>`
      }
      return `<li>${inner}</li>`
    }))
    return `<${tag}${cls}${style}>${items.join('\n')}</${tag}>`
  }
  if (node.type === 'codeBlock') {
    const lang = String(attrs.language || '').toLowerCase()
    const raw = children.map((c) => String(c.text ?? '')).join('')
    if (lang === 'mermaid' && raw.trim()) {
      const result = await renderMermaidDiagram(raw, false)
      if (result.svg) return `<figure class="wf-exp-diagram">${result.svg}</figure>`
    }
    if (lang === 'carousel' && raw.trim()) {
      const slides = raw.split(/^\s*<!--\s*slide\s*-->\s*$/gim).map((s) => s.trim()).filter(Boolean)
      if (slides.length) {
        const { renderCarouselSlideHtml } = await import('./markdownCodec')
        return `<section class="wf-exp-carousel">${slides.map((s) => `<div class="wf-exp-slide">${renderCarouselSlideHtml(s)}</div>`).join('')}</section>`
      }
    }
    const label = String(attrs.filename || formatCodeLangLabel(lang))
    const highlighted = await highlightCodeToHtmlAsync(raw, lang)
    return `<div class="wf-exp-code"><div class="wf-exp-code-head">${escapeHtml(label)}</div><pre><code>${highlighted}</code></pre></div>`
  }
  if (node.type === 'table') {
    const rows = await Promise.all(children.map(async (row) => {
      const cells = await Promise.all(childrenOf(row).map(async (cell) => {
        const cellAttrs = attrsOf(cell)
        const tag = cell.type === 'tableHeader' ? 'th' : 'td'
        const styles: string[] = []
        if (isEditorTone(cellAttrs.backgroundColor)) styles.push(`background:${EDITOR_TONES[cellAttrs.backgroundColor].fill}`)
        if (cellAttrs.align === 'center' || cellAttrs.align === 'right') styles.push(`text-align:${cellAttrs.align}`)
        const spanAttrs = [
          Number(cellAttrs.colspan) > 1 ? ` colspan="${Number(cellAttrs.colspan)}"` : '',
          Number(cellAttrs.rowspan) > 1 ? ` rowspan="${Number(cellAttrs.rowspan)}"` : '',
          styles.length ? ` style="${styles.join(';')}"` : '',
        ].join('')
        const inner = (await Promise.all(childrenOf(cell).map(renderChild))).join('')
        return `<${tag}${spanAttrs}>${inner}</${tag}>`
      }))
      return `<tr>${cells.join('')}</tr>`
    }))
    return `<div class="wf-exp-table"><table><tbody>${rows.join('\n')}</tbody></table></div>`
  }
  if (node.type === 'image') {
    const src = String(attrs.src ?? '')
    const alt = String(attrs.alt ?? '')
    const caption = typeof attrs.caption === 'string' && attrs.caption ? `<figcaption>${escapeHtml(attrs.caption)}</figcaption>` : ''
    return src ? `<figure class="wf-exp-figure"><img src="${escapeHtml(src)}" alt="${escapeHtml(alt)}">${caption}</figure>` : ''
  }
  if (node.type === 'diagramBlock') {
    const previewId = String(attrs.previewAttachmentId ?? '')
    const title = String(attrs.title || '流程图')
    return previewId
      ? `<figure class="wf-exp-figure"><img src="/api/attachments/${escapeHtml(previewId)}?v=${Number(attrs.revision) || 1}" alt="${escapeHtml(title)}"></figure>`
      : ''
  }
  if (node.type === 'fileCard') {
    const name = String(attrs.name || '附件')
    const url = String(attrs.url || '#')
    return `<p class="wf-exp-card"><a href="${escapeHtml(url)}">📎 ${escapeHtml(name)}</a></p>`
  }
  if (node.type === 'bookmark') {
    const href = String(attrs.href || '#')
    const title = String(attrs.title || href)
    const desc = typeof attrs.description === 'string' && attrs.description ? `<small>${escapeHtml(attrs.description)}</small>` : ''
    return `<p class="wf-exp-card"><a href="${escapeHtml(href)}" target="_blank" rel="noopener noreferrer">🔗 ${escapeHtml(title)}</a>${desc}</p>`
  }
  if (node.type === 'horizontalRule') return '<hr>'
  return children.length ? (await Promise.all(children.map(renderChild))).join('\n') : ''
}

const EXPORT_STYLES = `
:root{color-scheme:light;--ink:#25282e;--muted:#6d737d;--border:#e6e8ee;--soft:#f6f7fa;--accent:#3864bd}
*{box-sizing:border-box}
body{margin:0;padding:40px 24px 72px;background:#fdfcf9;color:var(--ink);font:15px/1.75 -apple-system,BlinkMacSystemFont,"HarmonyOS Sans SC","PingFang SC",sans-serif}
article{max-width:780px;margin:0 auto}
h1.doc-title{font-size:32px;line-height:1.25;margin:0 0 24px;padding-bottom:14px;border-bottom:1px solid var(--border)}
h1,h2,h3,h4{line-height:1.3;margin:1.35em 0 .4em}
p{margin:0 0 .75em}
a{color:var(--accent)}
blockquote{margin:12px 0;padding:4px 0 4px 16px;border-left:3px solid var(--border);color:var(--muted)}
.wf-exp-callout{margin:14px 0;padding:12px 16px;border-radius:8px;border-left:3px solid var(--accent);background:#eef4fc;break-inside:avoid}
.wf-exp-callout.kind-tip{border-color:#28714c;background:#eaf6ef}
.wf-exp-callout.kind-important{border-color:#754caa;background:#f3ecfc}
.wf-exp-callout.kind-warning{border-color:#b86e14;background:#fdf5e3}
.wf-exp-callout.kind-caution{border-color:#c23d50;background:#fdecef}
.wf-exp-callout-title{font-weight:600;margin-bottom:6px}
.wf-exp-toggle{margin:12px 0;padding:10px 14px;border:1px solid var(--border);border-radius:8px;break-inside:avoid}
.wf-exp-toggle summary{font-weight:600;cursor:pointer}
.wf-exp-toggle-body{margin-top:8px}
.wf-exp-cols{display:grid;gap:16px;margin:14px 0}
.wf-exp-code{margin:14px 0;border:1px solid var(--border);border-radius:8px;background:var(--soft);overflow:hidden;break-inside:avoid}
.wf-exp-code-head{padding:6px 12px;border-bottom:1px solid var(--border);font-size:12px;color:var(--muted)}
.wf-exp-code pre{margin:0;padding:12px 14px;overflow-x:auto;font:13px/1.65 ui-monospace,"SF Mono",Menlo,monospace}
.wf-hl-keyword{color:#cf222e}.wf-hl-string{color:#0a3069}.wf-hl-number,.wf-hl-literal,.wf-hl-meta{color:#0550ae}
.wf-hl-comment{color:#6e7781;font-style:italic}.wf-hl-title{color:#8250df}.wf-hl-attr{color:#116329}.wf-hl-built-in,.wf-hl-symbol{color:#953800}
.wf-exp-table{overflow-x:auto;margin:14px 0}
table{width:100%;border-collapse:collapse}
th,td{border:1px solid var(--border);padding:8px 10px;text-align:left;vertical-align:top}
th{background:var(--soft);font-weight:600}
tr{break-inside:avoid}
.wf-exp-task-list{list-style:none;padding-left:0}
.wf-exp-task-list li{display:flex;gap:8px;align-items:flex-start}
.wf-exp-figure,.wf-exp-diagram{margin:16px 0;text-align:center;break-inside:avoid}
.wf-exp-figure img,.wf-exp-diagram svg{max-width:100%;height:auto;border-radius:6px}
.wf-exp-figure figcaption{margin-top:6px;font-size:12px;color:var(--muted)}
.wf-exp-card{margin:10px 0;padding:10px 14px;border:1px solid var(--border);border-radius:8px;background:#fff;break-inside:avoid}
.wf-exp-card small{display:block;color:var(--muted);margin-top:4px}
.wf-exp-chip,.wf-exp-tag,.wf-exp-wiki{display:inline-block;padding:1px 7px;border-radius:4px;background:var(--soft);font-size:.9em}
.wf-exp-math{margin:14px 0;text-align:center;overflow-x:auto}
.wf-exp-slide{padding:16px;border:1px solid var(--border);border-radius:8px;margin-bottom:10px;break-inside:avoid}
@media print{body{background:#fff;padding:0}article{max-width:none}h1,h2,h3,h4{break-after:avoid}}
`

export async function exportNoteToHtml(
  note: Pick<Note, 'title' | 'contentJson'>,
  attachments: Attachment[] = [],
): Promise<string> {
  const title = note.title.trim() || '未命名笔记'
  const rootNode = note.contentJson as DocNode
  const katexApi = docHasMath(rootNode) ? await loadKatex() : null
  const bodyHtml = await renderBlockHtml(rootNode, katexApi)
  const attachHtml = attachments.length
    ? `<section><h2>附件</h2><ul>${attachments.map((a) => `<li><a href="${escapeHtml(a.url)}">${escapeHtml(a.originalName)}</a></li>`).join('')}</ul></section>`
    : ''
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escapeHtml(title)}</title>
<style>${EXPORT_STYLES}</style>
</head>
<body>
<article>
<h1 class="doc-title">${escapeHtml(title)}</h1>
${bodyHtml}
${attachHtml}
</article>
</body>
</html>`
}

export async function printNoteAsPdf(
  note: Pick<Note, 'title' | 'contentJson'>,
  attachments: Attachment[] = [],
): Promise<void> {
  const html = await exportNoteToHtml(note, attachments)
  const iframe = document.createElement('iframe')
  iframe.style.position = 'fixed'
  iframe.style.right = '0'
  iframe.style.bottom = '0'
  iframe.style.width = '0'
  iframe.style.height = '0'
  iframe.style.border = '0'
  document.body.append(iframe)
  const doc = iframe.contentWindow?.document
  if (!doc || !iframe.contentWindow) {
    iframe.remove()
    return
  }
  doc.open()
  doc.write(html)
  doc.close()
  window.setTimeout(() => {
    try {
      iframe.contentWindow?.focus()
      iframe.contentWindow?.print()
    } finally {
      window.setTimeout(() => iframe.remove(), 1200)
    }
  }, 220)
}
