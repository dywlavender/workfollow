import { createPopoverSelect } from './popover-select.js';
import { Decoration, DecorationSet } from '@tiptap/pm/view';
import { icon as glyph } from './icons.js';

const iconOptions = [
  ['', '移除图标'], ['folder', '文件夹'], ['doc.text', '文档'],
  ['briefcase', '工作'], ['person.2', '会议'], ['calendar', '日程'],
  ['checklist', '清单'], ['book', '阅读'], ['bookmark', '资料'],
  ['lightbulb', '灵感'], ['chart.bar', '数据'], ['scope', '目标'],
  ['pin', '图钉'], ['house', '生活'], ['cart', '购物'],
  ['airplane', '旅行'], ['paintbrush', '设计'], ['sparkles', '创意'], ['star', '重点'],
].map(([value, label]) => value
  ? { value, label, icon: 'directory:' + value }
  : { value, label, action: true, icon: 'close', triggerIcon: 'plus' });

const gradients = new Map([
  ['mist', '晨雾蓝'], ['sand', '暖杏纸'], ['moss', '苔原绿'],
  ['dusk', '暮霞紫'], ['slate', '浅石墨'], ['amber', '琥珀光'],
]);
const coverOptions = [...gradients].map(([value, label]) => ({
  value: 'gradient:' + value, label, preview: value,
})).concat({ value: 'file', label: '选择本地图片…', icon: 'image', action: true });

function button(text, action) {
  const element = document.createElement('button');
  element.type = 'button';
  element.textContent = text;
  element.onclick = action;
  return element;
}

export function tagTint(element, color) {
  if (/^#[\da-f]{6}$/i.test(color || '')) element.style.setProperty('--tag-color', color);
}

function applyCover(element, options, assetURLs) {
  const name = options.cover?.startsWith('gradient:') && options.cover.slice(9);
  const src = options.coverSource;
  const imageSource = /^workfollow-note-asset:\/\/file\/[^/]+$/i.test(src || '')
    ? (assetURLs ? assetURLs[src] : src) : '';
  element.hidden = !gradients.has(name) && !imageSource;
  element.dataset.gradient = gradients.has(name) ? name : '';
  let image = element.querySelector('img');
  if (imageSource) {
    if (!image) {
      image = document.createElement('img');
      image.alt = ''; image.draggable = false;
      element.prepend(image);
    }
    if (image.getAttribute('src') !== imageSource) image.src = imageSource;
    image.style.objectPosition = '50% ' + (options.coverPosition ?? 50) + '%';
  } else {
    image?.remove();
  }
}

export function exportedCover(options, assetURLs) {
  const cover = document.createElement('div');
  cover.className = 'note-cover';
  applyCover(cover, options, assetURLs);
  return cover.hidden ? null : cover;
}

export function countWords(text) {
  const chinese = (text.match(/\p{Script=Han}/gu) || []).length;
  const words = (text.replace(/\p{Script=Han}/gu, ' ').match(/[\p{L}\p{N}]+(?:['’][\p{L}\p{N}]+)*/gu) || []).length;
  return { count: chinese + words, minutes: chinese || words ? Math.max(1, Math.ceil(chinese / 420 + words / 230)) : 0 };
}

export function notePresentation({ canvas, send }) {
  let options = {}, readOnly = false;
  const cover = document.createElement('div'); cover.className = 'note-cover'; cover.hidden = true;
  const metadata = document.createElement('header');
  metadata.className = 'note-meta';
  const actions = document.createElement('div'); actions.className = 'note-header-actions';
  const statistics = document.createElement('span'); statistics.className = 'note-meta-stats';
  const icon = createPopoverSelect({ label: '添加图标', className: 'page-icon', iconOnly: true, layout: 'icons',
    options: iconOptions, onSelect: icon => send('setIcon', { icon }) });
  const iconText = document.createElement('span'); iconText.textContent = '图标'; iconText.className = 'page-icon-label';
  const selectCover = value => send(value === 'file' ? 'chooseCover' : 'setCover', { cover: value });
  const addCover = createPopoverSelect({ label: '添加封面', className: 'page-cover-add', options: coverOptions, layout: 'covers',
    triggerLabel: '+ 封面', onSelect: selectCover });
  const changeCover = createPopoverSelect({ label: '更换封面', options: coverOptions, layout: 'covers',
    triggerLabel: '更换封面', onSelect: selectCover });
  const pickTags = button('+ 标签', () => {
    const { x, y, width, height } = pickTags.getBoundingClientRect();
    send('chooseTags', { anchor: { x, y, width, height } });
  });
  pickTags.ariaLabel = '管理笔记标签';
  const coverActions = document.createElement('div'); coverActions.className = 'note-cover-actions';
  const position = document.createElement('input');
  position.type = 'range'; position.min = '0'; position.max = '100'; position.value = '50';
  position.ariaLabel = '图片垂直位置'; position.hidden = true; position.className = 'cover-position';
  const adjust = button('调整位置', () => setAdjusting(position.hidden));
  function setAdjusting(active) {
    position.hidden = !active;
    adjust.textContent = active ? '完成' : '调整位置';
    cover.classList.toggle('adjusting', active);
  }
  function updatePosition(value) {
    const image = cover.querySelector('img');
    if (image) image.style.objectPosition = '50% ' + value + '%';
  }
  position.oninput = () => updatePosition(position.value);
  position.onchange = () => send('positionCover', { position: Number(position.value) });
  let drag;
  cover.onpointerdown = event => {
    if (position.hidden || event.button !== 0 || event.target !== cover.querySelector('img')) return;
    event.preventDefault();
    drag = { y: event.clientY, value: Number(position.value), pointer: event.pointerId };
    cover.setPointerCapture(event.pointerId);
  };
  cover.onpointermove = event => {
    if (!drag || drag.pointer !== event.pointerId) return;
    position.value = String(Math.max(0, Math.min(100, Math.round(drag.value - (event.clientY - drag.y) * .65))));
    updatePosition(position.value);
  };
  cover.onpointerup = event => {
    if (drag?.pointer !== event.pointerId) return;
    drag = undefined;
    position.onchange();
  };
  cover.onpointercancel = () => { drag = undefined; position.value = options.coverPosition ?? '50'; updatePosition(position.value); };
  coverActions.append(changeCover.button, adjust, button('移除', () => send('setCover', { cover: '' })));
  cover.append(coverActions, position);
  actions.append(icon.button, addCover.button, pickTags);
  metadata.append(statistics, actions);
  canvas.prepend(cover, metadata);

  const tags = document.createElement('div'); tags.className = 'note-page-tags';
  tags.contentEditable = 'false'; tags.hidden = true;
  const tagStyles = document.createElement('style');
  document.head.append(tagStyles);
  let tagsKey, tagsDocument, tagDecorations;
  function updateTags() {
    const next = JSON.stringify([options.tags, readOnly]);
    if (next === tagsKey) return;
    tagsKey = next;
    tagStyles.textContent = (options.tags || []).filter(({ name, color }) => name && /^#[\da-f]{6}$/i.test(color || ''))
      .map(({ name, color }) => '.note-inline-tag[data-note-tag=' + CSS.escape(name) + ']{--tag-color:' + color + '}').join('\n');
    const chips = (options.tags || []).map(({ name, color }) => {
      const chip = document.createElement('span'); chip.className = 'note-page-tag';
      tagTint(chip, color);
      chip.append(button(name, () => send('filterTag', { name })));
      if (!readOnly) {
        const remove = button('×', () => send('removeTag', { name }));
        remove.ariaLabel = '移除标签 ' + name; chip.append(remove);
      }
      return chip;
    });
    tags.replaceChildren(...chips);
    tags.hidden = chips.length === 0;
  }
  function tagWidgets(state) {
    const position = state.doc.firstChild?.nodeSize;
    if (!position) return DecorationSet.empty;
    if (state.doc !== tagsDocument) {
      tagsDocument = state.doc;
      tagDecorations = DecorationSet.create(state.doc, [Decoration.widget(position, () => tags, {
        key: 'note-page-tags', side: -1, stopEvent: () => true, ignoreSelection: true,
      })]);
    }
    return tagDecorations;
  }
  let updatedAt, lastText, lastEmptyBody = false, counts = { count: 0, minutes: 0 };
  function relativeTime(value) {
    const elapsed = Math.max(0, Math.round((Date.now() - value) / 60000));
    if (elapsed < 1) return '刚刚';
    const relative = new Intl.RelativeTimeFormat('zh-CN', { numeric: 'always' });
    if (elapsed < 60) return relative.format(-elapsed, 'minute');
    if (elapsed < 24 * 60) return relative.format(-Math.floor(elapsed / 60), 'hour');
    return relative.format(-Math.floor(elapsed / (24 * 60)), 'day');
  }

  function render(text = lastText, locked = readOnly, emptyBody = lastEmptyBody) {
    if (readOnly !== locked) { readOnly = locked; updateTags(); }
    if (text !== lastText) { lastText = text; counts = countWords(text || ''); }
    lastEmptyBody = !!emptyBody;
    const items = [];
    if (updatedAt) items.push('更新于 ' + relativeTime(updatedAt));
    if (counts.count) items.push(counts.count + ' 字词');
    if (counts.minutes) items.push('约 ' + counts.minutes + ' 分钟');
    statistics.textContent = items.join(' · ');
    icon.button.disabled = readOnly;
    metadata.hidden = readOnly && !options.icon;
    metadata.dataset.readOnly = String(readOnly);
    metadata.dataset.emptyBody = String(lastEmptyBody);
    metadata.dataset.hasCover = String(!cover.hidden);
    metadata.dataset.hasTags = String((options.tags || []).length > 0);
    addCover.button.hidden = readOnly || !cover.hidden;
    pickTags.hidden = readOnly;
    coverActions.hidden = readOnly;
    if (readOnly && !position.hidden) setAdjusting(false);
  }

  return {
    render, tagWidgets,
    coverSource: () => options.coverSource,
    exportCover: assets => exportedCover(options, assets),
    apply(next = {}, locked = false) {
      const changedCover = options.cover !== next.cover;
      options = next;
      readOnly = locked;
      const root = document.documentElement;
      root.dataset.surface = options.surface || 'main';
      root.dataset.themed = String(!!options.themed);
      root.dataset.toolbar = String(!!options.toolbar && !options.nativeToolbar && !locked);
      root.dataset.readOnly = String(!!locked);
      root.dataset.noteWidth = options.width || 'standard';
      root.dataset.noteSize = options.size || 'standard';
      root.dataset.noteFont = options.font || 'system';
      if (options.accent && /^#[\da-f]{6}$/i.test(options.accent)) root.style.setProperty('--accent', options.accent);
      updatedAt = options.updatedAt;
      icon.set(options.icon || '');
      if (!options.icon && !icon.button.contains(iconText)) icon.button.insertBefore(iconText, icon.button.lastChild);
      icon.button.ariaLabel = options.icon ? '更换图标' : '添加图标';
      if (options.icon) icon.button.title = icon.button.ariaLabel;
      else icon.button.removeAttribute('title');
      icon.button.dataset.hasIcon = String(!!options.icon);
      addCover.set(options.cover || '');
      changeCover.set(options.cover || '');
      metadata.dataset.hasIcon = String(!!options.icon);
      applyCover(cover, options);
      adjust.hidden = !options.coverSource;
      if (changedCover) setAdjusting(false);
      position.value = options.coverPosition ?? '50';
      updateTags();
      render();
    },
  };
}
