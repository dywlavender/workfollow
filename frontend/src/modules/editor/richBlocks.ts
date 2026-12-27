import { Extension, InputRule, Node, mergeAttributes, type Editor } from '@tiptap/core'
import { Fragment, type Node as ProseMirrorNode } from '@tiptap/pm/model'
import { Plugin, PluginKey } from '@tiptap/pm/state'
import { Decoration, DecorationSet } from '@tiptap/pm/view'

import { fetchBookmarkPreview } from '@/services/api'
import { isEditorTone } from './colors'
import { changedDocRange } from './editing'
import { renderKatexInto } from './katexLoader'
import { placeFloatingPanel } from './popoverPosition'

export type CalloutKind = 'note' | 'tip' | 'important' | 'warning' | 'caution'

export const CALLOUT_LABELS: Record<CalloutKind, string> = {
  note: '提示',
  tip: '技巧',
  important: '重要',
  warning: '警告',
  caution: '注意',
}

export const CALLOUT_ICONS: Record<CalloutKind, string> = {
  note: 'ℹ',
  tip: '✦',
  important: '★',
  warning: '▲',
  caution: '!',
}

function normalizeCalloutKind(raw: unknown): CalloutKind {
  return typeof raw === 'string' && Object.prototype.hasOwnProperty.call(CALLOUT_LABELS, raw)
    ? (raw as CalloutKind)
    : 'note'
}

function updateNodeAttrs(editor: Editor, getPos: () => number | undefined, attrs: Record<string, unknown>) {
  const pos = getPos()
  if (typeof pos !== 'number' || !editor.isEditable) return
  const node = editor.state.doc.nodeAt(pos)
  if (!node) return
  editor.view.dispatch(
    editor.state.tr
      .setNodeMarkup(pos, undefined, { ...node.attrs, ...attrs })
      .setMeta('uiEvent', 'nodeView'),
  )
}

function bindEditableSync(editor: Editor, sync: () => void): () => void {
  let last = editor.isEditable
  const onEvent = () => {
    if (editor.isEditable === last) return
    last = editor.isEditable
    sync()
  }
  editor.on('update', onEvent)
  editor.on('transaction', onEvent)
  return () => {
    editor.off('update', onEvent)
    editor.off('transaction', onEvent)
  }
}

function makeControl<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  className?: string,
  ariaLabel?: string,
): HTMLElementTagNameMap[K] {
  const el = document.createElement(tag)
  if (className) el.className = className
  if (tag === 'button') (el as HTMLButtonElement).type = 'button'
  if (ariaLabel) el.setAttribute('aria-label', ariaLabel)
  return el
}

function createNodeViewSpec(
  dom: HTMLElement,
  contentDOM: HTMLElement | null,
  update: (node: ProseMirrorNode) => boolean,
  destroy?: () => void,
) {
  return {
    dom,
    contentDOM: contentDOM ?? undefined,
    update,
    destroy,
    stopEvent: (event: Event) => !contentDOM?.contains(event.target as globalThis.Node | null),
    ignoreMutation: (mutation: { type: string; target: globalThis.Node }) =>
      mutation.type !== 'selection' && !contentDOM?.contains(mutation.target),
  }
}

/* ---------- 1. Callout (提示卡片) ---------- */
export const CalloutNode = Node.create({
  name: 'callout',
  group: 'block',
  content: 'block+',
  defining: true,

  addAttributes() {
    return {
      kind: {
        default: 'note',
        parseHTML: (el: HTMLElement) => normalizeCalloutKind(el.dataset.callout),
        renderHTML: (attrs: Record<string, unknown>) => ({ 'data-callout': normalizeCalloutKind(attrs.kind) }),
      },
      title: {
        default: '',
        parseHTML: (el: HTMLElement) => el.dataset.calloutTitle || '',
        renderHTML: (attrs: Record<string, unknown>) => (attrs.title ? { 'data-callout-title': String(attrs.title) } : {}),
      },
    }
  },

  parseHTML() {
    return [
      { tag: 'blockquote[data-callout]', priority: 60 },
      { tag: 'aside[data-callout]' },
    ]
  },

  renderHTML({ node, HTMLAttributes }) {
    return [
      'blockquote',
      mergeAttributes(HTMLAttributes, {
        'data-callout': normalizeCalloutKind(node.attrs.kind),
        ...(node.attrs.title ? { 'data-callout-title': String(node.attrs.title) } : {}),
      }),
      0,
    ]
  },

  addNodeView() {
    return ({ node, editor, getPos }) => {
      const dom = makeControl('aside', 'wf-callout')
      const header = makeControl('div', 'wf-callout-header')
      header.contentEditable = 'false'

      const typeBtn = makeControl('button', 'wf-callout-kind-btn', '切换提示类型')
      const labelInput = makeControl('input', 'wf-callout-title-input', '提示卡片标题')
      labelInput.type = 'text'
      labelInput.spellcheck = false

      let current = node
      let kindMenu: HTMLElement | null = null

      const closeKindMenu = () => {
        kindMenu?.remove()
        kindMenu = null
        document.removeEventListener('pointerdown', onDocDown, true)
      }

      const onDocDown = (event: PointerEvent) => {
        if (kindMenu && !kindMenu.contains(event.target as globalThis.Node) && !typeBtn.contains(event.target as globalThis.Node)) {
          closeKindMenu()
        }
      }

      typeBtn.addEventListener('mousedown', (e) => e.preventDefault())
      typeBtn.addEventListener('click', () => {
        if (!editor.isEditable) return
        if (kindMenu) {
          closeKindMenu()
          return
        }
        const menu = makeControl('div', 'wf-floating-panel wf-callout-kind-menu')
        menu.setAttribute('role', 'menu')
        ;(Object.keys(CALLOUT_LABELS) as CalloutKind[]).forEach((kind) => {
          const item = makeControl('button', 'wf-floating-menu-item')
          item.dataset.kind = kind
          if (normalizeCalloutKind(current.attrs.kind) === kind) item.classList.add('is-selected')
          const glyph = makeControl('span', 'wf-callout-badge')
          glyph.dataset.kind = kind
          glyph.textContent = CALLOUT_ICONS[kind]
          item.append(glyph, document.createTextNode(CALLOUT_LABELS[kind]))
          item.addEventListener('mousedown', (e) => e.preventDefault())
          item.addEventListener('click', () => {
            updateNodeAttrs(editor, getPos, { kind })
            closeKindMenu()
          })
          menu.append(item)
        })
        document.body.append(menu)
        placeFloatingPanel(menu, typeBtn.getBoundingClientRect())
        kindMenu = menu
        document.addEventListener('pointerdown', onDocDown, true)
      })

      const saveTitle = () => {
        const nextTitle = labelInput.value.trim()
        if (nextTitle !== (current.attrs.title ?? '')) {
          updateNodeAttrs(editor, getPos, { title: nextTitle })
        }
      }
      labelInput.addEventListener('blur', saveTitle)
      labelInput.addEventListener('keydown', (event) => {
        if (event.isComposing || event.keyCode === 229) return
        if (event.key === 'Enter') {
          event.preventDefault()
          saveTitle()
          labelInput.blur()
          const pos = getPos()
          if (typeof pos === 'number') editor.commands.focus(pos + 2)
        } else if (event.key === 'Escape') {
          labelInput.value = String(current.attrs.title ?? '')
          labelInput.blur()
        }
      })

      header.append(typeBtn, labelInput)
      const content = makeControl('div', 'wf-callout-body')
      dom.append(header, content)

      const syncEditable = () => {
        typeBtn.disabled = !editor.isEditable
        labelInput.readOnly = !editor.isEditable
        if (!editor.isEditable) closeKindMenu()
      }

      const update = (next: ProseMirrorNode) => {
        if (next.type !== node.type) return false
        current = next
        const kind = normalizeCalloutKind(next.attrs.kind)
        dom.dataset.kind = kind
        if (isEditorTone(next.attrs.bg)) dom.dataset.blockBg = next.attrs.bg
        else delete dom.dataset.blockBg
        typeBtn.dataset.kind = kind
        typeBtn.textContent = CALLOUT_ICONS[kind]
        typeBtn.title = `${CALLOUT_LABELS[kind]}（点击切换类型）`
        labelInput.placeholder = CALLOUT_LABELS[kind]
        syncEditable()
        if (document.activeElement !== labelInput) {
          labelInput.value = String(next.attrs.title ?? '')
        }
        return true
      }

      const unbindEditable = bindEditableSync(editor, syncEditable)
      update(node)
      return createNodeViewSpec(dom, content, update, () => {
        closeKindMenu()
        unbindEditable()
      })
    }
  },
})

/* ---------- 2. Toggle (折叠块) ---------- */
export const ToggleNode = Node.create({
  name: 'toggle',
  group: 'block',
  content: 'block+',
  defining: true,

  addAttributes() {
    return {
      label: {
        default: '',
        parseHTML: (el: HTMLElement) => el.querySelector(':scope > summary')?.textContent?.trim() || '',
        renderHTML: () => ({}),
      },
      collapsed: {
        default: false,
        parseHTML: (el: HTMLElement) => !el.hasAttribute('open'),
        renderHTML: () => ({}),
      },
    }
  },

  parseHTML() {
    return [{
      tag: 'details',
      contentElement: (element: HTMLElement) => {
        const body = element.querySelector<HTMLElement>(':scope > [data-toggle-body]')
        if (body) return body
        const clone = element.cloneNode(true) as HTMLElement
        clone.querySelector(':scope > summary')?.remove()
        return clone
      },
    }]
  },

  renderHTML({ node, HTMLAttributes }) {
    return [
      'details',
      mergeAttributes(HTMLAttributes, node.attrs.collapsed ? {} : { open: 'open' }),
      ['summary', {}, String(node.attrs.label || '折叠内容')],
      ['div', { 'data-toggle-body': 'true' }, 0],
    ]
  },

  addNodeView() {
    return ({ node, editor, getPos }) => {
      const dom = makeControl('section', 'wf-toggle')
      const header = makeControl('div', 'wf-toggle-header')
      header.contentEditable = 'false'

      const toggleBtn = makeControl('button', 'wf-toggle-chevron', '展开或收起折叠块')
      toggleBtn.textContent = '▸'

      const labelInput = makeControl('input', 'wf-toggle-label-input', '折叠块标题')
      labelInput.type = 'text'
      labelInput.placeholder = '折叠内容'

      const body = makeControl('div', 'wf-toggle-body')
      const inner = makeControl('div', 'wf-toggle-content')
      body.append(inner)
      header.append(toggleBtn, labelInput)
      dom.append(header, body)

      let current = node
      let composingLabel = false

      const isCollapsed = () => body.dataset.collapsed === 'true' && body.dataset.reveal !== 'true'
      const setDisplay = (collapsed: boolean) => {
        delete body.dataset.reveal
        body.dataset.collapsed = String(collapsed)
        dom.dataset.collapsed = String(collapsed)
        toggleBtn.setAttribute('aria-expanded', String(!collapsed))
      }

      toggleBtn.addEventListener('mousedown', (e) => e.preventDefault())
      toggleBtn.addEventListener('click', () => {
        const nextCollapsed = !isCollapsed()
        if (editor.isEditable) updateNodeAttrs(editor, getPos, { collapsed: nextCollapsed })
        else setDisplay(nextCollapsed)
      })

      const saveLabel = () => {
        if (!composingLabel && labelInput.value !== (current.attrs.label ?? '')) {
          updateNodeAttrs(editor, getPos, { label: labelInput.value })
        }
      }
      labelInput.addEventListener('compositionstart', () => { composingLabel = true })
      labelInput.addEventListener('compositionend', () => { composingLabel = false; saveLabel() })
      labelInput.addEventListener('input', (e) => { if (!(e as InputEvent).isComposing) saveLabel() })
      labelInput.addEventListener('blur', saveLabel)
      labelInput.addEventListener('keydown', (event) => {
        if (composingLabel || event.isComposing || event.keyCode === 229) return
        if (event.key === 'Enter' && !event.shiftKey) {
          event.preventDefault()
          saveLabel()
          const pos = getPos()
          if (typeof pos !== 'number') return
          if (isCollapsed() && editor.isEditable) updateNodeAttrs(editor, getPos, { collapsed: false })
          editor.commands.focus(pos + 2)
        }
      })

      const syncEditable = () => {
        labelInput.readOnly = !editor.isEditable
      }

      const update = (next: ProseMirrorNode) => {
        if (next.type !== node.type) return false
        current = next
        setDisplay(Boolean(next.attrs.collapsed))
        if (isEditorTone(next.attrs.bg)) dom.dataset.blockBg = next.attrs.bg
        else delete dom.dataset.blockBg
        syncEditable()
        if (!composingLabel && document.activeElement !== labelInput) {
          labelInput.value = String(next.attrs.label ?? '')
        }
        return true
      }

      const unbindEditable = bindEditableSync(editor, syncEditable)
      update(node)
      return createNodeViewSpec(dom, inner, update, unbindEditable)
    }
  },
})

/* ---------- 3. MathInline & MathBlock (KaTeX 公式) ---------- */
function isCurrencyFragment(text: string): boolean {
  return /^\d+(?:[.,]\d+)*(?:\s*[-–~至到/]\s*)?$/.test(text.trim())
}

function openFormulaPopover(
  anchor: HTMLElement,
  initialLatex: string,
  displayMode: boolean,
  onCommit: (latex: string) => void,
): HTMLElement {
  document.querySelector('.wf-formula-popover')?.remove()
  const popover = makeControl('form', 'wf-floating-panel wf-formula-popover')
  const preview = makeControl('div', 'wf-formula-preview')
  const textarea = makeControl('textarea', 'wf-formula-input', 'LaTeX 公式')
  textarea.value = initialLatex
  textarea.placeholder = '输入 LaTeX，例如 E = mc^2'
  textarea.spellcheck = false
  textarea.rows = displayMode ? 3 : 2

  const footer = makeControl('div', 'wf-formula-footer')
  const hint = makeControl('span', 'wf-formula-hint')
  hint.textContent = '⌘/Ctrl + Enter 完成 · Esc 取消'
  const submit = makeControl('button', 'wf-formula-submit')
  submit.type = 'submit'
  submit.textContent = '完成'
  footer.append(hint, submit)
  popover.append(preview, textarea, footer)

  const renderPreview = (value: string) => {
    if (!value.trim()) {
      preview.textContent = '公式实时预览'
      preview.classList.add('is-empty')
      return
    }
    preview.classList.remove('is-empty')
    renderKatexInto(value, preview, displayMode)
  }
  renderPreview(initialLatex)

  document.body.append(popover)
  placeFloatingPanel(popover, anchor.getBoundingClientRect())

  let closed = false
  const close = (refocusAnchor = true) => {
    if (closed) return
    closed = true
    if (popover.isConnected) popover.remove()
    if (refocusAnchor && anchor.isConnected) anchor.focus({ preventScroll: true })
  }
  const commit = () => {
    if (closed) return
    if (textarea.value !== initialLatex) onCommit(textarea.value)
    close(true)
  }

  textarea.addEventListener('input', () => renderPreview(textarea.value))
  popover.addEventListener('submit', (e) => { e.preventDefault(); commit() })
  popover.addEventListener('keydown', (event) => {
    if (event.isComposing || event.keyCode === 229) return
    if (event.key === 'Escape') {
      event.preventDefault()
      close(true)
    } else if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) {
      event.preventDefault()
      commit()
    }
  })
  popover.addEventListener('focusout', (event) => {
    if (closed) return
    if (!popover.contains(event.relatedTarget as globalThis.Node | null)) close(false)
  })

  textarea.focus()
  textarea.select()
  return popover
}

function createMathNode(name: 'mathInline' | 'mathBlock', inline: boolean) {
  const tag = inline ? 'span' : 'div'
  return Node.create({
    name,
    inline,
    group: inline ? 'inline' : 'block',
    atom: true,

    addAttributes() {
      return {
        latex: {
          default: '',
          parseHTML: (el: HTMLElement) => el.dataset.latex || el.textContent || '',
          renderHTML: (attrs: Record<string, unknown>) => ({ 'data-latex': String(attrs.latex ?? '') }),
        },
        ...(inline
          ? {
              display: {
                default: false,
                parseHTML: (el: HTMLElement) => el.dataset.display === 'true',
                renderHTML: (attrs: Record<string, unknown>) => (attrs.display ? { 'data-display': 'true' } : {}),
              },
            }
          : {}),
      }
    },

    parseHTML() {
      return [{ tag: `${tag}[data-latex]` }]
    },

    renderHTML({ node, HTMLAttributes }) {
      return [tag, mergeAttributes(HTMLAttributes, { 'data-latex': String(node.attrs.latex ?? '') }), String(node.attrs.latex ?? '')]
    },

    addNodeView() {
      return ({ node, editor, getPos }) => {
        const dom = makeControl(tag, inline ? 'wf-math-inline' : 'wf-math-block')
        const button = makeControl('button', 'wf-math-btn', '编辑公式')
        dom.append(button)
        let current = node
        let popover: HTMLElement | null = null

        button.addEventListener('click', (event) => {
          event.preventDefault()
          event.stopPropagation()
          if (!editor.isEditable) return
          popover = openFormulaPopover(
            button,
            String(current.attrs.latex ?? ''),
            !inline || Boolean(current.attrs.display),
            (latex) => updateNodeAttrs(editor, getPos, { latex }),
          )
        })

        const renderMath = (target: ProseMirrorNode) => {
          const latex = String(target.attrs.latex ?? '')
          if (!latex.trim()) {
            button.textContent = '点击输入 LaTeX 公式'
            button.classList.add('is-empty')
          } else {
            button.classList.remove('is-empty')
            renderKatexInto(latex, button, !inline || Boolean(target.attrs.display))
          }
        }

        const update = (next: ProseMirrorNode) => {
          if (next.type !== node.type) return false
          if (current.attrs.latex !== next.attrs.latex || current.attrs.display !== next.attrs.display) {
            renderMath(next)
          }
          current = next
          return true
        }

        renderMath(node)
        return createNodeViewSpec(dom, null, update, () => popover?.remove())
      }
    },

    addInputRules() {
      return [
        new InputRule({
          find: inline ? /(?<![$\\])\$([^\s$\n][^$\n]*?[^\s$\n]|[^\s$\n])\$$/ : /^\$\$(.+?)\$\$$/,
          handler: ({ state, range, match, commands }) => {
            if (state.selection.$from.parent.type.spec.code) return null
            if (inline && isCurrencyFragment(match[1])) return null
            commands.insertContentAt(range, { type: name, attrs: { latex: match[1] } })
          },
        }),
      ]
    },
  })
}

export const MathInlineNode = createMathNode('mathInline', true)
export const MathBlockNode = createMathNode('mathBlock', false)

/* ---------- 4. Columns & Column (两栏 / 三栏布局) ---------- */
const MIN_COLUMN_PERCENT = 20
const equalColumnWeights = (count: number) => Array.from({ length: count }, () => 100 / count)

function normalizeColumnWeights(raw: unknown, count: number): number[] {
  if (!Array.isArray(raw) || raw.length !== count || raw.some((v) => !Number.isFinite(Number(v)) || Number(v) <= 0)) {
    return equalColumnWeights(count)
  }
  const nums = raw.map(Number)
  const sum = nums.reduce((acc, v) => acc + v, 0)
  const normalized = nums.map((v) => (v / sum) * 100)
  return normalized.every((v) => v >= MIN_COLUMN_PERCENT - 0.001) ? normalized : equalColumnWeights(count)
}

const columnsTrackTemplate = (values: number[]) =>
  values.map((v) => `minmax(0, ${v.toFixed(4)}fr)`).join(' ')

export function createColumnLayoutJson(count: 2 | 3) {
  return {
    type: 'columns',
    content: Array.from({ length: count }, () => ({
      type: 'column',
      content: [{ type: 'paragraph' }],
    })),
  }
}

export const ColumnNode = Node.create({
  name: 'column',
  content: 'block+',
  isolating: true,
  parseHTML() {
    return [{ tag: 'div[data-note-column]' }]
  },
  renderHTML() {
    return ['div', { 'data-note-column': 'true' }, 0]
  },
})

const isBlankColumn = (col: ProseMirrorNode) =>
  col.childCount === 1 && col.firstChild?.type.name === 'paragraph' && col.firstChild.content.size === 0

export const ColumnsNode = Node.create({
  name: 'columns',
  group: 'block',
  content: 'column column column?',
  isolating: true,
  defining: true,

  addAttributes() {
    return {
      ratios: {
        default: null,
        parseHTML: (el: HTMLElement) => el.dataset.ratios?.split(',').map(Number) ?? null,
        renderHTML: () => ({}),
      },
    }
  },

  parseHTML() {
    return [{ tag: 'div[data-note-columns]' }]
  },

  renderHTML({ node, HTMLAttributes }) {
    const ratios = normalizeColumnWeights(node.attrs.ratios, node.childCount)
    return [
      'div',
      mergeAttributes(HTMLAttributes, {
        'data-note-columns': 'true',
        'data-ratios': ratios.join(','),
        style: `--wf-columns-template: ${columnsTrackTemplate(ratios)}`,
      }),
      0,
    ]
  },

  addNodeView() {
    return ({ editor, node, getPos }) => {
      let current = node
      let handles: HTMLButtonElement[] = []

      const dom = makeControl('div', 'wf-columns-layout')
      const grid = makeControl('div', 'wf-columns-grid')
      const controls = makeControl('div', 'wf-columns-controls')
      controls.contentEditable = 'false'
      const tools = makeControl('div', 'wf-columns-tools')
      dom.append(grid, controls)

      const mutate = (build: (tr: typeof editor.state.tr, pos: number) => typeof editor.state.tr) => {
        const pos = getPos()
        if (!editor.isEditable || typeof pos !== 'number' || editor.state.doc.nodeAt(pos) !== current) return
        const tr = build(editor.state.tr, pos)
        if (!tr.docChanged) return
        editor.view.dispatch(tr.setMeta('uiEvent', 'nodeView'))
        editor.view.focus()
      }

      const setRatios = (values: number[] | null) => {
        mutate((tr, pos) => tr.setNodeMarkup(pos, undefined, { ...current.attrs, ratios: values }))
      }

      const listColumns = () => Array.from({ length: current.childCount }, (_, i) => current.child(i))

      const replaceColumns = (parts: ProseMirrorNode[]) => {
        const replacement = parts.length === 1
          ? parts[0].content
          : current.type.create({ ...current.attrs, ratios: null }, parts)
        mutate((tr, pos) => tr.replaceWith(pos, pos + current.nodeSize, replacement))
      }

      const addBtn = makeControl('button', 'wf-col-tool-btn', '新增一栏')
      addBtn.title = '新增一栏'
      addBtn.textContent = '+ 栏'
      addBtn.onmousedown = (e) => e.preventDefault()
      addBtn.onclick = () => {
        if (current.childCount >= 3) return
        const { column, paragraph } = editor.schema.nodes
        replaceColumns([...listColumns(), column.create(null, paragraph.create())])
      }

      const removeBtn = makeControl('button', 'wf-col-tool-btn', '删除空栏')
      removeBtn.title = '删除空栏'
      removeBtn.textContent = '删空栏'
      removeBtn.onmousedown = (e) => e.preventDefault()
      removeBtn.onclick = () => {
        const parts = listColumns()
        let emptyIdx = -1
        for (let i = parts.length - 1; i >= 0; i -= 1) {
          if (isBlankColumn(parts[i])) { emptyIdx = i; break }
        }
        if (emptyIdx >= 0) replaceColumns(parts.filter((_, i) => i !== emptyIdx))
      }

      const flattenBtn = makeControl('button', 'wf-col-tool-btn', '取消分栏')
      flattenBtn.title = '取消分栏'
      flattenBtn.textContent = '取消分栏'
      flattenBtn.onmousedown = (e) => e.preventDefault()
      flattenBtn.onclick = () => {
        const content = listColumns().reduce((acc, part) => acc.append(part.content), Fragment.empty)
        mutate((tr, pos) => tr.replaceWith(pos, pos + current.nodeSize, content))
      }

      tools.append(addBtn, removeBtn, flattenBtn)

      const previewWeights = (values: number[]) => {
        grid.style.setProperty('--wf-columns-template', columnsTrackTemplate(values))
        let left = 0
        handles.forEach((handle, index) => {
          left += values[index]
          const offset = (index + 0.5 - ((current.childCount - 1) * left) / 100) * 18
          handle.style.left = `calc(${left}% + ${offset.toFixed(2)}px)`
          handle.setAttribute('aria-valuenow', String(Math.round(left)))
        })
      }

      const adjustPair = (values: number[], index: number, delta: number) => {
        const total = values[index] + values[index + 1]
        const nextLeft = Math.max(MIN_COLUMN_PERCENT, Math.min(total - MIN_COLUMN_PERCENT, values[index] + delta))
        const next = values.slice()
        next[index] = nextLeft
        next[index + 1] = total - nextLeft
        return next
      }

      const createSeparator = (index: number) => {
        const handle = makeControl('button', 'wf-column-resize', `调整第 ${index + 1} 个分栏间距`)
        handle.setAttribute('role', 'separator')
        handle.setAttribute('aria-orientation', 'vertical')
        handle.title = '拖动调整栏宽，双击均分'
        let drag: { id: number; startX: number; width: number; original: number[]; node: ProseMirrorNode } | undefined

        handle.onpointerdown = (event) => {
          if (event.button !== 0 || !editor.isEditable) return
          event.preventDefault()
          const original = normalizeColumnWeights(current.attrs.ratios, current.childCount)
          drag = { id: event.pointerId, startX: event.clientX, width: grid.clientWidth, original, node: current }
          handle.setPointerCapture(event.pointerId)
        }
        const computeNext = (event: PointerEvent) =>
          adjustPair(drag!.original, index, (100 * (event.clientX - drag!.startX)) / Math.max(1, drag!.width))
        handle.onpointermove = (event) => {
          if (drag?.id === event.pointerId && current === drag.node) previewWeights(computeNext(event))
        }
        handle.onpointerup = (event) => {
          if (drag?.id !== event.pointerId) return
          const next = computeNext(event)
          const unchanged = current === drag.node
          const moved = Math.abs(event.clientX - drag.startX) >= 2
          drag = undefined
          if (unchanged && moved) setRatios(next)
          else previewWeights(normalizeColumnWeights(current.attrs.ratios, current.childCount))
        }
        handle.onpointercancel = () => {
          drag = undefined
          previewWeights(normalizeColumnWeights(current.attrs.ratios, current.childCount))
        }
        handle.ondblclick = () => setRatios(null)
        handle.onkeydown = (event) => {
          if (event.key !== 'ArrowLeft' && event.key !== 'ArrowRight') return
          event.preventDefault()
          setRatios(adjustPair(normalizeColumnWeights(current.attrs.ratios, current.childCount), index, event.key === 'ArrowRight' ? 2 : -2))
        }
        return handle
      }

      const syncEditable = () => {
        addBtn.hidden = !editor.isEditable || current.childCount >= 3
        removeBtn.hidden = !editor.isEditable || !listColumns().some(isBlankColumn)
        flattenBtn.hidden = !editor.isEditable
        tools.hidden = !editor.isEditable
      }

      const update = (next: ProseMirrorNode) => {
        if (next.type !== node.type) return false
        current = next
        if (isEditorTone(next.attrs.bg)) dom.dataset.blockBg = next.attrs.bg
        else delete dom.dataset.blockBg
        if (handles.length !== next.childCount - 1) {
          handles = Array.from({ length: next.childCount - 1 }, (_, i) => createSeparator(i))
          controls.replaceChildren(...handles, tools)
        }
        previewWeights(normalizeColumnWeights(current.attrs.ratios, current.childCount))
        syncEditable()
        return true
      }

      const unbindEditable = bindEditableSync(editor, syncEditable)
      update(node)
      return {
        dom,
        contentDOM: grid,
        update,
        destroy: unbindEditable,
        stopEvent: (event: Event) => controls.contains(event.target as globalThis.Node | null),
        ignoreMutation: (mutation: { type: string; target: globalThis.Node }) =>
          controls.contains(mutation.target) || (mutation.type === 'attributes' && mutation.target === grid),
      }
    }
  },
})

/* ---------- 5. DateChip (行内日期芯片) ---------- */
const pad2 = (n: number) => String(n).padStart(2, '0')
export function formatLocalIsoDate(date = new Date()): string {
  return `${date.getFullYear()}-${pad2(date.getMonth() + 1)}-${pad2(date.getDate())}`
}

export function parseLocalIsoDate(value: unknown): Date | null {
  if (typeof value !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(value)) return null
  const [y, m, d] = value.split('-').map(Number)
  const dt = new Date(0)
  dt.setHours(12, 0, 0, 0)
  dt.setFullYear(y, m - 1, d)
  return formatLocalIsoDate(dt) === value ? dt : null
}

export function quickDateChoices(now = new Date()): Array<{ title: string; date: string }> {
  const offset = (days: number) => {
    const d = new Date(now)
    d.setDate(d.getDate() + days)
    return formatLocalIsoDate(d)
  }
  const nextMonday = ((8 - now.getDay()) % 7) || 7
  return [
    { title: '今天', date: offset(0) },
    { title: '明天', date: offset(1) },
    { title: '昨天', date: offset(-1) },
    { title: '下周一', date: offset(nextMonday) },
  ]
}

export function formatFriendlyDate(value: string): string {
  const dt = parseLocalIsoDate(value)
  if (!dt) return value
  const now = new Date()
  const relative = quickDateChoices(now).slice(0, 3).find((c) => c.date === value)?.title
  const base = `${dt.getFullYear() === now.getFullYear() ? '' : `${dt.getFullYear()}年`}${dt.getMonth() + 1}月${dt.getDate()}日`
  return relative ? `${base} · ${relative}` : base
}

function openDateChipPopover(anchor: HTMLElement, currentDate: string, onPick: (next: string) => void) {
  document.querySelector('.wf-date-chip-popover')?.remove()
  const panel = makeControl('div', 'wf-floating-panel wf-date-chip-popover')

  const close = () => {
    panel.remove()
    document.removeEventListener('pointerdown', onDocDown, true)
  }
  const onDocDown = (event: PointerEvent) => {
    if (!panel.contains(event.target as globalThis.Node) && !anchor.contains(event.target as globalThis.Node)) close()
  }

  for (const choice of quickDateChoices()) {
    const btn = makeControl('button', 'wf-floating-menu-item')
    if (choice.date === currentDate) btn.classList.add('is-selected')
    const left = makeControl('span')
    left.textContent = choice.title
    const right = makeControl('small')
    right.textContent = choice.date
    btn.append(left, right)
    btn.onmousedown = (e) => e.preventDefault()
    btn.onclick = () => { onPick(choice.date); close() }
    panel.append(btn)
  }

  const form = makeControl('div', 'wf-date-picker-row')
  const input = makeControl('input', 'wf-date-picker-input', '选择日期')
  input.type = 'date'
  input.value = parseLocalIsoDate(currentDate) ? currentDate : formatLocalIsoDate()
  const apply = makeControl('button', 'wf-date-picker-apply')
  apply.textContent = '确定'
  apply.onclick = () => {
    if (parseLocalIsoDate(input.value)) onPick(input.value)
    close()
  }
  form.onkeydown = (e) => {
    if (e.key === 'Escape') { e.preventDefault(); close() }
    if (e.key === 'Enter') { e.preventDefault(); apply.click() }
  }
  form.append(input, apply)
  panel.append(form)

  document.body.append(panel)
  placeFloatingPanel(panel, anchor.getBoundingClientRect())
  document.addEventListener('pointerdown', onDocDown, true)
}

export const DateChipNode = Node.create({
  name: 'dateChip',
  inline: true,
  group: 'inline',
  atom: true,

  addAttributes() {
    return {
      date: {
        default: '',
        parseHTML: (el: HTMLElement) => el.dataset.noteDate || '',
        renderHTML: (attrs: Record<string, unknown>) => ({ 'data-note-date': String(attrs.date ?? '') }),
      },
    }
  },

  parseHTML() {
    return [{
      tag: 'span[data-note-date]',
      getAttrs: (el: HTMLElement) => (parseLocalIsoDate(el.dataset.noteDate) ? null : false),
    }]
  },

  renderText({ node }) {
    return String(node.attrs.date ?? '')
  },

  renderHTML({ node, HTMLAttributes }) {
    return ['span', mergeAttributes(HTMLAttributes, { 'data-note-date': String(node.attrs.date ?? ''), class: 'wf-date-chip' }), String(node.attrs.date ?? '')]
  },

  addNodeView() {
    return ({ editor, node, getPos }) => {
      const span = makeControl('span', 'wf-date-chip')
      span.contentEditable = 'false'
      span.setAttribute('role', 'button')
      span.tabIndex = 0
      const iconSpan = makeControl('span', 'wf-date-chip-icon')
      iconSpan.textContent = '📅'
      iconSpan.setAttribute('aria-hidden', 'true')
      const label = makeControl('span')
      span.append(iconSpan, label)

      let current = node
      const openPicker = (event: Event) => {
        if (!editor.isEditable || typeof getPos() !== 'number') return
        event.preventDefault()
        openDateChipPopover(span, String(current.attrs.date ?? ''), (nextDate) => {
          updateNodeAttrs(editor, getPos, { date: nextDate })
        })
      }
      span.onclick = openPicker
      span.onkeydown = (e) => { if (e.key === 'Enter' || e.key === ' ') openPicker(e) }

      const update = (next: ProseMirrorNode) => {
        if (next.type !== node.type) return false
        current = next
        const dateVal = String(next.attrs.date ?? '')
        span.dataset.noteDate = dateVal
        span.dataset.past = String(Boolean(dateVal && dateVal < formatLocalIsoDate()))
        span.setAttribute('aria-label', `调整日期 ${dateVal}`)
        label.textContent = formatFriendlyDate(dateVal)
        return true
      }
      update(node)
      return {
        dom: span,
        update,
        stopEvent: (e: Event) => e.type === 'click' || e.type === 'keydown',
      }
    }
  },
})

/* ---------- 6. InlineTag (#行内标签) ---------- */
export function normalizeTagName(value: unknown): string {
  return String(value ?? '').trim().replace(/^#+|#+$/gu, '').trim()
}

export const InlineTagNode = Node.create({
  name: 'inlineTag',
  inline: true,
  group: 'inline',
  atom: true,

  addAttributes() {
    return {
      name: {
        default: '',
        parseHTML: (el: HTMLElement) => normalizeTagName(el.dataset.noteTag),
        renderHTML: (attrs: Record<string, unknown>) => ({ 'data-note-tag': normalizeTagName(attrs.name) }),
      },
    }
  },

  parseHTML() {
    return [{
      tag: 'span[data-note-tag]',
      getAttrs: (el: HTMLElement) => (normalizeTagName(el.dataset.noteTag) ? null : false),
    }]
  },

  renderText({ node }) {
    return `#${String(node.attrs.name ?? '')}`
  },

  renderHTML({ node, HTMLAttributes }) {
    const name = normalizeTagName(node.attrs.name)
    return ['span', mergeAttributes(HTMLAttributes, { 'data-note-tag': name, class: 'wf-inline-tag' }), `#${name}`]
  },
})

/* ---------- 7. WikiLink ([[ 双向链接) ---------- */
export const WikiLinkNode = Node.create({
  name: 'wikiLink',
  inline: true,
  group: 'inline',
  atom: true,

  addAttributes() {
    return {
      kind: {
        default: 'note',
        parseHTML: (el: HTMLElement) => {
          const k = el.dataset.kind
          return k === 'task' || k === 'knowledge' ? k : 'note'
        },
        renderHTML: (attrs: Record<string, unknown>) => ({ 'data-kind': String(attrs.kind || 'note') }),
      },
      targetId: {
        default: '',
        parseHTML: (el: HTMLElement) => el.dataset.targetId || '',
        renderHTML: (attrs: Record<string, unknown>) => ({ 'data-target-id': String(attrs.targetId || '') }),
      },
      title: {
        default: '',
        parseHTML: (el: HTMLElement) => el.textContent?.trim() || '',
        renderHTML: () => ({}),
      },
      href: {
        default: '',
        parseHTML: (el: HTMLElement) => el.getAttribute('href') || '',
        renderHTML: (attrs: Record<string, unknown>) => {
          const href = String(attrs.href || '')
          return href ? { href } : {}
        },
      },
    }
  },

  parseHTML() {
    return [{ tag: 'a[data-wiki-link]', priority: 75 }]
  },

  renderText({ node }) {
    return String(node.attrs.title || '未命名')
  },

  renderHTML({ node, HTMLAttributes }) {
    const kind = String(node.attrs.kind || 'note')
    const targetId = String(node.attrs.targetId || '')
    const href = String(node.attrs.href || (kind === 'task' ? `/todos?task=${targetId}` : `/notes?note=${targetId}`))
    return [
      'a',
      mergeAttributes(HTMLAttributes, {
        href,
        class: 'wf-wiki-link',
        'data-wiki-link': 'true',
        'data-kind': kind,
        'data-target-id': targetId,
      }),
      String(node.attrs.title || '未命名'),
    ]
  },
})

/* ---------- 8. FileCard (正文内联文件卡片) ---------- */
function formatByteSize(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes <= 0) return ''
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
}

export const FileCardNode = Node.create({
  name: 'fileCard',
  group: 'block',
  atom: true,
  draggable: true,

  addAttributes() {
    return {
      attachmentId: {
        default: '',
        parseHTML: (el: HTMLElement) => el.dataset.attachmentId || '',
        renderHTML: (attrs: Record<string, unknown>) => (attrs.attachmentId ? { 'data-attachment-id': String(attrs.attachmentId) } : {}),
      },
      url: {
        default: '',
        parseHTML: (el: HTMLElement) => el.getAttribute('href') || el.dataset.url || '',
        renderHTML: (attrs: Record<string, unknown>) => (attrs.url ? { href: String(attrs.url) } : {}),
      },
      name: {
        default: '附件',
        parseHTML: (el: HTMLElement) => el.dataset.name || el.textContent?.trim() || '附件',
        renderHTML: (attrs: Record<string, unknown>) => ({ 'data-name': String(attrs.name || '附件') }),
      },
      size: {
        default: 0,
        parseHTML: (el: HTMLElement) => Number(el.dataset.bytes) || 0,
        renderHTML: (attrs: Record<string, unknown>) => ({ 'data-bytes': String(Number(attrs.size) || 0) }),
      },
      mimeType: {
        default: '',
        parseHTML: (el: HTMLElement) => el.dataset.mimeType || '',
        renderHTML: (attrs: Record<string, unknown>) => (attrs.mimeType ? { 'data-mime-type': String(attrs.mimeType) } : {}),
      },
    }
  },

  parseHTML() {
    return [{ tag: 'a[data-note-file]', priority: 75 }]
  },

  renderText({ node }) {
    return String(node.attrs.name || '附件')
  },

  renderHTML({ node, HTMLAttributes }) {
    return [
      'a',
      mergeAttributes(HTMLAttributes, {
        'data-note-file': 'true',
        'data-attachment-id': String(node.attrs.attachmentId || ''),
        'data-bytes': String(Number(node.attrs.size) || 0),
        'data-name': String(node.attrs.name || '附件'),
        href: String(node.attrs.url || (node.attrs.attachmentId ? `/api/attachments/${node.attrs.attachmentId}` : '#')),
      }),
      String(node.attrs.name || '附件'),
    ]
  },

  addNodeView() {
    return ({ editor, node, getPos }) => {
      const dom = makeControl('div', 'wf-asset-card wf-file-card')
      dom.contentEditable = 'false'
      const badge = makeControl('span', 'wf-asset-badge')
      const info = makeControl('div', 'wf-asset-info')
      const nameLink = makeControl('a', 'wf-asset-name')
      nameLink.target = '_blank'
      nameLink.rel = 'noopener noreferrer'
      const detail = makeControl('div', 'wf-asset-desc')
      info.append(nameLink, detail)

      const actions = makeControl('div', 'wf-asset-actions')
      const downloadBtn = makeControl('a', 'wf-asset-action-btn', '下载文件')
      downloadBtn.textContent = '打开'
      downloadBtn.target = '_blank'
      downloadBtn.rel = 'noopener noreferrer'

      let current = node
      const removeBtn = makeControl('button', 'wf-asset-action-btn is-danger', '移除文件卡片')
      removeBtn.textContent = '移除'
      removeBtn.onclick = () => {
        const pos = getPos()
        if (typeof pos === 'number' && editor.isEditable) {
          editor.commands.deleteRange({ from: pos, to: pos + current.nodeSize })
        }
      }
      actions.append(downloadBtn, removeBtn)
      dom.append(badge, info, actions)

      const update = (next: ProseMirrorNode) => {
        if (next.type !== node.type) return false
        current = next
        const fileName = String(next.attrs.name || '附件')
        const url = String(next.attrs.url || (next.attrs.attachmentId ? `/api/attachments/${next.attrs.attachmentId}` : ''))
        const ext = fileName.includes('.') ? fileName.split('.').pop()!.slice(0, 6).toUpperCase() : 'FILE'
        badge.textContent = ext
        nameLink.textContent = fileName
        nameLink.href = url || '#'
        downloadBtn.href = url || '#'
        downloadBtn.hidden = !url
        const sizeLabel = formatByteSize(Number(next.attrs.size) || 0)
        detail.textContent = [ext, sizeLabel].filter(Boolean).join(' · ')
        removeBtn.hidden = !editor.isEditable
        if (isEditorTone(next.attrs.bg)) dom.dataset.blockBg = next.attrs.bg
        else delete dom.dataset.blockBg
        return true
      }

      update(node)
      return createNodeViewSpec(dom, null, update)
    }
  },
})

/* ---------- 9. Bookmark (网页书签卡片) ---------- */
function safeWebHref(raw: unknown): string {
  if (typeof raw !== 'string') return ''
  try {
    const parsed = new URL(raw.trim())
    return parsed.protocol === 'https:' || parsed.protocol === 'http:' ? parsed.href : ''
  } catch {
    return ''
  }
}

export const BookmarkNode = Node.create({
  name: 'bookmark',
  group: 'block',
  atom: true,
  draggable: true,

  addAttributes() {
    return {
      href: {
        default: '',
        parseHTML: (el: HTMLElement) => safeWebHref(el.getAttribute('href')),
        renderHTML: (attrs: Record<string, unknown>) => ({ href: safeWebHref(attrs.href) }),
      },
      title: {
        default: '',
        parseHTML: (el: HTMLElement) => el.dataset.title || '',
        renderHTML: (attrs: Record<string, unknown>) => (attrs.title ? { 'data-title': String(attrs.title) } : {}),
      },
      description: {
        default: '',
        parseHTML: (el: HTMLElement) => el.dataset.description || '',
        renderHTML: (attrs: Record<string, unknown>) => (attrs.description ? { 'data-description': String(attrs.description) } : {}),
      },
      favicon: {
        default: '',
        parseHTML: (el: HTMLElement) => el.dataset.favicon || '',
        renderHTML: (attrs: Record<string, unknown>) => (attrs.favicon ? { 'data-favicon': String(attrs.favicon) } : {}),
      },
    }
  },

  parseHTML() {
    return [{ tag: 'a[data-note-bookmark][href]', priority: 75 }]
  },

  renderText({ node }) {
    return String(node.attrs.title || node.attrs.href || '')
  },

  renderHTML({ node, HTMLAttributes }) {
    const href = safeWebHref(node.attrs.href)
    return [
      'a',
      mergeAttributes(HTMLAttributes, {
        href,
        'data-note-bookmark': 'true',
        'data-title': String(node.attrs.title || ''),
        'data-description': String(node.attrs.description || ''),
        'data-favicon': String(node.attrs.favicon || ''),
      }),
      String(node.attrs.title || href),
    ]
  },

  addNodeView() {
    return ({ editor, node, getPos }) => {
      const dom = makeControl('div', 'wf-asset-card wf-bookmark-card')
      dom.contentEditable = 'false'
      const badge = makeControl('span', 'wf-asset-badge wf-bookmark-icon')
      const info = makeControl('div', 'wf-asset-info')
      const titleLink = makeControl('a', 'wf-asset-name')
      titleLink.target = '_blank'
      titleLink.rel = 'noopener noreferrer'
      const desc = makeControl('div', 'wf-asset-desc')
      const domainLine = makeControl('div', 'wf-bookmark-host')
      info.append(titleLink, desc, domainLine)

      const actions = makeControl('div', 'wf-asset-actions')
      let current = node
      let loading = false

      const refreshBtn = makeControl('button', 'wf-asset-action-btn', '获取网页信息')
      refreshBtn.textContent = '抓取'
      refreshBtn.onclick = async () => {
        const href = safeWebHref(current.attrs.href)
        if (!href || loading || !editor.isEditable) return
        loading = true
        refreshBtn.disabled = true
        refreshBtn.textContent = '…'
        try {
          const meta = await fetchBookmarkPreview(href)
          updateNodeAttrs(editor, getPos, {
            title: meta.title || current.attrs.title,
            description: meta.description || current.attrs.description,
            favicon: meta.favicon || current.attrs.favicon,
          })
        } catch {
          // Ignore network/SSRF error gracefully; keep fallback domain.
        } finally {
          loading = false
          refreshBtn.disabled = false
          refreshBtn.textContent = '抓取'
        }
      }

      const removeBtn = makeControl('button', 'wf-asset-action-btn is-danger', '移除书签')
      removeBtn.textContent = '移除'
      removeBtn.onclick = () => {
        const pos = getPos()
        if (typeof pos === 'number' && editor.isEditable) {
          editor.commands.deleteRange({ from: pos, to: pos + current.nodeSize })
        }
      }

      actions.append(refreshBtn, removeBtn)
      dom.append(badge, info, actions)

      const update = (next: ProseMirrorNode) => {
        if (next.type !== node.type) return false
        current = next
        const href = safeWebHref(next.attrs.href)
        let host = href
        try { host = href ? new URL(href).hostname : '' } catch { /* ignore */ }
        const favicon = String(next.attrs.favicon || '')
        if (/^(?:https?:\/\/|data:image\/)/i.test(favicon)) {
          const img = makeControl('img', 'wf-bookmark-favicon')
          img.src = favicon
          img.alt = ''
          img.onerror = () => { badge.textContent = '🔗' }
          badge.replaceChildren(img)
        } else {
          badge.textContent = '🔗'
        }
        titleLink.href = href || '#'
        titleLink.textContent = String(next.attrs.title || host || href || '网页书签')
        desc.textContent = String(next.attrs.description || '')
        desc.hidden = !desc.textContent
        domainLine.textContent = host || href
        refreshBtn.hidden = removeBtn.hidden = !editor.isEditable
        if (isEditorTone(next.attrs.bg)) dom.dataset.blockBg = next.attrs.bg
        else delete dom.dataset.blockBg
        return true
      }

      update(node)
      return createNodeViewSpec(dom, null, update)
    }
  },
})

/* ---------- 10. Block Chrome & List Marker Sync ---------- */
const BG_ENABLED_BLOCK_TYPES = [
  'paragraph',
  'heading',
  'blockquote',
  'callout',
  'toggle',
  'codeBlock',
  'bulletList',
  'orderedList',
  'taskList',
  'table',
  'columns',
  'fileCard',
  'bookmark',
]

const CELL_ALIGNMENTS = new Set(['left', 'center', 'right', 'justify'])

export function listItemMarkerAttrs(node: ProseMirrorNode): Record<string, string> | null {
  if (!node || node.type.name !== 'listItem') return null
  const first = node.firstChild
  if (!first || !first.isTextblock || first.content.size === 0) return null

  let hasVisibleText = false
  let commonColorKey: string | null = null
  let commonColor: { tone?: string; color?: string } | null = null
  let allBold = true

  for (let i = 0; i < first.childCount; i += 1) {
    const child = first.child(i)
    if (!child.isText || !child.text || !/\S/.test(child.text)) continue
    hasVisibleText = true

    const styleMark = child.marks.find((mark) => mark.type.name === 'textStyle')
    const tone = styleMark?.attrs?.tone
    const rawColor = typeof styleMark?.attrs?.color === 'string' ? styleMark.attrs.color.trim() : ''
    let key = ''
    let value: { tone?: string; color?: string } | null = null
    if (isEditorTone(tone)) {
      key = `tone:${tone}`
      value = { tone }
    } else if (rawColor) {
      key = `color:${rawColor.toLowerCase()}`
      value = { color: rawColor }
    }

    if (commonColorKey === null) {
      commonColorKey = key
      commonColor = value
    } else if (key !== commonColorKey) {
      commonColorKey = ''
      commonColor = null
    }

    if (!child.marks.some((mark) => mark.type.name === 'bold')) allBold = false
  }

  if (!hasVisibleText) return null
  const attrs: Record<string, string> = {}
  if (commonColor?.tone) attrs['data-marker-tone'] = commonColor.tone
  else if (commonColor?.color) {
    attrs['data-marker-color'] = 'true'
    attrs.style = `--wf-marker-color: ${commonColor.color}`
  }
  if (allBold) attrs['data-marker-bold'] = 'true'
  return Object.keys(attrs).length ? attrs : null
}

const blockChromeKey = new PluginKey<DecorationSet>('workFollowBlockChrome')

function collectBlockChromeInRange(doc: ProseMirrorNode, from: number, to: number): Decoration[] {
  const decorations: Decoration[] = []
  doc.nodesBetween(from, to, (node, pos) => {
    if (isEditorTone(node.attrs.bg)) {
      decorations.push(Decoration.node(pos, pos + node.nodeSize, { 'data-block-bg': node.attrs.bg }))
    }
    if (node.type.name === 'listItem') {
      const marker = listItemMarkerAttrs(node)
      if (marker) decorations.push(Decoration.node(pos, pos + node.nodeSize, marker))
    }
  })
  return decorations
}

function computeBlockChrome(doc: ProseMirrorNode): DecorationSet {
  return DecorationSet.create(doc, collectBlockChromeInRange(doc, 0, doc.content.size))
}

export const WorkFollowBlockChrome = Extension.create({
  name: 'workFollowBlockChrome',

  addGlobalAttributes() {
    return [
      {
        types: BG_ENABLED_BLOCK_TYPES,
        attributes: {
          bg: {
            default: null,
            parseHTML: (el: HTMLElement) => (isEditorTone(el.dataset.blockBg) ? el.dataset.blockBg : null),
            renderHTML: (attrs: Record<string, unknown>) =>
              isEditorTone(attrs.bg) ? { 'data-block-bg': attrs.bg } : {},
          },
        },
      },
      {
        types: ['tableCell', 'tableHeader'],
        attributes: {
          align: {
            default: null,
            parseHTML: (el: HTMLElement) => {
              const raw = (el.dataset.align || el.style.textAlign || '').trim().toLowerCase()
              return CELL_ALIGNMENTS.has(raw) ? raw : null
            },
            renderHTML: (attrs: Record<string, unknown>) =>
              typeof attrs.align === 'string' && CELL_ALIGNMENTS.has(attrs.align)
                ? { 'data-align': attrs.align, style: `text-align: ${attrs.align}` }
                : {},
          },
          backgroundColor: {
            default: null,
            parseHTML: (el: HTMLElement) => (isEditorTone(el.dataset.cellBg) ? el.dataset.cellBg : null),
            renderHTML: (attrs: Record<string, unknown>) =>
              isEditorTone(attrs.backgroundColor) ? { 'data-cell-bg': attrs.backgroundColor } : {},
          },
        },
      },
    ]
  },

  addProseMirrorPlugins() {
    return [
      new Plugin<DecorationSet>({
        key: blockChromeKey,
        state: {
          init: (_, state) => computeBlockChrome(state.doc),
          apply: (tr, old) => {
            if (!tr.docChanged) return old
            const range = changedDocRange(tr)
            if (!range) return old
            const mapped = old.map(tr.mapping, tr.doc)
            const stale = mapped
              .find(range.from, range.to)
              .filter((d) => d.from >= range.from && d.to <= range.to)
            const pruned = stale.length ? mapped.remove(stale) : mapped
            const fresh = range.to > range.from ? collectBlockChromeInRange(tr.doc, range.from, range.to) : []
            return fresh.length ? pruned.add(tr.doc, fresh) : pruned
          },
        },
        props: {
          decorations: (state) => blockChromeKey.getState(state) ?? DecorationSet.empty,
        },
      }),
    ]
  },
})
