import { placePopover } from './popover-select.js';

const SHOW_DELAY = 260;
const HIDE_DELAY = 180;

export function createLinkPreview({ container, scroller, post, getToken, canShow }) {
  let card;
  let activeLink;
  let activeHref = '';
  let showTimer;
  let hideTimer;
  let requestID = 0;
  let pendingRequest = 0;

  function clearTimers() {
    clearTimeout(showTimer);
    clearTimeout(hideTimer);
    showTimer = undefined;
    hideTimer = undefined;
  }

  function close() {
    clearTimers();
    pendingRequest = 0;
    activeLink = undefined;
    activeHref = '';
    card?.remove();
    card = undefined;
  }

  function scheduleClose() {
    clearTimeout(hideTimer);
    hideTimer = setTimeout(() => close(), HIDE_DELAY);
  }

  function keepOpen() {
    clearTimeout(hideTimer);
    hideTimer = undefined;
  }

  function requestPreview(link) {
    const href = link?.getAttribute('href') || '';
    const token = getToken();
    if (!href || !token || (canShow && !canShow())) return;
    activeLink = link;
    activeHref = href;
    const request = ++requestID;
    pendingRequest = request;
    post({ type: 'previewLink', token, request, url: href });
  }

  function renderCard(preview, anchorRect) {
    if (!preview || !preview.title) { close(); return; }
    card?.remove();
    const el = document.createElement('div');
    el.className = 'panel wiki-preview-card';
    el.setAttribute('role', 'dialog');
    el.setAttribute('aria-label', preview.title);
    if (preview.missing) el.dataset.missing = 'true';
    if (preview.kind) el.dataset.kind = preview.kind;

    const head = document.createElement('div');
    head.className = 'wiki-preview-head';

    const loc = document.createElement('span');
    loc.className = 'wiki-preview-loc';
    loc.dataset.kind = preview.kind || 'note';
    loc.textContent = preview.location || (preview.kind === 'task' ? '待办任务' : '笔记');
    head.append(loc);

    if (preview.status) {
      const status = document.createElement('span');
      status.className = 'wiki-preview-status';
      if (preview.completed) status.dataset.done = 'true';
      if (preview.abandoned) status.dataset.abandoned = 'true';
      status.textContent = preview.status;
      head.append(status);
    }
    el.append(head);

    const title = document.createElement('div');
    title.className = 'wiki-preview-title';
    if (preview.completed || preview.abandoned) title.dataset.done = 'true';
    if (preview.favorite) {
      const star = document.createElement('span');
      star.className = 'wiki-preview-star';
      star.textContent = '★';
      title.append(star);
    }
    const titleText = document.createElement('span');
    titleText.textContent = preview.title;
    title.append(titleText);
    el.append(title);

    const excerpt = document.createElement('div');
    excerpt.className = 'wiki-preview-excerpt';
    if (preview.excerpt) {
      excerpt.textContent = preview.excerpt;
    } else {
      excerpt.dataset.empty = 'true';
      excerpt.textContent = preview.missing ? '链接目标不存在或已移至垃圾桶。' : '暂无正文预览';
    }
    el.append(excerpt);

    if (Array.isArray(preview.tags) && preview.tags.length) {
      const tags = document.createElement('div');
      tags.className = 'wiki-preview-tags';
      for (const name of preview.tags.slice(0, 3)) {
        const pill = document.createElement('span');
        pill.className = 'wiki-preview-tag';
        pill.textContent = '#' + name;
        tags.append(pill);
      }
      el.append(tags);
    }

    if (!preview.missing && preview.href) {
      const actions = document.createElement('div');
      actions.className = 'wiki-preview-actions';
      if (preview.canFloat) {
        const floatBtn = document.createElement('button');
        floatBtn.type = 'button';
        floatBtn.className = 'wiki-preview-btn';
        floatBtn.textContent = '浮窗打开';
        floatBtn.addEventListener('click', event => {
          event.preventDefault();
          event.stopPropagation();
          const href = preview.href;
          close();
          post({ type: 'openLink', url: href, floating: true });
        });
        actions.append(floatBtn);
      }
      const openBtn = document.createElement('button');
      openBtn.type = 'button';
      openBtn.className = 'wiki-preview-btn primary';
      openBtn.textContent = '打开';
      openBtn.addEventListener('click', event => {
        event.preventDefault();
        event.stopPropagation();
        const href = preview.href;
        close();
        post({ type: 'openLink', url: href });
      });
      actions.append(openBtn);
      el.append(actions);
    }

    el.addEventListener('mouseenter', keepOpen);
    el.addEventListener('mouseleave', scheduleClose);
    document.body.append(el);
    card = el;
    placePopover(el, anchorRect);
  }

  function handleResult({ token, request, preview }) {
    if (token && token !== getToken()) return;
    if (request && request !== pendingRequest) return;
    if (!activeLink || !activeLink.isConnected) { close(); return; }
    if (canShow && !canShow()) { close(); return; }
    renderCard(preview, activeLink.getBoundingClientRect());
  }

  function showForLink(link, preview) {
    if (!link?.isConnected) return false;
    clearTimers();
    activeLink = link;
    activeHref = link.getAttribute('href') || '';
    renderCard(preview, link.getBoundingClientRect());
    return true;
  }

  function onMouseOver(event) {
    const link = event.target?.closest?.('a.wiki-link[data-wiki-link][href]');
    if (!link) return;
    if (canShow && !canShow()) return;
    const href = link.getAttribute('href') || '';
    if (!href) return;
    if (link === activeLink && card) { keepOpen(); return; }
    clearTimers();
    if (card && href !== activeHref) close();
    activeLink = link;
    activeHref = href;
    showTimer = setTimeout(() => {
      if (activeLink === link && link.isConnected) requestPreview(link);
    }, SHOW_DELAY);
  }

  function onMouseOut(event) {
    const link = event.target?.closest?.('a.wiki-link[data-wiki-link][href]');
    if (!link || link !== activeLink) return;
    const related = event.relatedTarget;
    if (related && (link.contains(related) || card?.contains(related))) return;
    clearTimeout(showTimer);
    showTimer = undefined;
    if (card) scheduleClose();
    else { activeLink = undefined; activeHref = ''; pendingRequest = 0; }
  }

  function onKeyDown(event) {
    if (card && (event.key === 'Escape' || !event.metaKey && !event.ctrlKey && !event.altKey && event.key.length === 1)) {
      close();
    }
  }

  container.addEventListener('mouseover', onMouseOver);
  container.addEventListener('mouseout', onMouseOut);
  container.addEventListener('mousedown', close);
  scroller.addEventListener('scroll', close, { passive: true });
  document.addEventListener('keydown', onKeyDown, true);

  return { close, handleResult, showForLink };
}
