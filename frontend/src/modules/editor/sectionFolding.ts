import type { Node as ProseMirrorNode } from '@tiptap/pm/model'
import { Plugin, PluginKey, TextSelection, type EditorState, type Selection, type Transaction } from '@tiptap/pm/state'
import { Decoration, DecorationSet, type EditorView } from '@tiptap/pm/view'

export interface DocumentSection {
  id: string
  level: number
  pos: number
  index: number
  from: number
  to: number
  count: number
}

interface SectionFoldingState {
  folded: Set<string>
  decorations: DecorationSet
}

const foldingKey = new PluginKey<SectionFoldingState>('workFollowSectionFolding')
const emptySet = new Set<string>()
const sectionCache = new WeakMap<ProseMirrorNode, Map<string, DocumentSection>>()

function sectionIdFor(node: ProseMirrorNode, index: number): string {
  const blockId = typeof node.attrs.blockId === 'string' && node.attrs.blockId ? node.attrs.blockId : ''
  return blockId || `heading-${index}-${node.attrs.level}`
}

export function documentSections(doc: ProseMirrorNode): Map<string, DocumentSection> {
  const cached = sectionCache.get(doc)
  if (cached) return cached
  const sections = new Map<string, DocumentSection>()
  const stack: DocumentSection[] = []
  doc.forEach((node, pos, index) => {
    if (node.type.name !== 'heading') return
    const level = Number(node.attrs.level) || 1
    while (stack.length && stack[stack.length - 1].level >= level) {
      const done = stack.pop()!
      done.to = pos
      done.count = index - done.index - 1
    }
    if (level <= 3) {
      const id = sectionIdFor(node, index)
      const section: DocumentSection = {
        id,
        level,
        pos,
        index,
        from: pos + node.nodeSize,
        to: doc.content.size,
        count: doc.childCount - index - 1,
      }
      sections.set(id, section)
      stack.push(section)
    }
  })
  sectionCache.set(doc, sections)
  return sections
}

const sectionContainsPos = (section: DocumentSection, pos: number) => pos >= section.from && pos < section.to
const sectionIncludesSelection = (section: DocumentSection, selection: Selection) =>
  sectionContainsPos(section, selection.anchor) || sectionContainsPos(section, selection.head)

export function revealSection(tr: Transaction, pos: number): Transaction {
  return tr.setMeta(foldingKey, { reveal: pos })
}

export function toggleSection(state: EditorState, id: string): Transaction | null {
  const section = documentSections(state.doc).get(id)
  if (!section?.count) return null
  const currentFolded = foldingKey.getState(state)?.folded ?? emptySet
  const nextFolded = !currentFolded.has(id)
  const tr = state.tr.setMeta(foldingKey, { id, folded: nextFolded }).setMeta('addToHistory', false)
  if (nextFolded && sectionIncludesSelection(section, state.selection)) {
    tr.setSelection(TextSelection.create(tr.doc, section.pos + 1))
  }
  return tr
}

function buildFoldControls(view: EditorView, section: DocumentSection, folded: boolean, isBusy: () => boolean): HTMLElement {
  const controls = document.createElement('span')
  controls.className = 'wf-section-fold-controls'
  controls.contentEditable = 'false'
  controls.dataset.folded = String(folded)
  const label = folded ? '展开章节' : '折叠章节'

  const makeBtn = (className: string, text: string) => {
    const button = document.createElement('button')
    button.type = 'button'
    button.className = className
    button.title = label
    button.setAttribute('aria-label', label)
    button.setAttribute('aria-expanded', String(!folded))
    button.textContent = text
    button.onmousedown = (e) => e.preventDefault()
    button.onclick = () => {
      if (isBusy() || view.composing) return
      const tr = toggleSection(view.state, section.id)
      if (tr) view.dispatch(tr)
    }
    controls.append(button)
    return button
  }

  makeBtn('wf-section-fold-toggle', '▸')
  if (folded) makeBtn('wf-section-fold-summary', `已折叠 ${section.count} 块`)
  return controls
}

function buildFoldingDecorations(
  doc: ProseMirrorNode,
  sections: Map<string, DocumentSection>,
  folded: Set<string>,
  isBusy: () => boolean,
): DecorationSet {
  const items: Decoration[] = []
  let hiddenUntil = 0
  doc.forEach((node, pos, index) => {
    if (pos < hiddenUntil) {
      items.push(Decoration.node(pos, pos + node.nodeSize, { class: 'wf-section-hidden' }))
      return
    }
    if (node.type.name !== 'heading') return
    const id = sectionIdFor(node, index)
    const section = sections.get(id)
    if (!section?.count) return
    const collapsed = folded.has(id)
    if (collapsed) hiddenUntil = section.to
    items.push(
      Decoration.widget(
        section.from - 1,
        (view) => buildFoldControls(view, section, collapsed, isBusy),
        {
          key: `fold:${id}:${collapsed}:${section.count}`,
          side: 1,
          stopEvent: () => true,
          ignoreSelection: true,
        },
      ),
    )
  })
  return DecorationSet.create(doc, items)
}

export function createSectionFoldingPlugin(isBusy: () => boolean = () => false): Plugin<SectionFoldingState> {
  return new Plugin<SectionFoldingState>({
    key: foldingKey,
    state: {
      init: (_, state) => ({
        folded: emptySet,
        decorations: buildFoldingDecorations(state.doc, documentSections(state.doc), emptySet, isBusy),
      }),
      apply(tr, prev) {
        const change = tr.getMeta(foldingKey) as { id?: string; folded?: boolean; reveal?: number } | undefined
        if (!change && !tr.docChanged && (!tr.selectionSet || !prev.folded.size)) return prev
        const sections = documentSections(tr.doc)
        const folded = new Set(prev.folded)
        if (change?.id) {
          if (change.folded) folded.add(change.id)
          else folded.delete(change.id)
        }
        for (const id of [...folded]) {
          const section = sections.get(id)
          if (
            !section?.count
            || (tr.selectionSet && sectionIncludesSelection(section, tr.selection))
            || (change?.reveal !== undefined && sectionContainsPos(section, change.reveal))
          ) {
            folded.delete(id)
          }
        }
        if (!tr.docChanged && !change?.id && folded.size === prev.folded.size) return prev
        return {
          folded,
          decorations: buildFoldingDecorations(tr.doc, sections, folded, isBusy),
        }
      },
    },
    props: {
      decorations: (state) => foldingKey.getState(state)?.decorations ?? DecorationSet.empty,
    },
  })
}

/* ---------- Paragraph Focus Mode Plugin ---------- */
interface ParagraphFocusState {
  enabled: boolean
  from?: number
  decorations: DecorationSet
}

const focusKey = new PluginKey<ParagraphFocusState>('workFollowParagraphFocus')
const inactiveFocus: ParagraphFocusState = { enabled: false, decorations: DecorationSet.empty }

export function setParagraphFocusMode(view: EditorView, enabled: boolean): void {
  const current = focusKey.getState(view.state)
  if (enabled !== current?.enabled) {
    view.dispatch(view.state.tr.setMeta(focusKey, enabled).setMeta('addToHistory', false))
  }
}

export const paragraphFocusPlugin = new Plugin<ParagraphFocusState>({
  key: focusKey,
  state: {
    init: () => inactiveFocus,
    apply(tr, prev) {
      const meta = tr.getMeta(focusKey) as boolean | undefined
      const enabled = meta ?? prev.enabled
      if (!enabled) return inactiveFocus
      const head = tr.selection.$head
      if (!head.depth) return { enabled, decorations: DecorationSet.empty }
      const from = head.before(1)
      const to = head.after(1)
      if (prev.enabled && from === prev.from && !tr.docChanged) return prev
      return {
        enabled,
        from,
        decorations: DecorationSet.create(tr.doc, [
          Decoration.node(from, to, { class: 'is-focused-block' }),
        ]),
      }
    },
  },
  props: {
    decorations: (state) => focusKey.getState(state)?.decorations ?? DecorationSet.empty,
  },
})
