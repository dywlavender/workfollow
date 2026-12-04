import MarkdownIt from 'markdown-it';
import markdownItGitHubAlerts from 'markdown-it-github-alerts';
import markdownItTaskLists from 'markdown-it-task-lists';
import { mathPlugin } from './math-plugin.js';
import { carouselPlugin } from './carousel-plugin.js';
import { escapeHtml, formatLangLabel, highlightCode, normalizeLang } from './highlighter.js';

export const ALLOWED_URI_REGEXP = /^(?:(?:https?|mailto|file|blob|data):|#|\/)/i;

export const COPY_ICON = `<svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"><rect x="5" y="5" width="8.5" height="8.5" rx="1.6"/><path d="M11 5V3.6A1.6 1.6 0 0 0 9.4 2H3.6A1.6 1.6 0 0 0 2 3.6v5.8A1.6 1.6 0 0 0 3.6 11H5"/></svg>`;
export const CHECK_ICON = `<svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="M3.2 8.4 6.5 11.7 13 4.8"/></svg>`;
export const EXPAND_ICON = `<svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"><path d="M10 2.5h3.5V6M6 13.5H2.5V10M13.5 2.5 9.2 6.8M2.5 13.5l4.3-4.3"/></svg>`;
export const FILE_ICON = `<svg class="md-file-icon" viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"><path d="M4 2.5h5.2L12.5 5.8V13a.8.8 0 0 1-.8.8H4a.8.8 0 0 1-.8-.8V3.3a.8.8 0 0 1 .8-.8Z"/><path d="M9 2.5V6h3.5"/></svg>`;

export function slugify(text, seen) {
  const base = String(text || '')
    .trim()
    .toLowerCase()
    .replace(/[\s]+/g, '-')
    .replace(/[^\p{L}\p{N}_-]/gu, '')
    .replace(/-+/g, '-')
    .replace(/^-|-$/g, '') || 'section';
  const count = seen.get(base) || 0;
  seen.set(base, count + 1);
  return count === 0 ? base : `${base}-${count}`;
}

export function createMarkdownParser() {
  const md = new MarkdownIt({
    html: true,
    linkify: true,
    breaks: false,
    typographer: false,
  });

  // Allow safe local file:// links in addition to markdown-it's default safe schemes.
  const defaultValidateLink = md.validateLink.bind(md);
  md.validateLink = url => {
    const trimmed = String(url || '').trim();
    if (/^file:\/\/\//i.test(trimmed)) return true;
    return defaultValidateLink(url);
  };

  md.use(markdownItGitHubAlerts);
  md.use(markdownItTaskLists, { enabled: false, label: true, labelAfter: true });
  md.use(mathPlugin);
  md.use(carouselPlugin);

  md.renderer.rules.fence = (tokens, idx) => {
    const token = tokens[idx];
    const info = token.info ? md.utils.unescapeAll(token.info).trim() : '';
    const lang = normalizeLang(info);
    const rawCode = token.content || '';
    const encodedSource = encodeURIComponent(rawCode);

    if (lang === 'mermaid') {
      return `
<div class="md-mermaid-card" data-mermaid-source="${encodedSource}">
  <div class="md-mermaid-toolbar">
    <span class="md-code-lang">Mermaid</span>
    <div class="md-mermaid-actions">
      <button type="button" class="md-card-btn" data-action="zoom-mermaid" title="放大查看">${EXPAND_ICON}<span>放大</span></button>
      <button type="button" class="md-card-btn" data-action="copy-source" data-copy-source="${encodedSource}" title="复制源码">${COPY_ICON}<span>复制源码</span></button>
    </div>
  </div>
  <div class="md-mermaid-stage" data-mermaid-stage>
    <div class="md-mermaid-loading">正在渲染图表…</div>
  </div>
</div>\n`;
    }

    const label = escapeHtml(formatLangLabel(info));
    const highlighted = highlightCode(rawCode, info);
    return `
<div class="md-code-card">
  <div class="md-code-header">
    <span class="md-code-lang">${label}</span>
    <button type="button" class="md-card-btn" data-action="copy-code" data-copy-source="${encodedSource}" title="复制代码">${COPY_ICON}<span>复制</span></button>
  </div>
  <div class="md-code-body">${highlighted}</div>
</div>\n`;
  };

  const defaultTableOpen = md.renderer.rules.table_open || ((tokens, idx, options, _env, self) => self.renderToken(tokens, idx, options));
  const defaultTableClose = md.renderer.rules.table_close || ((tokens, idx, options, _env, self) => self.renderToken(tokens, idx, options));
  md.renderer.rules.table_open = (tokens, idx, options, env, self) =>
    `<div class="md-table-wrap">${defaultTableOpen(tokens, idx, options, env, self)}`;
  md.renderer.rules.table_close = (tokens, idx, options, env, self) =>
    `${defaultTableClose(tokens, idx, options, env, self)}</div>`;

  const defaultLinkOpen = md.renderer.rules.link_open || ((tokens, idx, options, _env, self) => self.renderToken(tokens, idx, options));
  md.renderer.rules.link_open = (tokens, idx, options, env, self) => {
    const token = tokens[idx];
    const href = token.attrGet('href') || '';
    if (href.toLowerCase().startsWith('file://')) {
      token.attrJoin('class', 'md-file-link');
      token.attrSet('data-file-url', href);
    }
    return defaultLinkOpen(tokens, idx, options, env, self);
  };

  return md;
}

export const DOMPURIFY_CONFIG = {
  USE_PROFILES: { html: true, svg: true, svgFilters: true, mathMl: true },
  ALLOWED_URI_REGEXP,
  ADD_TAGS: [
    'details', 'summary', 'kbd', 'mark', 'input', 'button',
  ],
  ADD_ATTR: [
    'class', 'id', 'style', 'href', 'src', 'alt', 'title', 'type', 'checked', 'disabled',
    'target', 'rel', 'aria-label', 'aria-hidden', 'role', 'tabindex', 'hidden', 'open',
    'data-mermaid-source', 'data-mermaid-stage', 'data-copy-source', 'data-action',
    'data-file-url', 'data-carousel-total', 'data-carousel-index', 'data-carousel-action',
    'data-carousel-dot', 'data-slide-index', 'data-active',
  ],
};

const sharedParser = createMarkdownParser();

export function renderRawMarkdown(markdown) {
  return sharedParser.render(String(markdown || ''));
}
