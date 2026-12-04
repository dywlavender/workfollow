import { icon } from './icons.js';

let openPopover, menuNumber = 0;

export function placePopover(panel, anchor, preferAbove = false) {
  panel.hidden = false;
  const inset = 8, gap = 6;
  const minimumTop = inset + (document.getElementById('format-bar')?.offsetHeight || 0);
  const slashList = panel.querySelector(':scope > .slash-options');
  if (slashList) slashList.style.maxHeight = '';
  panel.style.maxHeight = '';
  const height = panel.offsetHeight;
  const viewportBottom = document.documentElement.dataset.contentSized === 'true'
    ? Math.max(innerHeight, anchor.bottom + gap + inset + Math.min(height, 180)) : innerHeight;
  const roomBelow = viewportBottom - anchor.bottom - inset, roomAbove = anchor.top - minimumTop;
  const above = preferAbove ? roomAbove > Math.min(height + gap, roomBelow) : height + gap > roomBelow && roomAbove > roomBelow;
  const available = Math.min(height, Math.max(46, (above ? roomAbove : roomBelow) - gap));
  if (slashList) {
    const space = available - height + slashList.offsetHeight;
    let limit = space;
    for (const row of slashList.querySelectorAll('.slash-row')) {
      const end = row.offsetTop + row.offsetHeight;
      if (end > space) break;
      limit = end;
    }
    slashList.style.maxHeight = limit + 'px';
    slashList.dataset.scrollable = String(slashList.scrollHeight > slashList.clientHeight);
  } else if (available < height) {
    panel.style.maxHeight = available + 'px';
  }
  panel.dataset.scrollable = String(panel.scrollHeight > panel.clientHeight);
  const left = Math.max(inset, Math.min(anchor.left, innerWidth - panel.offsetWidth - inset));
  const top = above ? anchor.top - panel.offsetHeight - gap : anchor.bottom + gap;
  panel.style.left = left + 'px';
  panel.style.top = Math.max(minimumTop, Math.min(top, viewportBottom - panel.offsetHeight - inset)) + 'px';
}

document.addEventListener('pointerdown', event => {
  if (openPopover && !openPopover.contains(event.target)) openPopover.close(false);
}, true);
window.addEventListener('resize', () => openPopover?.reposition());

export function createPopoverSelect({ label, className = '', options, onSelect, search, iconOnly = false,
  triggerIcon, triggerLabel, layout = 'list' }) {
  const button = document.createElement('button');
  button.type = 'button';
  button.className = 'popover-trigger ' + className;
  button.ariaLabel = label;
  button.ariaHasPopup = 'listbox'; button.ariaExpanded = 'false';
  let value, panel, list, field, rows = [], choices = [], index = 0;

  function data() { return typeof options === 'function' ? options() : options; }
  function set(next) {
    if (value === next && button.hasChildNodes()) return;
    value = next;
    const choice = data().find(item => item.value === value);
    const title = triggerLabel ?? (choice?.label || value || label);
    const glyphName = choice?.triggerIcon ?? triggerIcon ?? choice?.icon;
    if (iconOnly && glyphName) button.title = label;
    else button.removeAttribute('title');
    button.replaceChildren();
    if (glyphName) {
      const glyph = document.createElement('span'); glyph.className = 'popover-glyph';
      glyph.innerHTML = icon(glyphName);
      button.append(glyph);
    }
    if (!iconOnly || !glyphName) {
      const text = document.createElement('span'); text.textContent = title;
      button.append(text);
    }
    const chevron = document.createElement('span'); chevron.className = 'popover-chevron';
    chevron.innerHTML = icon('chevronDown'); button.append(chevron);
  }

  function close(refocus = false) {
    if (!panel) return;
    panel.remove(); panel = undefined;
    button.ariaExpanded = 'false';
    if (openPopover === api) openPopover = undefined;
    if (refocus && button.isConnected) button.focus({ preventScroll: true });
  }

  function choose(at) {
    const choice = choices[at];
    if (!choice || choice.disabled) return;
    close();
    onSelect(choice.value);
  }

  function highlight(at, scroll = true) {
    if (!choices.length) return;
    index = (at + choices.length) % choices.length;
    rows.forEach((row, i) => { row.dataset.active = String(i === index); });
    if (field) field.setAttribute('aria-activedescendant', rows[index].id);
    else list.setAttribute('aria-activedescendant', rows[index].id);
    if (scroll) rows[index].scrollIntoView({ block: 'nearest' });
  }

  function render() {
    const words = (field?.value.trim().toLowerCase() || '').split(/\s+/).filter(Boolean);
    choices = data().filter(item => words.every(word =>
      [item.label, item.value, item.keywords].join(' ').toLowerCase().includes(word)));
    rows = choices.map((item, i) => {
      const row = document.createElement('button');
      row.type = 'button'; row.className = 'popover-option'; row.role = 'option'; row.tabIndex = -1;
      row.id = list.id + '-' + i;
      row.dataset.value = item.value;
      row.ariaSelected = String(item.value === value);
      row.disabled = !!item.disabled;
      row.onpointerenter = () => highlight(i, false);
      row.onmousedown = event => event.preventDefault();
      row.onclick = () => choose(i);
      if (item.action) row.classList.add('popover-action');
      if (layout !== 'list' && !item.action) {
        row.ariaLabel = item.label;
        row.title = item.label;
        if (item.preview) {
          const preview = document.createElement('span');
          preview.className = 'popover-cover-preview'; preview.dataset.gradient = item.preview;
          row.append(preview);
        } else {
          row.innerHTML = icon(item.icon);
        }
        return row;
      }
      if (item.icon) {
        const glyph = document.createElement('span'); glyph.className = 'popover-glyph';
        glyph.innerHTML = icon(item.icon); row.append(glyph);
      }
      if (item.tone) {
        const dot = document.createElement('span'); dot.className = 'popover-dot';
        dot.dataset.tone = item.tone; row.append(dot);
      }
      const labelNode = document.createElement('span'); labelNode.textContent = item.label;
      const check = document.createElement('span'); check.className = 'popover-check'; check.innerHTML = icon('check');
      row.append(labelNode);
      if (item.shortcut) {
        const shortcut = document.createElement('kbd'); shortcut.textContent = item.shortcut;
        row.append(shortcut);
      } else row.append(check);
      return row;
    });
    const items = [];
    let section;
    rows.forEach((row, i) => {
      const name = choices[i].section;
      if (name && name !== section) {
        const divider = document.createElement('div');
        divider.className = 'popover-section'; divider.textContent = name;
        items.push(divider);
      }
      section = name;
      items.push(row);
    });
    list.replaceChildren(...items);
    if (!rows.length) {
      const empty = document.createElement('p'); empty.textContent = '无匹配'; list.append(empty);
    }
    index = Math.max(0, choices.findIndex(item => item.value === value));
    placePopover(panel, button.getBoundingClientRect());
    highlight(index);
  }

  function open() {
    if (panel) { close(true); return; }
    openPopover?.close(false);
    openPopover = api;
    panel = document.createElement('div');
    panel.className = 'panel select-popover';
    panel.dataset.layout = layout;
    list = document.createElement('div');
    list.id = 'note-select-' + ++menuNumber; list.className = 'popover-options'; list.role = 'listbox';
    list.ariaLabel = label; list.tabIndex = 0;
    field = undefined;
    if (search) {
      field = document.createElement('input'); field.placeholder = search; field.ariaLabel = search;
      field.role = 'combobox'; field.ariaControls = list.id; field.ariaExpanded = 'true';
      field.oninput = event => { if (!event.isComposing) render(); };
      field.oncompositionend = render;
      panel.append(field);
    }
    panel.append(list);
    document.getElementById('menus').append(panel);
    button.ariaControls = list.id; button.ariaExpanded = 'true';
    panel.addEventListener('keydown', event => {
      if (event.isComposing || event.keyCode === 229) return;
      if (event.key === 'Escape') { event.preventDefault(); close(true); }
      if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
        event.preventDefault();
        const direction = event.key === 'ArrowDown' ? 1 : -1;
        const step = choices[index]?.action ? 1 : layout === 'icons' ? 6 : layout === 'covers' ? 3 : 1;
        const next = index + direction * step;
        highlight(layout === 'list' ? next : Math.min(choices.length - 1, Math.max(0, next)));
      }
      if (layout !== 'list' && (event.key === 'ArrowLeft' || event.key === 'ArrowRight')) {
        event.preventDefault(); highlight(index + (event.key === 'ArrowRight' ? 1 : -1));
      }
      if (event.key === 'Enter') { event.preventDefault(); choose(index); }
    });
    render();
    (field || list).focus({ preventScroll: true });
  }

  button.onmousedown = event => event.preventDefault();
  button.onclick = open;
  button.onkeydown = event => { if (event.key === 'ArrowDown') { event.preventDefault(); open(); } };
  const api = {
    button, set, close,
    contains: node => button.contains(node) || panel?.contains(node),
    reposition() { if (panel) button.isConnected ? placePopover(panel, button.getBoundingClientRect()) : close(); },
  };
  set('');
  return api;
}

export function closePopover() { openPopover?.close(); }
export function repositionPopover() { openPopover?.reposition(); }
