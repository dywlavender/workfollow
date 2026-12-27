import type { Node as ProseMirrorNode } from '@tiptap/pm/model'
import { Plugin, PluginKey } from '@tiptap/pm/state'
import { Decoration, DecorationSet, type EditorView } from '@tiptap/pm/view'
import hljs from 'highlight.js/lib/core'

import { changedDocRange } from './editing'

type LanguageFn = Parameters<typeof hljs.registerLanguage>[1]

const LANGUAGE_LOADERS: Record<string, () => Promise<{ default: LanguageFn }>> = {
  bash: () => import('highlight.js/lib/languages/bash'),
  c: () => import('highlight.js/lib/languages/c'),
  cpp: () => import('highlight.js/lib/languages/cpp'),
  css: () => import('highlight.js/lib/languages/css'),
  diff: () => import('highlight.js/lib/languages/diff'),
  dockerfile: () => import('highlight.js/lib/languages/dockerfile'),
  go: () => import('highlight.js/lib/languages/go'),
  graphql: () => import('highlight.js/lib/languages/graphql'),
  ini: () => import('highlight.js/lib/languages/ini'),
  java: () => import('highlight.js/lib/languages/java'),
  javascript: () => import('highlight.js/lib/languages/javascript'),
  json: () => import('highlight.js/lib/languages/json'),
  kotlin: () => import('highlight.js/lib/languages/kotlin'),
  lua: () => import('highlight.js/lib/languages/lua'),
  makefile: () => import('highlight.js/lib/languages/makefile'),
  markdown: () => import('highlight.js/lib/languages/markdown'),
  objectivec: () => import('highlight.js/lib/languages/objectivec'),
  php: () => import('highlight.js/lib/languages/php'),
  python: () => import('highlight.js/lib/languages/python'),
  ruby: () => import('highlight.js/lib/languages/ruby'),
  rust: () => import('highlight.js/lib/languages/rust'),
  scss: () => import('highlight.js/lib/languages/scss'),
  sql: () => import('highlight.js/lib/languages/sql'),
  swift: () => import('highlight.js/lib/languages/swift'),
  typescript: () => import('highlight.js/lib/languages/typescript'),
  xml: () => import('highlight.js/lib/languages/xml'),
  yaml: () => import('highlight.js/lib/languages/yaml'),
}

const loadingLanguages = new Map<string, Promise<boolean>>()

function resolveHljsLang(raw: unknown): { normalized: string; hljsLang: string } {
  const normalized = normalizeCodeLang(raw)
  const hljsLang = HLJS_LANG_MAP[normalized] ?? normalized
  return { normalized, hljsLang }
}

export async function ensureCodeLanguage(raw: unknown): Promise<boolean> {
  const { normalized, hljsLang } = resolveHljsLang(raw)
  if (!hljsLang || PREVIEW_CODE_LANGUAGES.has(normalized)) return false
  if (hljs.getLanguage(hljsLang)) return true
  const loader = LANGUAGE_LOADERS[hljsLang]
  if (!loader) return false
  let pending = loadingLanguages.get(hljsLang)
  if (!pending) {
    pending = loader()
      .then((mod) => {
        if (!hljs.getLanguage(hljsLang)) hljs.registerLanguage(hljsLang, mod.default)
        return true
      })
      .catch(() => false)
      .finally(() => {
        loadingLanguages.delete(hljsLang)
      })
    loadingLanguages.set(hljsLang, pending)
  }
  return pending
}

export interface CodeLanguageOption {
  value: string
  label: string
  keywords: string
}

const LANGUAGE_LABELS: Record<string, string> = {
  '': '纯文本',
  typescript: 'TypeScript',
  javascript: 'JavaScript',
  python: 'Python',
  sql: 'SQL',
  bash: 'Shell',
  json: 'JSON',
  yaml: 'YAML',
  html: 'HTML',
  css: 'CSS',
  scss: 'SCSS',
  xml: 'XML',
  java: 'Java',
  go: 'Go',
  rust: 'Rust',
  swift: 'Swift',
  kotlin: 'Kotlin',
  c: 'C',
  cpp: 'C++',
  php: 'PHP',
  ruby: 'Ruby',
  lua: 'Lua',
  objectivec: 'Objective-C',
  graphql: 'GraphQL',
  dockerfile: 'Dockerfile',
  makefile: 'Makefile',
  ini: 'INI / TOML',
  diff: 'Diff',
  markdown: 'Markdown',
  mermaid: 'Mermaid 图表',
  carousel: 'Carousel 轮播',
}

const LANGUAGE_SEARCH_KEYWORDS: Record<string, string> = {
  '': 'text plaintext wenben chunwenben 纯文本',
  typescript: 'ts tsx',
  javascript: 'js jsx node mjs cjs',
  python: 'py python3',
  sql: 'mysql postgres sqlite oracle shujuku 数据库',
  bash: 'sh shell zsh terminal zhongduan 终端 脚本',
  json: 'jsonc shuju 数据',
  yaml: 'yml peizhi 配置',
  html: 'vue svelte htm 网页',
  css: 'style yangshi 样式',
  scss: 'sass less',
  xml: 'svg plist',
  java: 'jvm spring',
  go: 'golang',
  rust: 'rs cargo',
  swift: 'ios macos pingguo 苹果',
  kotlin: 'kt android',
  c: 'clang h',
  cpp: 'c++ cc cxx hpp',
  php: 'laravel',
  ruby: 'rb rails',
  lua: 'openresty',
  objectivec: 'objc obj-c oc',
  graphql: 'gql',
  dockerfile: 'docker container 容器',
  makefile: 'make',
  ini: 'toml env conf cfg',
  diff: 'patch git',
  markdown: 'md 文档',
  mermaid: 'diagram flowchart sequence gantt liuchengtu 流程图 时序图 图表',
  carousel: 'slides ppt huandengpian 幻灯片 轮播',
}

const COMMON_LANGUAGES = ['typescript', 'javascript', 'python', 'sql', 'bash', 'json', 'mermaid', 'carousel']

export const CODE_LANGUAGE_OPTIONS: CodeLanguageOption[] = Array.from(
  new Set([...COMMON_LANGUAGES, ...Object.keys(LANGUAGE_LABELS)]),
).map((value) => ({
  value,
  label: LANGUAGE_LABELS[value] ?? value,
  keywords: LANGUAGE_SEARCH_KEYWORDS[value] ?? '',
}))

const LANG_ALIASES: Record<string, string> = {
  sh: 'bash',
  shell: 'bash',
  zsh: 'bash',
  shellscript: 'bash',
  js: 'javascript',
  jsx: 'javascript',
  mjs: 'javascript',
  cjs: 'javascript',
  ts: 'typescript',
  tsx: 'typescript',
  mts: 'typescript',
  cts: 'typescript',
  py: 'python',
  rb: 'ruby',
  rs: 'rust',
  kt: 'kotlin',
  yml: 'yaml',
  md: 'markdown',
  objc: 'objectivec',
  'obj-c': 'objectivec',
  'objective-c': 'objectivec',
  'c++': 'cpp',
  cc: 'cpp',
  cxx: 'cpp',
  h: 'c',
  hpp: 'cpp',
  docker: 'dockerfile',
  make: 'makefile',
  gql: 'graphql',
  svg: 'xml',
  plist: 'xml',
  vue: 'html',
  svelte: 'html',
  toml: 'ini',
  jsonc: 'json',
  text: '',
  plaintext: '',
}

const HLJS_LANG_MAP: Record<string, string> = {
  html: 'xml',
}

export const PREVIEW_CODE_LANGUAGES = new Set(['mermaid', 'carousel'])

export function normalizeCodeLang(raw: unknown): string {
  const token = String(raw ?? '').trim().split(/\s+/)[0].toLowerCase()
  if (!token) return ''
  return Object.prototype.hasOwnProperty.call(LANG_ALIASES, token) ? LANG_ALIASES[token] : token
}

export function formatCodeLangLabel(raw: unknown): string {
  const normalized = normalizeCodeLang(raw)
  if (!normalized) return '纯文本'
  return LANGUAGE_LABELS[normalized] ?? String(raw ?? '').trim().split(/\s+/)[0]
}

export function escapeHtml(str: string): string {
  return String(str)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

function mapHljsClass(rawClass: string): string {
  const classes = rawClass.split(/\s+/).filter(Boolean)
  for (const cls of classes) {
    if (cls.startsWith('hljs-keyword') || cls === 'hljs-selector-tag' || cls === 'hljs-template-tag') return 'wf-hl-keyword'
    if (cls.startsWith('hljs-string') || cls === 'hljs-regexp' || cls === 'hljs-template-variable') return 'wf-hl-string'
    if (cls.startsWith('hljs-number')) return 'wf-hl-number'
    if (cls.startsWith('hljs-comment') || cls === 'hljs-doctag' || cls === 'hljs-quote') return 'wf-hl-comment'
    if (cls.startsWith('hljs-title') || cls === 'hljs-section' || cls === 'hljs-selector-class' || cls === 'hljs-selector-id') return 'wf-hl-title'
    if (cls.startsWith('hljs-attr') || cls === 'hljs-attribute' || cls === 'hljs-name' || cls === 'hljs-property') return 'wf-hl-attr'
    if (cls.startsWith('hljs-built_in') || cls === 'hljs-type' || cls === 'hljs-variable') return 'wf-hl-built-in'
    if (cls.startsWith('hljs-meta')) return 'wf-hl-meta'
    if (cls.startsWith('hljs-literal')) return 'wf-hl-literal'
    if (cls.startsWith('hljs-symbol') || cls === 'hljs-bullet' || cls === 'hljs-link') return 'wf-hl-symbol'
    if (cls === 'hljs-addition') return 'wf-hl-addition'
    if (cls === 'hljs-deletion') return 'wf-hl-deletion'
  }
  return ''
}

interface HighlightRange {
  from: number
  to: number
  className: string
}

const cachedRanges = new WeakMap<ProseMirrorNode, HighlightRange[]>()

function extractRangesFromHtml(html: string): HighlightRange[] {
  if (typeof document === 'undefined') return []
  const template = document.createElement('template')
  template.innerHTML = html
  const ranges: HighlightRange[] = []
  let offset = 0

  const walk = (node: Node, inheritedClass: string) => {
    if (node.nodeType === 3) {
      const length = (node.textContent ?? '').length
      if (length > 0 && inheritedClass) {
        ranges.push({ from: offset, to: offset + length, className: inheritedClass })
      }
      offset += length
      return
    }
    if (node.nodeType === 1) {
      const el = node as HTMLElement
      const mapped = mapHljsClass(el.className) || inheritedClass
      el.childNodes.forEach((child) => walk(child, mapped))
    }
  }

  template.content.childNodes.forEach((child) => walk(child, ''))
  return ranges
}

export function highlightCodeToHtml(source: string, language?: string | null): string {
  const { normalized, hljsLang } = resolveHljsLang(language)
  if (!hljsLang || PREVIEW_CODE_LANGUAGES.has(normalized) || !hljs.getLanguage(hljsLang)) {
    return escapeHtml(source)
  }
  try {
    const html = hljs.highlight(source, { language: hljsLang, ignoreIllegals: true }).value
    return html.replace(/class="([^"]+)"/g, (_, cls: string) => {
      const mapped = mapHljsClass(cls)
      return mapped ? `class="${mapped}"` : ''
    })
  } catch {
    return escapeHtml(source)
  }
}

export async function highlightCodeToHtmlAsync(source: string, language?: string | null): Promise<string> {
  await ensureCodeLanguage(language)
  return highlightCodeToHtml(source, language)
}

function getHighlightRanges(node: ProseMirrorNode, missingLangs?: Set<string>): HighlightRange[] {
  const cached = cachedRanges.get(node)
  if (cached) return cached
  const { normalized, hljsLang } = resolveHljsLang(node.attrs.language)
  if (!hljsLang || PREVIEW_CODE_LANGUAGES.has(normalized) || !node.textContent) {
    return []
  }
  if (!hljs.getLanguage(hljsLang)) {
    if (LANGUAGE_LOADERS[hljsLang]) missingLangs?.add(hljsLang)
    return []
  }
  let ranges: HighlightRange[] = []
  try {
    const html = hljs.highlight(node.textContent, { language: hljsLang, ignoreIllegals: true }).value
    ranges = extractRangesFromHtml(html)
  } catch {
    ranges = []
  }
  cachedRanges.set(node, ranges)
  return ranges
}

export const codeHighlightPluginKey = new PluginKey<DecorationSet>('workFollowCodeHighlight')

function collectCodeDecorationsInRange(
  doc: ProseMirrorNode,
  from: number,
  to: number,
  missingLangs?: Set<string>,
): Decoration[] {
  const decorations: Decoration[] = []
  doc.nodesBetween(from, to, (node, pos) => {
    if (node.type.name !== 'codeBlock') return true
    if (node.attrs.lineNumbers) {
      let linePos = pos + 1
      const lines = node.textContent.split('\n')
      lines.forEach((line, index) => {
        const number = index + 1
        decorations.push(
          Decoration.widget(
            linePos,
            () => {
              const marker = document.createElement('span')
              marker.className = 'wf-code-line-number'
              marker.dataset.number = String(number)
              marker.setAttribute('aria-hidden', 'true')
              return marker
            },
            { side: -1, key: `ln-${pos}-${number}` },
          ),
        )
        linePos += line.length + 1
      })
    }
    for (const range of getHighlightRanges(node, missingLangs)) {
      decorations.push(
        Decoration.inline(pos + 1 + range.from, pos + 1 + range.to, { class: range.className }),
      )
    }
    return false
  })
  return decorations
}

function buildCodeDecorations(doc: ProseMirrorNode, missingLangs?: Set<string>): DecorationSet {
  return DecorationSet.create(doc, collectCodeDecorationsInRange(doc, 0, doc.content.size, missingLangs))
}

export function createCodeHighlightPlugin(isComposing: () => boolean = () => false): Plugin<DecorationSet> {
  let editorView: EditorView | null = null
  let pendingRefreshOnAttach = false
  const requestedLangs = new Set<string>()

  const scheduleMissingLanguages = (missing: Set<string>) => {
    for (const lang of missing) {
      if (requestedLangs.has(lang) || hljs.getLanguage(lang)) continue
      requestedLangs.add(lang)
      void ensureCodeLanguage(lang).then((loaded) => {
        requestedLangs.delete(lang)
        if (!loaded) return
        if (editorView && !editorView.isDestroyed) {
          editorView.dispatch(
            editorView.state.tr.setMeta(codeHighlightPluginKey, true).setMeta('addToHistory', false),
          )
        } else {
          pendingRefreshOnAttach = true
        }
      })
    }
  }

  return new Plugin<DecorationSet>({
    key: codeHighlightPluginKey,
    view(view) {
      editorView = view
      if (pendingRefreshOnAttach) {
        pendingRefreshOnAttach = false
        queueMicrotask(() => {
          if (editorView && !editorView.isDestroyed) {
            editorView.dispatch(
              editorView.state.tr.setMeta(codeHighlightPluginKey, true).setMeta('addToHistory', false),
            )
          }
        })
      }
      return {
        destroy() {
          if (editorView === view) editorView = null
        },
      }
    },
    state: {
      init: (_, state) => {
        const missing = new Set<string>()
        const set = buildCodeDecorations(state.doc, missing)
        if (missing.size) scheduleMissingLanguages(missing)
        return set
      },
      apply(tr, old) {
        if (tr.getMeta(codeHighlightPluginKey)) {
          const missing = new Set<string>()
          const set = buildCodeDecorations(tr.doc, missing)
          if (missing.size) scheduleMissingLanguages(missing)
          return set
        }
        if (!tr.docChanged) return old
        const mapped = old.map(tr.mapping, tr.doc)
        if (isComposing()) return mapped
        const range = changedDocRange(tr)
        if (!range) return mapped
        const stale = mapped
          .find(range.from, range.to)
          .filter((d) => d.from >= range.from && d.to <= range.to)
        const missing = new Set<string>()
        const fresh = range.to > range.from
          ? collectCodeDecorationsInRange(tr.doc, range.from, range.to, missing)
          : []
        if (missing.size) scheduleMissingLanguages(missing)
        if (!stale.length && !fresh.length) return mapped
        const pruned = stale.length ? mapped.remove(stale) : mapped
        return fresh.length ? pruned.add(tr.doc, fresh) : pruned
      },
    },
    props: {
      decorations(state) {
        return codeHighlightPluginKey.getState(state) ?? DecorationSet.empty
      },
    },
  })
}
