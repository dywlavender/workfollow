export type EditorToneId =
  | 'gray'
  | 'brown'
  | 'orange'
  | 'amber'
  | 'green'
  | 'teal'
  | 'blue'
  | 'indigo'
  | 'purple'
  | 'pink'
  | 'red'

export interface EditorToneSpec {
  id: EditorToneId
  title: string
  ink: string
  fill: string
}

export const EDITOR_TONES: Record<EditorToneId, EditorToneSpec> = {
  gray: { id: 'gray', title: '岩灰', ink: '#5c6470', fill: '#e6e9ee' },
  brown: { id: 'brown', title: '暖棕', ink: '#8a5636', fill: '#efe2d6' },
  orange: { id: 'orange', title: '琥珀橙', ink: '#b8561e', fill: '#f8e2d2' },
  amber: { id: 'amber', title: '姜黄', ink: '#956528', fill: '#f4e8bd' },
  green: { id: 'green', title: '苔绿', ink: '#28714c', fill: '#d5eadc' },
  teal: { id: 'teal', title: '青碧', ink: '#1d7074', fill: '#d2ecec' },
  blue: { id: 'blue', title: '钴蓝', ink: '#2d6ba9', fill: '#dbe9f8' },
  indigo: { id: 'indigo', title: '靛蓝', ink: '#4952ad', fill: '#dfe3fa' },
  purple: { id: 'purple', title: '丁香紫', ink: '#754caa', fill: '#e9def6' },
  pink: { id: 'pink', title: '莓粉', ink: '#ad3c75', fill: '#f7dceb' },
  red: { id: 'red', title: '绯红', ink: '#b34050', fill: '#f4dce3' },
}

export const EDITOR_TONE_LIST: EditorToneSpec[] = Object.values(EDITOR_TONES)

export function isEditorTone(value: unknown): value is EditorToneId {
  return typeof value === 'string' && Object.prototype.hasOwnProperty.call(EDITOR_TONES, value)
}

const neutralNames = [
  ['白色', '雾白', '银灰', '浅灰', '中灰', '烟灰'],
  ['黑色', '石灰', '深灰', '炭灰', '墨灰', '近黑'],
]
const shadeNames = ['', '极浅', '浅', '柔', '浓', '深']
const hueNames = ['蓝色', '青色', '绿色', '红色', '橙色', '黄色', '紫色', '粉色']

// 6 rows x 10 columns = 60 colors, matching workfollow-macos-native palette.
export const EDITOR_PALETTE_ROWS: readonly (readonly string[])[] = [
  ['#ffffff', '#000000', '#0b7bff', '#00b8c4', '#00a95c', '#ff3b30', '#ff8a00', '#f5b800', '#7e4dd1', '#f04e86'],
  ['#f5f5f5', '#6e6e6e', '#dce9ff', '#d5f3f5', '#d9f3e3', '#ffddd9', '#ffe7cc', '#fff3cc', '#eadcff', '#ffdce8'],
  ['#dcdcdc', '#5a5a5a', '#a9c7ff', '#9fe3e8', '#a6e3c6', '#ffb3ac', '#ffc894', '#ffe58a', '#c9a9ff', '#ffb3cc'],
  ['#c2c2c2', '#464646', '#6ea4ff', '#55c8d2', '#5bc98f', '#ff7a6e', '#ffa94d', '#ffd54d', '#a374f0', '#ff7fa8'],
  ['#a6a6a6', '#333333', '#2f7bff', '#00a9b8', '#009250', '#e42d23', '#e27800', '#d49f00', '#6c3eb8', '#d43e73'],
  ['#8a8a8a', '#242424', '#0b4fd1', '#007a87', '#007a43', '#c81e16', '#c46600', '#b38600', '#5a2e9e', '#b82e5f'],
]

export interface PaletteSwatch {
  hex: string
  name: string
}

export const EDITOR_PALETTE_SWATCHES: PaletteSwatch[] = EDITOR_PALETTE_ROWS.flatMap((row, rowIndex) =>
  row.map((hex, colIndex) => ({
    hex,
    name: colIndex < 2 ? neutralNames[colIndex][rowIndex] : `${shadeNames[rowIndex]}${hueNames[colIndex - 2]}`,
  })),
)

export const DEFAULT_HIGHLIGHT_HEX = '#ffe98a'

export function normalizeHex(value: unknown): string | null {
  if (typeof value !== 'string') return null
  const trimmed = value.trim().toLowerCase()
  if (/^#[0-9a-f]{6}$/.test(trimmed)) return trimmed
  if (/^#[0-9a-f]{3}$/.test(trimmed)) {
    return `#${trimmed[1]}${trimmed[1]}${trimmed[2]}${trimmed[2]}${trimmed[3]}${trimmed[3]}`
  }
  const rgb = trimmed.match(/^rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)/)
  if (!rgb) return null
  const hex = [rgb[1], rgb[2], rgb[3]]
    .map((n) => Math.max(0, Math.min(255, Number(n))).toString(16).padStart(2, '0'))
    .join('')
  return `#${hex}`
}

export function isLightHex(value: unknown): boolean {
  const hex = normalizeHex(value)
  if (!hex) return false
  const r = Number.parseInt(hex.slice(1, 3), 16)
  const g = Number.parseInt(hex.slice(3, 5), 16)
  const b = Number.parseInt(hex.slice(5, 7), 16)
  return (0.299 * r + 0.587 * g + 0.114 * b) > 165
}

export type ColorAxis = 'ink' | 'highlight'

export interface ColorChoice {
  tone?: EditorToneId | null
  hex?: string | null
}

export interface RecentColorEntry {
  axis: ColorAxis
  tone?: EditorToneId
  hex?: string
}

const RECENT_COLORS_STORAGE_KEY = 'workfollow.editor.recent-colors.v1'

function cleanRecentEntry(item: unknown): RecentColorEntry | null {
  if (!item || typeof item !== 'object') return null
  const record = item as Record<string, unknown>
  if (record.axis !== 'ink' && record.axis !== 'highlight') return null
  if (isEditorTone(record.tone)) return { axis: record.axis, tone: record.tone }
  const hex = normalizeHex(record.hex)
  if (hex) return { axis: record.axis, hex }
  return null
}

function sameRecentEntry(a: RecentColorEntry, b: RecentColorEntry): boolean {
  return a.axis === b.axis && (a.tone ? a.tone === b.tone : a.hex === b.hex)
}

export function loadRecentColors(): RecentColorEntry[] {
  try {
    const raw = localStorage.getItem(RECENT_COLORS_STORAGE_KEY)
    if (!raw) return []
    const parsed = JSON.parse(raw)
    if (!Array.isArray(parsed)) return []
    return parsed.map(cleanRecentEntry).filter((entry): entry is RecentColorEntry => entry !== null).slice(0, 8)
  } catch {
    return []
  }
}

export function rememberRecentColor(axis: ColorAxis, choice: ColorChoice): RecentColorEntry[] {
  const entry = cleanRecentEntry({ axis, tone: choice.tone, hex: choice.hex })
  const current = loadRecentColors()
  if (!entry) return current
  const next = [entry, ...current.filter((item) => !sameRecentEntry(item, entry))].slice(0, 8)
  try {
    localStorage.setItem(RECENT_COLORS_STORAGE_KEY, JSON.stringify(next))
  } catch {
    // Ignore storage quota errors.
  }
  return next
}

export function latestRecentColor(axis: ColorAxis): RecentColorEntry | null {
  return loadRecentColors().find((item) => item.axis === axis) ?? null
}

export function toneDataAttribute(attrName: string) {
  const dataKey = attrName.replace(/-([a-z])/g, (_, char: string) => char.toUpperCase())
  return {
    default: null as EditorToneId | null,
    parseHTML: (element: HTMLElement) => {
      const val = element.dataset[dataKey]
      return isEditorTone(val) ? val : null
    },
    renderHTML: (attributes: Record<string, unknown>) => {
      const val = attributes.tone
      return isEditorTone(val) ? { [`data-${attrName}`]: val } : {}
    },
  }
}
