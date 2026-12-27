import type katexType from 'katex'

let loadedKatex: typeof katexType | null = null
let pendingLoad: Promise<typeof katexType> | null = null
const targetRenderSeq = new WeakMap<HTMLElement, number>()

export function getLoadedKatex(): typeof katexType | null {
  return loadedKatex
}

export async function loadKatex(): Promise<typeof katexType> {
  if (loadedKatex) return loadedKatex
  if (!pendingLoad) {
    const imports: Promise<unknown>[] = [import('katex')]
    if (typeof document !== 'undefined') imports.push(import('katex/dist/katex.min.css'))
    pendingLoad = Promise.all(imports).then(([mod]) => {
      loadedKatex = (mod as { default: typeof katexType }).default
      return loadedKatex
    })
  }
  return pendingLoad
}

export function renderKatexInto(
  latex: string,
  target: HTMLElement,
  displayMode: boolean,
): void {
  const seq = (targetRenderSeq.get(target) ?? 0) + 1
  targetRenderSeq.set(target, seq)
  const opts = {
    displayMode,
    trust: false,
    throwOnError: false,
    strict: 'ignore' as const,
  }
  if (loadedKatex) {
    loadedKatex.render(latex, target, opts)
    return
  }
  target.textContent = latex
  void loadKatex().then((k) => {
    if (!target.isConnected || targetRenderSeq.get(target) !== seq) return
    k.render(latex, target, opts)
  })
}
