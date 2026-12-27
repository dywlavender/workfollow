export interface AnchorRect {
  left: number
  top: number
  bottom: number
  right?: number
  width?: number
  height?: number
}

/**
 * Position a fixed floating panel near an anchor rect without overflowing the viewport.
 */
export function placeFloatingPanel(
  panel: HTMLElement,
  anchor: AnchorRect,
  options: { preferAbove?: boolean; gap?: number; margin?: number; alignRight?: boolean } = {},
): void {
  const gap = options.gap ?? 6
  const margin = options.margin ?? 8
  panel.hidden = false
  panel.style.position = 'fixed'
  panel.style.left = '0px'
  panel.style.top = '0px'

  const width = panel.offsetWidth || 240
  const height = panel.offsetHeight || 160
  const vw = window.innerWidth
  const vh = window.innerHeight

  const anchorRight = anchor.right ?? (anchor.left + (anchor.width ?? 0))
  let left = options.alignRight ? anchorRight - width : anchor.left
  left = Math.max(margin, Math.min(left, vw - width - margin))

  const spaceBelow = vh - anchor.bottom - margin
  const spaceAbove = anchor.top - margin
  let top: number
  if (options.preferAbove) {
    top = spaceAbove >= height + gap || spaceAbove >= spaceBelow
      ? anchor.top - height - gap
      : anchor.bottom + gap
  } else {
    top = spaceBelow >= height + gap || spaceBelow >= spaceAbove
      ? anchor.bottom + gap
      : anchor.top - height - gap
  }
  top = Math.max(margin, Math.min(top, vh - height - margin))

  panel.style.left = `${Math.round(left)}px`
  panel.style.top = `${Math.round(top)}px`
}
