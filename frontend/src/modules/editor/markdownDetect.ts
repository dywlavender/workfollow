/**
 * Zero-dependency Markdown structure heuristic used by paste handlers so the
 * heavy markdown-it + prosemirror-markdown codec only loads on actual Markdown
 * paste or source-mode editing.
 */
export function looksLikeMarkdown(text: string): boolean {
  if (!text || text.length < 2) return false
  if (/<(?:p|h[1-6]|div|table|span|mark|details|blockquote)\b[^>]*\bdata-(?:indent|align|note-columns|block-bg|callout|note-date|note-tag|ink-tone|highlight-tone)\s*=/.test(text)) {
    return true
  }
  return /^(?: {0,3}(?:#{1,6}\s|[-+*]\s|\d+[.)]\s|>\s?|`{3,}|~{3,}|\$\$|---\s*$|<details\b)|\s*\||\s*-\s*\[[ xX]\]\s)/m.test(text)
    || /(?:!?)\[[^\]\n]+\]\([^)\n]+\)|\*\*[^*\n]+\*\*|~~[^~\n]+~~|`[^`\n]+`|\$[^\s$\n][^$\n]*\$(?![\w$])/.test(text)
}
