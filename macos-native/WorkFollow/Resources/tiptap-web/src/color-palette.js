import { icon } from './icons.js';
import { placePopover } from './popover-select.js';
import { tones, paletteSwatches, normalizeHex, isLightHex } from './colors.js';

const storageKey = 'workfollow.note.recent-colors';
const axes = new Set(['ink', 'highlight']);

function cleanItem(item) {
  if (!item || !axes.has(item.axis)) return null;
  if (item.tone && Object.hasOwn(tones, item.tone)) return { axis: item.axis, tone: item.tone };
  const hex = normalizeHex(item.hex);
  if (hex) return { axis: item.axis, hex };
  return null;
}

const clean = items => Array.isArray(items) ? items.map(cleanItem).filter(Boolean).slice(0, 8) : [];

function sameEntry(a, b) {
  return a.axis === b.axis && (a.tone ? a.tone === b.tone : a.hex === b.hex);
}

export function createColorPalette(surface, onRecent) {
  let recent = [];
  let panel;
  try { recent = clean(JSON.parse(localStorage.getItem(storageKey))); } catch { /* Storage may be unavailable in a preview. */ }

  function restore(items) {
    recent = clean(items);
    try { localStorage.setItem(storageKey, JSON.stringify(recent)); } catch { /* Native preferences retain the choices. */ }
  }

  function close() {
    panel?.remove();
    panel = undefined;
  }

  function remember(axis, choice) {
    const entry = cleanItem({ axis, ...choice });
    if (!entry) return;
    restore([entry, ...recent.filter(item => !sameEntry(item, entry))]);
    onRecent?.(recent);
  }

  function open(anchor, groups, { name, recentActions = false } = {}) {
    if (panel?.dataset.palette === name && name) { close(); return; }
    close();
    const picker = document.createElement('div');
    picker.className = 'panel color-swatches';
    picker.dataset.palette = name ?? '';
    if (groups.some(group => group.allowHex)) picker.dataset.rich = 'true';
    panel = picker;

    function choose(group, choice) {
      close();
      if (choice) remember(group.axis, choice);
      group.apply(choice);
    }

    function swatch(group, choice, label, showCurrent = true) {
      const button = document.createElement('button');
      button.type = 'button';
      button.className = choice?.hex ? 'swatch hex-swatch' : 'swatch';
      button.dataset.axis = group.axis || 'background';
      if (choice?.tone) button.dataset.tone = choice.tone;
      if (choice?.hex) {
        button.dataset.hex = choice.hex;
        button.style.setProperty('--swatch-hex', choice.hex);
        if (isLightHex(choice.hex)) button.dataset.light = 'true';
      }
      button.title = label;
      button.ariaLabel = label;
      const currentTone = group.currentTone ?? (typeof group.current === 'string' ? group.current : null);
      const currentHex = normalizeHex(group.currentHex);
      const isDefault = !currentTone && !currentHex;
      const current = showCurrent && (
        !choice ? isDefault
          : choice.tone ? currentTone === choice.tone
            : !currentTone && currentHex === choice.hex
      );
      button.ariaPressed = String(current);
      if (!choice) {
        button.innerHTML = icon('clear');
      } else if (choice.hex) {
        if (current) button.innerHTML = icon('check');
      } else if (group.axis === 'ink') {
        button.textContent = 'A';
      } else if (current) {
        button.innerHTML = icon('check');
      }
      button.onmousedown = event => event.preventDefault();
      button.onclick = () => choose(group, choice);
      return button;
    }

    function section(title, children, gridClass = 'swatch-grid') {
      const wrap = document.createElement('div');
      wrap.className = 'palette-section';
      if (title) {
        const label = document.createElement('div');
        label.className = 'palette-label';
        label.textContent = title;
        wrap.append(label);
      }
      const grid = document.createElement('div');
      grid.className = gridClass;
      grid.append(...children);
      wrap.append(grid);
      picker.append(wrap);
    }

    if (recentActions && recent.length) {
      const choices = recent.flatMap(entry => {
        const group = groups.find(value => value.axis === entry.axis);
        if (!group) return [];
        if (entry.tone) return [swatch(group, { tone: entry.tone }, group.label + ' · ' + tones[entry.tone].title, false)];
        const match = paletteSwatches.find(item => item.hex === entry.hex);
        return [swatch(group, { hex: entry.hex }, group.label + ' · ' + (match?.name || entry.hex), false)];
      }).slice(0, 6);
      if (choices.length) section('最近使用', choices, 'swatch-grid recent-swatches');
    }

    for (const group of groups) {
      const toneButtons = [
        swatch(group, null, '默认'),
        ...Object.entries(tones).map(([tone, value]) => swatch(group, { tone }, value.title)),
      ];
      section(group.allowHex ? '主题自适应' : group.label, toneButtons, 'swatch-grid tone-swatches');
      if (group.allowHex) {
        const hexButtons = paletteSwatches.map(item => swatch(group, { hex: item.hex }, item.name));
        section('调色板', hexButtons, 'swatch-grid hex-swatches');
      }
    }

    picker.onkeydown = event => {
      if (event.key === 'Escape') { event.preventDefault(); close(); }
    };
    surface.append(picker);
    placePopover(picker, anchor);
  }
  return {
    open, close, restore, remember,
    get latest() { return recent[0]; },
    get latestInk() { return recent.find(item => item.axis === 'ink') || null; },
    get latestHighlight() { return recent.find(item => item.axis === 'highlight') || null; },
    get active() { return !!panel; },
  };
}
