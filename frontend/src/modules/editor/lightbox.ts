/**
 * Fullscreen interactive lightbox for editor images and Mermaid SVG diagrams.
 * Supports wheel zoom (30%-600%), drag pan, double-click 2x toggle, and Esc close.
 */
export function showEditorLightbox(source: HTMLElement | SVGElement): void {
  document.querySelector('.wf-editor-lightbox')?.remove()
  const dialog = document.createElement('dialog')
  dialog.className = 'wf-editor-lightbox'
  dialog.setAttribute('aria-label', '媒体放大预览')

  const toolbar = document.createElement('div')
  toolbar.className = 'wf-lightbox-tools'

  const minus = document.createElement('button')
  minus.type = 'button'
  minus.className = 'wf-lightbox-btn'
  minus.title = '缩小'
  minus.setAttribute('aria-label', '缩小')
  minus.textContent = '−'

  const reset = document.createElement('button')
  reset.type = 'button'
  reset.className = 'wf-lightbox-scale'
  reset.title = '还原缩放 (100%)'
  reset.setAttribute('aria-label', '还原缩放')

  const plus = document.createElement('button')
  plus.type = 'button'
  plus.className = 'wf-lightbox-btn'
  plus.title = '放大'
  plus.setAttribute('aria-label', '放大')
  plus.textContent = '+'

  const sep = document.createElement('span')
  sep.className = 'wf-lightbox-sep'

  const close = document.createElement('button')
  close.type = 'button'
  close.className = 'wf-lightbox-btn wf-lightbox-close'
  close.title = '关闭 (Esc)'
  close.setAttribute('aria-label', '关闭')
  close.textContent = '×'

  toolbar.append(minus, reset, plus, sep, close)

  const stage = document.createElement('div')
  stage.className = 'wf-lightbox-stage'
  const clone = source.cloneNode(true) as HTMLElement | SVGElement
  clone.removeAttribute('style')
  stage.append(clone)
  dialog.append(stage, toolbar)
  document.body.append(dialog)

  let scale = 1
  let x = 0
  let y = 0
  let drag: { x: number; y: number; startX: number; startY: number } | undefined
  let moved = false

  const paint = () => {
    clone.style.transform = `translate(${x}px, ${y}px) scale(${scale})`
    reset.textContent = `${Math.round(scale * 100)}%`
  }

  const zoom = (factor: number) => {
    scale = Math.max(0.3, Math.min(6, scale * factor))
    paint()
  }

  minus.onclick = () => zoom(0.8)
  plus.onclick = () => zoom(1.25)
  reset.onclick = () => {
    scale = 1
    x = 0
    y = 0
    paint()
  }
  close.onclick = () => dialog.close()
  dialog.addEventListener('close', () => dialog.remove(), { once: true })

  stage.addEventListener('wheel', (event) => {
    event.preventDefault()
    zoom(event.deltaY < 0 ? 1.12 : 0.89)
  }, { passive: false })

  stage.addEventListener('pointerdown', (event) => {
    if (event.button !== 0) return
    moved = false
    drag = { x: event.clientX - x, y: event.clientY - y, startX: event.clientX, startY: event.clientY }
    stage.setPointerCapture(event.pointerId)
  })

  stage.addEventListener('pointermove', (event) => {
    if (!drag) return
    if (Math.hypot(event.clientX - drag.startX, event.clientY - drag.startY) > 4) moved = true
    x = event.clientX - drag.x
    y = event.clientY - drag.y
    paint()
  })

  stage.addEventListener('lostpointercapture', () => {
    drag = undefined
  })

  stage.addEventListener('click', (event) => {
    if (!moved && event.target === stage) dialog.close()
  })

  clone.addEventListener('dblclick', () => {
    if (Math.abs(scale - 1) > 0.05) {
      scale = 1
      x = 0
      y = 0
    } else {
      scale = 2
      x = 0
      y = 0
    }
    paint()
  })

  clone.addEventListener('dragstart', (event) => event.preventDefault())

  paint()
  if (typeof dialog.showModal === 'function') dialog.showModal()
  else dialog.setAttribute('open', 'true')
}
