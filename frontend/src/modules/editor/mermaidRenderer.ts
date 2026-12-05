type MermaidModule = typeof import('mermaid')['default']

let mermaidPromise: Promise<MermaidModule> | null = null
let initializedTheme: 'default' | 'dark' | null = null
let renderSequence = 0

async function loadMermaid(theme: 'default' | 'dark'): Promise<MermaidModule> {
  if (!mermaidPromise) {
    mermaidPromise = import('mermaid').then((mod) => mod.default)
  }
  const mermaid = await mermaidPromise
  if (initializedTheme !== theme) {
    mermaid.initialize({
      startOnLoad: false,
      securityLevel: 'strict',
      theme,
      fontFamily: 'Inter, "Noto Sans SC", "PingFang SC", sans-serif',
    })
    initializedTheme = theme
  }
  return mermaid
}

export interface MermaidRenderResult {
  svg: string
  error: string | null
}

export async function renderMermaidDiagram(source: string, darkMode: boolean): Promise<MermaidRenderResult> {
  const trimmed = source.trim()
  if (!trimmed) return { svg: '', error: null }
  const theme = darkMode ? 'dark' : 'default'
  try {
    const mermaid = await loadMermaid(theme)
    const id = `wf-mermaid-${++renderSequence}-${Date.now()}`
    const { svg } = await mermaid.render(id, trimmed)
    return { svg, error: null }
  } catch (cause) {
    const message = cause instanceof Error ? cause.message : 'Mermaid 语法有误'
    return { svg: '', error: message.split('\n')[0] || 'Mermaid 语法有误' }
  }
}
