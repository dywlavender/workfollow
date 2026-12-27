import DOMPurify from 'dompurify';
import katex from 'katex';
import { DOMSerializer } from '@tiptap/pm/model';
import { formatLangLabel, highlightCode } from '../../markdown-viewer/highlighter.js';
import { svgIcon as icon } from './icons.js';
import { tones } from './colors.js';
import { listItemMarkerAttrs } from './editing.js';
import { alertLabels, slideHTML } from './markdown.js';
import { renderMermaid } from './previews.js';
import './export.css';

const localAsset = 'workfollow-note-asset://file/';
const imageData = /^data:image\/(?:png|jpe?g|gif|webp|tiff|heic|heif|avif|bmp);base64,/i;
const links = /^(?:(?:https?|mailto|tel|workfollow|workfollow-note-asset):|[^a-z]|[a-z+.-]+(?:[^a-z+.:-]|$))/i;

function textElement(tag, text, className) {
  const element = document.createElement(tag);
  element.textContent = text;
  if (className) element.className = className;
  return element;
}

function assetData(assets, source) {
  if (!source?.startsWith(localAsset)) return '';
  let data = assets[source];
  if (!data) {
    try {
      const file = decodeURIComponent(source.slice(localAsset.length));
      data = assets[localAsset + file] || assets[localAsset + encodeURIComponent(file)];
    } catch { return ''; }
  }
  return typeof data === 'string' && data.startsWith('data:') ? data : '';
}

function embedImages(container, assets) {
  for (const image of container.querySelectorAll('img')) {
    const source = image.getAttribute('src') || '';
    const data = assetData(assets, source) || source;
    if (imageData.test(data)) {
      image.src = data;
      image.removeAttribute('srcset');
      image.removeAttribute('loading');
    } else {
      const link = /^https?:\/\//i.test(source);
      const placeholder = textElement(link ? 'a' : 'span', image.alt || '图片', 'export-image-reference');
      if (link) placeholder.href = source;
      image.replaceWith(placeholder);
    }
  }
}

function renderFileCards(container, assets) {
  for (const file of container.querySelectorAll('a[data-note-file]')) {
    const data = assetData(assets, file.getAttribute('href'));
    const name = file.textContent;
    const card = data ? file : textElement('span', '');
    if (data) {
      card.href = data;
      card.download = name;
    } else file.replaceWith(card);
    card.className = 'export-attachment';
    card.replaceChildren();
    card.insertAdjacentHTML('beforeend', icon('file'));
    card.append(textElement('span', name));
  }
  for (const bookmark of container.querySelectorAll('a[data-note-bookmark]')) {
    bookmark.className = 'export-attachment export-bookmark';
    if (bookmark.dataset.description) bookmark.append(textElement('small', bookmark.dataset.description));
  }
}

function renderCode(pre) {
  const language = pre.dataset.language;
  const source = pre.querySelector('code')?.textContent ?? pre.textContent;
  const card = document.createElement('div');
  card.className = 'export-code';
  if (language || pre.dataset.filename) {
    card.append(textElement('div', pre.dataset.filename || formatLangLabel(language), 'export-code-label'));
  }
  card.insertAdjacentHTML('beforeend', highlightCode(source, language));
  if (pre.dataset.wrap) card.dataset.wrap = pre.dataset.wrap;
  if (pre.dataset.lineNumbers) {
    card.dataset.lineNumbers = pre.dataset.lineNumbers;
    const code = card.querySelector('code');
    if (!code.querySelector('.line')) {
      code.replaceChildren(...code.textContent.split('\n').map(line => textElement('span', line, 'line')));
    }
  }
  pre.replaceWith(card);
}

async function renderPreviews(container, assets) {
  for (const pre of container.querySelectorAll('pre[data-language]')) {
    const source = pre.querySelector('code')?.textContent ?? pre.textContent;
    if (pre.dataset.language === 'mermaid' && source.trim()) {
      try {
        const svg = await renderMermaid(source, false);
        // Each graph keeps its own SVG namespace for marker names and style rules.
        const image = document.createElement('img');
        image.src = 'data:image/svg+xml;charset=utf-8,' + encodeURIComponent(svg);
        image.alt = 'Mermaid 图表';
        const figure = document.createElement('figure');
        figure.className = 'export-diagram';
        figure.append(image);
        pre.replaceWith(figure);
        continue;
      } catch {
        // An invalid diagram still exports its editable source.
      }
    } else if (pre.dataset.language === 'carousel' && source.trim()) {
      const carousel = document.createElement('section');
      carousel.className = 'export-carousel';
      for (const slide of source.split(/^\s*<!--\s*slide\s*-->\s*$/gim)) {
        if (!slide.trim()) continue;
        const page = document.createElement('section');
        page.className = 'carousel-slide';
        page.innerHTML = slideHTML(slide);
        embedImages(page, assets);
        carousel.append(page);
      }
      if (carousel.childElementCount) {
        pre.replaceWith(carousel);
        continue;
      }
    }
    renderCode(pre);
  }
}

export async function exportDocument(editor, assets = {}, includeFiles = false, cover = null) {
  const container = document.createElement('article');
  container.className = 'note-body note-export';
  container.append(DOMSerializer.fromSchema(editor.schema).serializeFragment(editor.state.doc.content));
  container.innerHTML = DOMPurify.sanitize(container.innerHTML, {
    USE_PROFILES: { html: true },
    ALLOWED_URI_REGEXP: links,
  });
  const exportedListItems = container.querySelectorAll('li:not([data-type="taskItem"])');
  let listItemIndex = 0;
  editor.state.doc.descendants(node => {
    if (node.type.name !== 'listItem') return;
    const target = exportedListItems[listItemIndex++];
    const marker = target && listItemMarkerAttrs(node, tones);
    if (!marker) return;
    for (const [key, value] of Object.entries(marker)) {
      if (key === 'style') {
        const existing = target.getAttribute('style');
        target.setAttribute('style', existing ? `${existing};${value}` : value);
      } else {
        target.setAttribute(key, value);
      }
    }
  });
  const title = container.querySelector('h1[data-note-title]');
  if (title && !title.textContent.trim()) title.textContent = '未命名笔记';
  for (const element of container.querySelectorAll('details')) element.open = true;
  for (const element of container.querySelectorAll('[data-legacy-asset]')) element.removeAttribute('data-legacy-asset');
  for (const checkbox of container.querySelectorAll('input[type="checkbox"]')) checkbox.disabled = true;
  for (const callout of container.querySelectorAll('[data-callout]')) {
    const kind = callout.dataset.callout;
    if (!Object.hasOwn(alertLabels, kind)) continue;
    const heading = textElement('div', '', 'export-callout-title');
    heading.innerHTML = icon(kind);
    heading.append(textElement('strong', callout.dataset.calloutTitle || alertLabels[kind]));
    callout.prepend(heading);
  }
  for (const math of container.querySelectorAll('[data-latex]')) {
    katex.render(math.dataset.latex, math, {
      displayMode: math.tagName === 'DIV' || math.dataset.display === 'true',
      trust: false, throwOnError: false, strict: 'ignore',
    });
  }
  for (const table of container.querySelectorAll('table')) {
    const firstRow = table.rows[0];
    if (!table.tHead && firstRow?.cells.length && [...firstRow.cells].every(cell => cell.tagName === 'TH')) {
      table.createTHead().append(firstRow);
    }
    const wrapper = document.createElement('div');
    wrapper.className = 'export-table';
    table.before(wrapper);
    wrapper.append(table);
  }
  renderFileCards(container, includeFiles ? assets : {});
  embedImages(container, assets);
  await renderPreviews(container, assets);
  if (cover) container.prepend(cover);
  return container.outerHTML;
}
