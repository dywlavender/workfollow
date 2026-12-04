import DOMPurify from 'dompurify';
import mermaid from 'mermaid';
import 'katex/dist/katex.min.css';
import './style.css';
import { escapeHtml } from './highlighter.js';
import { CHECK_ICON, DOMPURIFY_CONFIG, FILE_ICON, renderRawMarkdown, slugify } from './pipeline.js';

const channel = window.webkit?.messageHandlers?.markdownViewer;

export function renderMarkdownToHtml(markdown) {
  return DOMPurify.sanitize(renderRawMarkdown(markdown), DOMPURIFY_CONFIG);
}

// --- Browser Runtime Controller ---
if (typeof document !== 'undefined' && document.getElementById('viewer-content')) {
  const scrollEl = document.getElementById('viewer-scroll');
  const contentEl = document.getElementById('viewer-content');
  const tocEl = document.getElementById('viewer-toc');
  const tocListEl = document.getElementById('viewer-toc-list');
  const tocToggleEl = document.getElementById('viewer-toc-toggle');
  const tocCloseEl = document.getElementById('viewer-toc-close');
  const lightboxEl = document.getElementById('viewer-lightbox');
  const lightboxTitleEl = document.getElementById('viewer-lightbox-title');
  const lightboxViewportEl = document.getElementById('viewer-lightbox-viewport');
  const lightboxCanvasEl = document.getElementById('viewer-lightbox-canvas');
  const lightboxZoomLabel = document.getElementById('lightbox-zoom-label');
  const toastEl = document.getElementById('viewer-toast');

  let currentTheme = document.documentElement.dataset.theme === 'dark' ? 'dark' : 'light';
  let currentDocumentId = null;
  let currentMarkdown = '';
  let renderSeq = 0;
  let mermaidRunId = 0;
  let tocManuallySet = null; // null = auto, true/false = user override
  let headingObserver = null;
  let toastTimer = null;

  // Cache rendered Mermaid SVGs keyed by `${theme}::${source}` so split-mode typing never flickers diagrams.
  const mermaidSvgCache = new Map();
  const MAX_MERMAID_CACHE = 80;

  // Lightbox zoom/pan state
  const lbState = { scale: 1, tx: 0, ty: 0, dragging: false, startX: 0, startY: 0 };

  function configureMermaid(theme) {
    const dark = theme === 'dark';
    mermaid.initialize({
      startOnLoad: false,
      securityLevel: 'strict',
      theme: 'base',
      fontFamily: '-apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Helvetica Neue", sans-serif',
      flowchart: { useMaxWidth: true, htmlLabels: true, curve: 'basis', padding: 14 },
      sequence: { useMaxWidth: true, actorMargin: 48, messageMargin: 36, boxMargin: 10, noteMargin: 12 },
      themeVariables: dark
        ? {
            darkMode: true,
            background: '#161b22',
            primaryColor: '#1f2937',
            primaryTextColor: '#e6edf3',
            primaryBorderColor: '#475569',
            lineColor: '#94a3b8',
            secondaryColor: '#1e2430',
            tertiaryColor: '#252d3a',
            actorBkg: '#1e293b',
            actorBorder: '#475569',
            actorTextColor: '#f1f5f9',
            actorLineColor: '#64748b',
            signalColor: '#cbd5e1',
            signalTextColor: '#e2e8f0',
            noteBkgColor: '#262e3d',
            noteBorderColor: '#475569',
            noteTextColor: '#e2e8f0',
            labelBoxBkgColor: '#1e293b',
            labelBoxBorderColor: '#475569',
            labelTextColor: '#e2e8f0',
            loopTextColor: '#cbd5e1',
            fontSize: '13.5px',
          }
        : {
            darkMode: false,
            background: '#ffffff',
            primaryColor: '#f8fafc',
            primaryTextColor: '#0f172a',
            primaryBorderColor: '#cbd5e1',
            lineColor: '#64748b',
            secondaryColor: '#f1f5f9',
            tertiaryColor: '#f8fafc',
            actorBkg: '#f8fafc',
            actorBorder: '#cbd5e1',
            actorTextColor: '#0f172a',
            actorLineColor: '#94a3b8',
            signalColor: '#334155',
            signalTextColor: '#1e293b',
            noteBkgColor: '#fefce8',
            noteBorderColor: '#fde047',
            noteTextColor: '#422006',
            labelBoxBkgColor: '#f1f5f9',
            labelBoxBorderColor: '#cbd5e1',
            labelTextColor: '#334155',
            loopTextColor: '#334155',
            fontSize: '13.5px',
          },
    });
  }

  configureMermaid(currentTheme);

  function showToast(message) {
    if (!toastEl) return;
    toastEl.textContent = message;
    toastEl.hidden = false;
    toastEl.classList.add('is-visible');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      toastEl.classList.remove('is-visible');
      setTimeout(() => { toastEl.hidden = true; }, 180);
    }, 1500);
  }

  async function copyText(text, triggerButton) {
    let copied = false;
    try {
      if (navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText(text);
        copied = true;
      }
    } catch {
      copied = false;
    }
    // Always notify Swift host as well so NSPasteboard stays reliable in WKWebView.
    channel?.postMessage({ event: 'copy', text });
    if (!copied) {
      try {
        const area = document.createElement('textarea');
        area.value = text;
        area.style.position = 'fixed';
        area.style.opacity = '0';
        document.body.appendChild(area);
        area.select();
        document.execCommand('copy');
        area.remove();
      } catch {
        // Swift host handles clipboard.
      }
    }
    if (triggerButton) {
      const original = triggerButton.innerHTML;
      triggerButton.classList.add('is-copied');
      triggerButton.innerHTML = `${CHECK_ICON}<span>已复制</span>`;
      setTimeout(() => {
        triggerButton.classList.remove('is-copied');
        triggerButton.innerHTML = original;
      }, 1400);
    }
    showToast('已复制到剪贴板');
  }

  function decorateFileLinks(container) {
    for (const link of container.querySelectorAll('a.md-file-link')) {
      if (link.querySelector('.md-file-icon')) continue;
      const href = link.getAttribute('data-file-url') || link.getAttribute('href') || '';
      const lineMatch = href.match(/#L(\d+)(?:-L?(\d+))?$/i);
      const badge = lineMatch
        ? `<span class="md-file-line">L${lineMatch[1]}${lineMatch[2] ? `-${lineMatch[2]}` : ''}</span>`
        : '';
      link.innerHTML = `${FILE_ICON}<span class="md-file-name">${link.innerHTML}</span>${badge}`;
    }
  }

  function buildOutline(container) {
    if (headingObserver) {
      headingObserver.disconnect();
      headingObserver = null;
    }
    const seen = new Map();
    const headings = [];
    const nodes = container.querySelectorAll('h1, h2, h3, h4');
    for (const node of nodes) {
      if (node.closest('.md-carousel-slide')) continue;
      const text = node.textContent.trim();
      if (!text) continue;
      const id = slugify(text, seen);
      node.id = id;
      const level = Number(node.tagName.slice(1));
      headings.push({ id, level, text });
    }

    tocListEl.innerHTML = '';
    if (headings.length < 2) {
      tocEl.hidden = true;
      tocToggleEl.hidden = true;
      return headings;
    }

    const minLevel = Math.min(...headings.map(h => h.level));
    const fragment = document.createDocumentFragment();
    for (const h of headings) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = `viewer-toc-item level-${Math.min(h.level - minLevel, 3)}`;
      btn.dataset.targetId = h.id;
      btn.textContent = h.text;
      btn.title = h.text;
      fragment.appendChild(btn);
    }
    tocListEl.appendChild(fragment);

    const shouldShow = tocManuallySet !== null ? tocManuallySet : (window.innerWidth >= 1040);
    tocEl.hidden = !shouldShow;
    tocToggleEl.hidden = shouldShow;

    headingObserver = new IntersectionObserver(entries => {
      const visible = entries
        .filter(e => e.isIntersecting)
        .sort((a, b) => a.boundingClientRect.top - b.boundingClientRect.top);
      if (!visible.length) return;
      const activeId = visible[0].target.id;
      for (const item of tocListEl.querySelectorAll('.viewer-toc-item')) {
        item.classList.toggle('is-active', item.dataset.targetId === activeId);
      }
    }, { root: scrollEl, rootMargin: '0px 0px -72% 0px', threshold: 0.1 });

    for (const node of nodes) {
      if (node.id) headingObserver.observe(node);
    }
    return headings;
  }

  async function renderMermaidBlocks(container, seq) {
    const cards = [...container.querySelectorAll('.md-mermaid-card')];
    if (!cards.length) return 0;

    configureMermaid(currentTheme);
    let renderedCount = 0;

    for (const card of cards) {
      if (seq !== renderSeq) return renderedCount;
      const stage = card.querySelector('[data-mermaid-stage]');
      const encoded = card.getAttribute('data-mermaid-source') || '';
      const source = decodeURIComponent(encoded).trim();
      if (!stage || !source) continue;

      const cacheKey = `${currentTheme}::${source}`;
      if (mermaidSvgCache.has(cacheKey)) {
        stage.innerHTML = mermaidSvgCache.get(cacheKey);
        stage.dataset.rendered = 'true';
        renderedCount += 1;
        continue;
      }

      try {
        const id = `wf-mermaid-${++mermaidRunId}`;
        const { svg } = await mermaid.render(id, source);
        if (seq !== renderSeq) return renderedCount;
        // Sanitize SVG while keeping Mermaid markers/styles intact.
        const cleanSvg = DOMPurify.sanitize(svg, {
          USE_PROFILES: { svg: true, svgFilters: true, html: true },
          ADD_TAGS: ['foreignObject', 'style'],
          ADD_ATTR: ['dominant-baseline', 'text-anchor', 'marker-end', 'marker-start', 'transform', 'xmlns'],
        });
        if (mermaidSvgCache.size >= MAX_MERMAID_CACHE) {
          const oldestKey = mermaidSvgCache.keys().next().value;
          mermaidSvgCache.delete(oldestKey);
        }
        mermaidSvgCache.set(cacheKey, cleanSvg);
        stage.innerHTML = cleanSvg;
        stage.dataset.rendered = 'true';
        renderedCount += 1;
      } catch (err) {
        // Remove any orphaned Mermaid error nodes appended to body.
        document.querySelectorAll('[id^="dwf-mermaid-"], [id^="wf-mermaid-"]').forEach(el => {
          if (!container.contains(el)) el.remove();
        });
        const message = err?.message || 'Mermaid 语法解析失败';
        stage.innerHTML = `
          <div class="md-mermaid-error">
            <div class="md-mermaid-error-title">图表渲染失败：${escapeHtml(message)}</div>
            <pre class="md-mermaid-error-src"><code>${escapeHtml(source)}</code></pre>
          </div>`;
        stage.dataset.rendered = 'error';
      }
    }
    return renderedCount;
  }

  function updateCarousel(carousel, nextIndex) {
    const total = Number(carousel.dataset.carouselTotal || 0);
    if (total <= 0) return;
    const clamped = Math.max(0, Math.min(total - 1, nextIndex));
    carousel.dataset.carouselIndex = String(clamped);

    const slides = carousel.querySelectorAll(':scope > .md-carousel-track > .md-carousel-slide');
    slides.forEach((slide, idx) => {
      const active = idx === clamped;
      slide.hidden = !active;
      if (active) slide.setAttribute('data-active', 'true');
      else slide.removeAttribute('data-active');
    });

    const counter = carousel.querySelector(':scope > .md-carousel-header .md-carousel-counter');
    if (counter) counter.textContent = `${clamped + 1} / ${total}`;

    const prev = carousel.querySelector(':scope > .md-carousel-header [data-carousel-action="prev"]');
    const next = carousel.querySelector(':scope > .md-carousel-header [data-carousel-action="next"]');
    if (prev) prev.disabled = clamped === 0;
    if (next) next.disabled = clamped >= total - 1;

    carousel.querySelectorAll(':scope > .md-carousel-dots .md-carousel-dot').forEach((dot, idx) => {
      dot.classList.toggle('is-active', idx === clamped);
    });
  }

  // --- Lightbox ---
  function applyLightboxTransform() {
    lightboxCanvasEl.style.transform = `translate(${lbState.tx}px, ${lbState.ty}px) scale(${lbState.scale})`;
    lightboxZoomLabel.textContent = `${Math.round(lbState.scale * 100)}%`;
  }

  function openLightbox({ title, element }) {
    lightboxTitleEl.textContent = title || '预览';
    lightboxCanvasEl.innerHTML = '';
    lightboxCanvasEl.appendChild(element);
    lbState.scale = 1;
    lbState.tx = 0;
    lbState.ty = 0;
    applyLightboxTransform();
    lightboxEl.hidden = false;
    document.body.classList.add('has-lightbox');
  }

  function closeLightbox() {
    lightboxEl.hidden = true;
    lightboxCanvasEl.innerHTML = '';
    document.body.classList.remove('has-lightbox');
  }

  function setLightboxScale(next) {
    lbState.scale = Math.max(0.25, Math.min(5, next));
    applyLightboxTransform();
  }

  document.getElementById('lightbox-zoom-in')?.addEventListener('click', () => setLightboxScale(lbState.scale * 1.25));
  document.getElementById('lightbox-zoom-out')?.addEventListener('click', () => setLightboxScale(lbState.scale / 1.25));
  document.getElementById('lightbox-zoom-reset')?.addEventListener('click', () => {
    lbState.scale = 1; lbState.tx = 0; lbState.ty = 0; applyLightboxTransform();
  });
  document.getElementById('lightbox-close')?.addEventListener('click', closeLightbox);

  lightboxViewportEl?.addEventListener('click', event => {
    if (event.target === lightboxViewportEl) closeLightbox();
  });
  lightboxViewportEl?.addEventListener('wheel', event => {
    event.preventDefault();
    const factor = event.deltaY < 0 ? 1.12 : 0.89;
    setLightboxScale(lbState.scale * factor);
  }, { passive: false });
  lightboxViewportEl?.addEventListener('pointerdown', event => {
    if (event.button !== 0 || event.target === lightboxViewportEl) return;
    lbState.dragging = true;
    lbState.startX = event.clientX - lbState.tx;
    lbState.startY = event.clientY - lbState.ty;
    lightboxViewportEl.classList.add('is-dragging');
    lightboxViewportEl.setPointerCapture(event.pointerId);
  });
  lightboxViewportEl?.addEventListener('pointermove', event => {
    if (!lbState.dragging) return;
    lbState.tx = event.clientX - lbState.startX;
    lbState.ty = event.clientY - lbState.startY;
    applyLightboxTransform();
  });
  lightboxViewportEl?.addEventListener('pointerup', () => {
    lbState.dragging = false;
    lightboxViewportEl.classList.remove('is-dragging');
  });

  // --- TOC Controls ---
  tocToggleEl?.addEventListener('click', () => {
    tocManuallySet = true;
    tocEl.hidden = false;
    tocToggleEl.hidden = true;
  });
  tocCloseEl?.addEventListener('click', () => {
    tocManuallySet = false;
    tocEl.hidden = true;
    tocToggleEl.hidden = false;
  });
  tocListEl?.addEventListener('click', event => {
    const btn = event.target.closest('.viewer-toc-item');
    if (!btn) return;
    const target = document.getElementById(btn.dataset.targetId);
    target?.scrollIntoView({ behavior: 'smooth', block: 'start' });
  });

  // --- Delegated Interactions inside Markdown Body ---
  contentEl.addEventListener('click', event => {
    // 1. Copy code / copy mermaid source
    const copyBtn = event.target.closest('[data-action="copy-code"], [data-action="copy-source"]');
    if (copyBtn) {
      const encoded = copyBtn.getAttribute('data-copy-source') || '';
      copyText(decodeURIComponent(encoded), copyBtn);
      return;
    }

    // 2. Zoom Mermaid diagram
    const zoomMermaidBtn = event.target.closest('[data-action="zoom-mermaid"]');
    if (zoomMermaidBtn) {
      const card = zoomMermaidBtn.closest('.md-mermaid-card');
      const svg = card?.querySelector('[data-mermaid-stage] svg');
      if (svg) {
        const clone = svg.cloneNode(true);
        clone.classList.add('viewer-lightbox-svg');
        openLightbox({ title: 'Mermaid 图表预览', element: clone });
      }
      return;
    }

    // Click directly on rendered Mermaid SVG to zoom
    const mermaidSvg = event.target.closest('.md-mermaid-stage svg');
    if (mermaidSvg) {
      const clone = mermaidSvg.cloneNode(true);
      clone.classList.add('viewer-lightbox-svg');
      openLightbox({ title: 'Mermaid 图表预览', element: clone });
      return;
    }

    // 3. Click on image to open lightbox
    const img = event.target.closest('img');
    if (img && !event.target.closest('a')) {
      const clone = document.createElement('img');
      clone.src = img.currentSrc || img.src;
      clone.alt = img.alt || '';
      clone.className = 'viewer-lightbox-img';
      openLightbox({ title: img.alt || '图片预览', element: clone });
      return;
    }

    // 4. Carousel controls
    const carouselAction = event.target.closest('[data-carousel-action]');
    if (carouselAction) {
      const carousel = carouselAction.closest('.md-carousel');
      const cur = Number(carousel?.dataset.carouselIndex || 0);
      const delta = carouselAction.dataset.carouselAction === 'next' ? 1 : -1;
      if (carousel) updateCarousel(carousel, cur + delta);
      return;
    }
    const carouselDot = event.target.closest('[data-carousel-dot]');
    if (carouselDot) {
      const carousel = carouselDot.closest('.md-carousel');
      const target = Number(carouselDot.dataset.carouselDot || 0);
      if (carousel) updateCarousel(carousel, target);
      return;
    }

    // 5. Links
    const anchor = event.target.closest('a[href]');
    if (anchor) {
      const href = anchor.getAttribute('href') || '';
      if (href.startsWith('#')) {
        event.preventDefault();
        const id = decodeURIComponent(href.slice(1));
        document.getElementById(id)?.scrollIntoView({ behavior: 'smooth', block: 'start' });
        return;
      }
      if (href.toLowerCase().startsWith('file://')) {
        event.preventDefault();
        const lineMatch = href.match(/#L(\d+)(?:-L?(\d+))?$/i);
        const rawWithoutHash = href.replace(/#.*$/, '');
        let filePath = rawWithoutHash.replace(/^file:\/\//i, '');
        try { filePath = decodeURIComponent(filePath); } catch { /* keep raw */ }
        channel?.postMessage({
          event: 'openFile',
          url: href,
          path: filePath,
          startLine: lineMatch ? Number(lineMatch[1]) : null,
          endLine: lineMatch && lineMatch[2] ? Number(lineMatch[2]) : null,
        });
        return;
      }
      if (/^(https?|mailto):/i.test(href)) {
        event.preventDefault();
        channel?.postMessage({ event: 'openExternal', url: href });
      }
    }
  });

  contentEl.addEventListener('keydown', event => {
    const carousel = event.target.closest('.md-carousel');
    if (!carousel) return;
    if (event.key === 'ArrowLeft') {
      event.preventDefault();
      updateCarousel(carousel, Number(carousel.dataset.carouselIndex || 0) - 1);
    } else if (event.key === 'ArrowRight') {
      event.preventDefault();
      updateCarousel(carousel, Number(carousel.dataset.carouselIndex || 0) + 1);
    }
  });

  document.addEventListener('keydown', event => {
    if (event.key === 'Escape' && !lightboxEl.hidden) {
      event.preventDefault();
      closeLightbox();
    }
  });

  window.markdownViewer = {
    async render(markdown, options = {}) {
      const seq = ++renderSeq;
      const docId = options.documentId ?? null;
      const isSameDocument = docId !== null && docId === currentDocumentId;
      const savedScrollTop = isSameDocument ? scrollEl.scrollTop : 0;

      if (typeof options.dark === 'boolean') {
        currentTheme = options.dark ? 'dark' : 'light';
        document.documentElement.dataset.theme = currentTheme;
      }
      if (typeof options.showOutline === 'boolean') {
        tocManuallySet = options.showOutline;
      }

      currentDocumentId = docId;
      currentMarkdown = String(markdown || '');

      if (!currentMarkdown.trim()) {
        contentEl.innerHTML = `<div class="md-empty">暂无可预览的 Markdown 内容</div>`;
        tocEl.hidden = true;
        tocToggleEl.hidden = true;
        return {
          revision: seq,
          headings: [],
          mermaidCount: 0,
          codeBlockCount: 0,
          alertCount: 0,
          carouselCount: 0,
        };
      }

      contentEl.innerHTML = renderMarkdownToHtml(currentMarkdown);
      decorateFileLinks(contentEl);
      const headings = buildOutline(contentEl);
      const mermaidCount = await renderMermaidBlocks(contentEl, seq);
      if (seq !== renderSeq) return null;

      scrollEl.scrollTop = isSameDocument ? savedScrollTop : 0;

      return {
        revision: seq,
        headings,
        mermaidCount,
        codeBlockCount: contentEl.querySelectorAll('.md-code-card').length,
        alertCount: contentEl.querySelectorAll('.markdown-alert').length,
        carouselCount: contentEl.querySelectorAll('.md-carousel').length,
      };
    },

    async setTheme(dark) {
      const next = dark ? 'dark' : 'light';
      if (next === currentTheme) return;
      currentTheme = next;
      document.documentElement.dataset.theme = currentTheme;
      const seq = ++renderSeq;
      await renderMermaidBlocks(contentEl, seq);
    },

    toggleOutline(visible) {
      if (tocListEl.children.length === 0) return false;
      const next = typeof visible === 'boolean' ? visible : tocEl.hidden;
      tocManuallySet = next;
      tocEl.hidden = !next;
      tocToggleEl.hidden = next;
      return next;
    },

    scrollToHeading(id) {
      document.getElementById(id)?.scrollIntoView({ behavior: 'smooth', block: 'start' });
    },

    getState() {
      return {
        theme: currentTheme,
        documentId: currentDocumentId,
        revision: renderSeq,
        outlineVisible: !tocEl.hidden,
        lightboxOpen: !lightboxEl.hidden,
      };
    },
  };

  channel?.postMessage({ event: 'ready' });
}
