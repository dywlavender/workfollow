import { slideHTML } from './markdown.js';
import { control } from './blocks.js';

let mermaidRuntime;

export function renderMermaid(source, dark) {
  mermaidRuntime ??= new Promise((resolve, reject) => {
    const script = document.createElement('script');
    script.src = 'note-mermaid.js';
    script.onload = () => resolve(window.renderNoteMermaid);
    script.onerror = () => { mermaidRuntime = undefined; script.remove(); reject(new Error('Mermaid 资源加载失败')); };
    document.head.append(script);
  });
  return mermaidRuntime.then(render => render(source, dark));
}

export function paintCarousel(container, source, initialIndex = 0) {
  const slides = source.split(/^\s*<!--\s*slide\s*-->\s*$/gim).map(slide => slide.trim()).filter(Boolean);
  let index = Math.min(initialIndex, Math.max(0, slides.length - 1));
  const nav = control('div', 'carousel-nav');
  const prev = control('button', 'icon', '上一页'), next = control('button', 'icon', '下一页');
  const counter = control('span');
  prev.textContent = '‹';
  next.textContent = '›';
  nav.append(prev, counter, next);
  const page = control('div', 'carousel-slide');
  container.replaceChildren(nav, page);
  const update = () => {
    counter.textContent = slides.length ? (index + 1) + ' / ' + slides.length : '0 / 0';
    prev.disabled = index === 0;
    next.disabled = index >= slides.length - 1;
    container.dataset.index = String(index);
    if (slides.length) page.innerHTML = slideHTML(slides[index]);
    else page.textContent = '在源码中填写幻灯片，用 <!-- slide --> 分页。';
  };
  prev.onclick = () => { if (index > 0) { index--; update(); } };
  next.onclick = () => { if (index < slides.length - 1) { index++; update(); } };
  update();
}

export function showLightbox(source) {
  document.querySelector('.lightbox')?.remove();
  const dialog = control('dialog', 'lightbox');
  const toolbar = control('div', 'lightbox-tools');
  const minus = control('button', 'icon', '缩小'), plus = control('button', 'icon', '放大');
  const reset = control('button', 'lightbox-scale', '还原缩放（100%）');
  const sep = control('span', 'lightbox-sep');
  const close = control('button', 'icon lightbox-close', '关闭（Esc）');
  minus.textContent = '−'; plus.textContent = '+'; close.textContent = '×';
  toolbar.append(minus, reset, plus, sep, close);
  const stage = control('div', 'lightbox-stage');
  const copy = source.cloneNode(true);
  stage.append(copy);
  dialog.append(stage, toolbar);
  document.body.append(dialog);
  let scale = 1, x = 0, y = 0, drag, moved = false;
  const paint = () => {
    copy.style.transform = 'translate(' + x + 'px,' + y + 'px) scale(' + scale + ')';
    reset.textContent = Math.round(scale * 100) + '%';
  };
  const zoom = factor => { scale = Math.max(.3, Math.min(6, scale * factor)); paint(); };
  minus.onclick = () => zoom(.8);
  plus.onclick = () => zoom(1.25);
  reset.onclick = () => { scale = 1; x = 0; y = 0; paint(); };
  close.onclick = () => dialog.close();
  dialog.addEventListener('close', () => dialog.remove(), { once: true });
  stage.addEventListener('wheel', event => { event.preventDefault(); zoom(event.deltaY < 0 ? 1.12 : .89); }, { passive: false });
  stage.addEventListener('pointerdown', event => {
    if (event.button !== 0) return;
    moved = false;
    drag = { x: event.clientX - x, y: event.clientY - y, startX: event.clientX, startY: event.clientY };
    stage.setPointerCapture(event.pointerId);
  });
  stage.addEventListener('pointermove', event => {
    if (!drag) return;
    if (Math.hypot(event.clientX - drag.startX, event.clientY - drag.startY) > 4) moved = true;
    x = event.clientX - drag.x; y = event.clientY - drag.y; paint();
  });
  stage.addEventListener('lostpointercapture', () => { drag = undefined; });
  stage.addEventListener('click', event => {
    if (!moved && event.target === stage) dialog.close();
  });
  copy.addEventListener('dblclick', () => {
    if (Math.abs(scale - 1) > 0.05) { scale = 1; x = 0; y = 0; }
    else { scale = 2; x = 0; y = 0; }
    paint();
  });
  copy.addEventListener('dragstart', event => event.preventDefault());
  paint();
  dialog.showModal();
}
