import type { Node as ProseMirrorNode } from '@tiptap/pm/model'
import { Plugin, PluginKey, type EditorState } from '@tiptap/pm/state'
import { Decoration, DecorationSet, type EditorView } from '@tiptap/pm/view'

import { revealSection } from './sectionFolding'

export interface FindMatch {
  from: number
  to: number
}

export interface FindPluginState {
  query: string
  exact: boolean
  index: number
  matches: FindMatch[]
  decorations: DecorationSet
}

export const findPluginKey = new PluginKey<FindPluginState>('workFollowFindReplace')

const emptyFindState: FindPluginState = {
  query: '',
  exact: false,
  index: -1,
  matches: [],
  decorations: DecorationSet.empty,
}

export function findMatchesInDoc(doc: ProseMirrorNode, query: string, exact: boolean): FindMatch[] {
  if (!query) return []
  const escaped = query.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
  const regex = new RegExp(escaped, exact ? 'g' : 'gi')
  const matches: FindMatch[] = []
  doc.descendants((node, pos) => {
    if (!node.isTextblock) return true
    const text = node.textBetween(0, node.content.size, '', '\ufffc')
    for (const hit of text.matchAll(regex)) {
      if (hit.index === undefined) continue
      const from = pos + 1 + hit.index
      matches.push({ from, to: from + hit[0].length })
    }
    return false
  })
  return matches
}

export const findReplacePlugin = new Plugin<FindPluginState>({
  key: findPluginKey,
  state: {
    init: () => emptyFindState,
    apply(tr, prev) {
      const change = tr.getMeta(findPluginKey) as Partial<FindPluginState> | undefined
      if (!change && (!tr.docChanged || !prev.query)) return prev
      const query = change?.query ?? prev.query
      const exact = change?.exact ?? prev.exact
      const requestedIndex = change?.index ?? prev.index
      if (!query) return emptyFindState
      const matches = query === prev.query && exact === prev.exact && !tr.docChanged
        ? prev.matches
        : findMatchesInDoc(tr.doc, query, exact)
      const index = matches.length ? Math.min(requestedIndex, matches.length - 1) : -1
      const decorations = DecorationSet.create(
        tr.doc,
        matches.map(({ from, to }, i) =>
          Decoration.inline(from, to, { class: i === index ? 'wf-find-hit is-current' : 'wf-find-hit' }),
        ),
      )
      return { query, exact, index, matches, decorations }
    },
  },
  props: {
    decorations(state) {
      return findPluginKey.getState(state)?.decorations ?? DecorationSet.empty
    },
  },
})

export function getFindState(state: EditorState): FindPluginState {
  return findPluginKey.getState(state) ?? emptyFindState
}

export function updateFindQuery(view: EditorView, query: string, exact: boolean, index = -1, revealPos?: number): FindPluginState {
  let tr = view.state.tr.setMeta(findPluginKey, { query, exact, index }).setMeta('addToHistory', false)
  if (revealPos !== undefined) tr = revealSection(tr, revealPos)
  view.dispatch(tr)
  return getFindState(view.state)
}

export function clearFindHighlights(view: EditorView): void {
  view.dispatch(view.state.tr.setMeta(findPluginKey, emptyFindState).setMeta('addToHistory', false))
}

export function revealAndScrollFindMatch(view: EditorView, direction: -1 | 1): FindPluginState {
  const current = getFindState(view.state)
  if (!current.matches.length) return current
  const total = current.matches.length
  const nextIndex = current.index < 0
    ? (direction === -1 ? total - 1 : 0)
    : (current.index + direction + total) % total
  const match = current.matches[nextIndex]
  const nextState = updateFindQuery(view, current.query, current.exact, nextIndex, match.from)
  try {
    const domNode = view.domAtPos(match.from).node
    let parent = (domNode.nodeType === 1 ? domNode : domNode.parentElement) as HTMLElement | null
    while (parent && parent !== view.dom) {
      if (parent.classList.contains('wf-toggle-body') && parent.dataset.collapsed === 'true') {
        parent.dataset.reveal = 'true'
      }
      parent = parent.parentElement
    }
  } catch {
    // Ignore detached DOM position errors.
  }
  view.dom.querySelector<HTMLElement>('.wf-find-hit.is-current')?.scrollIntoView({ block: 'center', behavior: 'smooth' })
  return nextState
}

export function performFindReplace(view: EditorView, replacement: string, replaceAll: boolean): FindPluginState {
  const current = getFindState(view.state)
  if (!view.editable || !current.matches.length) return current
  const targets = replaceAll
    ? [...current.matches].reverse()
    : current.matches.slice(Math.max(current.index, 0), Math.max(current.index, 0) + 1)
  if (!targets.length) return current
  const tr = view.state.tr
  for (const { from, to } of targets) {
    tr.insertText(replacement, from, to)
  }
  view.dispatch(tr.setMeta('uiEvent', 'replace'))
  return getFindState(view.state)
}
