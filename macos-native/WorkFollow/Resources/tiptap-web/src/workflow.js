import { Node, mergeAttributes } from '@tiptap/core';
import { control, contentView, setAttrs } from './blocks.js';
import { icon, iconButton } from './icons.js';
import { placePopover } from './popover-select.js';
import { tagTint } from './presentation.js';
import { taskCompletion } from './task-editing.js';

const safeLink = (href, pattern) => {
  try { const value = new URL(href); return pattern.test(value.href) ? value.href : ''; }
  catch { return ''; }
};
const resourceLink = href => safeLink(href, /^workfollow:\/\/(?:note|task)\/[0-9a-f-]+(?:\?|$)/i);
const webLink = href => safeLink(href, /^https:\/\/[^/]/i);

export const WikiLink = Node.create({
  name: 'wikiLink', inline: true, group: 'inline', atom: true,
  addAttributes() {
    return {
      href: { default: '', parseHTML: el => resourceLink(el.getAttribute('href')), rendered: false },
      title: { default: '', parseHTML: el => el.textContent, rendered: false },
      kind: { default: 'note', parseHTML: el => el.dataset.kind === 'task' ? 'task' : 'note', rendered: false },
    };
  },
  parseHTML() { return [{ tag: 'a[data-wiki-link][href]', priority: 75 }]; },
  renderHTML({ node, HTMLAttributes }) {
    return ['a', mergeAttributes(HTMLAttributes, { href: resourceLink(node.attrs.href), class: 'wiki-link',
      'data-wiki-link': 'true', 'data-kind': node.attrs.kind }), node.attrs.title || '未命名'];
  },
  renderText({ node }) { return node.attrs.title; },
});

const twoDigits = value => String(value).padStart(2, '0');
export const localDay = date => date.getFullYear() + '-' + twoDigits(date.getMonth() + 1) + '-' + twoDigits(date.getDate());

export function readLocalDay(value) {
  if (!/^\d{4}-\d{2}-\d{2}$/u.test(value)) return null;
  const [year, month, day] = value.split('-').map(Number);
  const date = new Date(0);
  date.setHours(12, 0, 0, 0);
  date.setFullYear(year, month - 1, day);
  return localDay(date) === value ? date : null;
}

function dayFrom(date, offset) {
  const day = new Date(date);
  day.setDate(day.getDate() + offset);
  return localDay(day);
}

function dateChoices(now = new Date()) {
  return [['今天', 0], ['明天', 1], ['昨天', -1], ['下周一', (8 - now.getDay()) % 7 || 7]]
    .map(([label, offset]) => ({ title: label, date: dayFrom(now, offset) }));
}

function dayLabel(value) {
  const date = readLocalDay(value);
  if (!date) return value;
  const now = new Date();
  const relative = dateChoices(now).slice(0, 3).find(item => item.date === value)?.title;
  const label = (date.getFullYear() === now.getFullYear() ? '' : date.getFullYear() + '年') +
    (date.getMonth() + 1) + '月' + date.getDate() + '日';
  return relative ? label + ' · ' + relative : label;
}

export const DateChip = Node.create({
  name: 'dateChip', inline: true, group: 'inline', atom: true,
  addOptions() { return { onEdit: () => {} }; },
  addAttributes() {
    return { date: { default: '', parseHTML: element => element.dataset.noteDate, rendered: false } };
  },
  parseHTML() {
    return [{ tag: 'span[data-note-date]', getAttrs: element => !!readLocalDay(element.dataset.noteDate) && null }];
  },
  renderText({ node }) { return node.attrs.date; },
  renderHTML({ node, HTMLAttributes }) {
    return ['span', mergeAttributes(HTMLAttributes, { 'data-note-date': node.attrs.date, class: 'note-date-chip' }), node.attrs.date];
  },
  addNodeView() {
    return ({ editor, node, getPos }) => {
      const span = control('span', 'note-date-chip');
      span.contentEditable = 'false';
      span.setAttribute('role', 'button');
      span.tabIndex = 0;
      const calendar = control('span', 'inline-icon');
      calendar.innerHTML = icon('directory:calendar');
      calendar.ariaHidden = 'true';
      const label = control('span');
      span.append(calendar, label);
      let current;
      const edit = event => {
        if (!editor.isEditable || typeof getPos() !== 'number') return;
        event.preventDefault();
        this.options.onEdit(getPos(), current, span.getBoundingClientRect());
      };
      span.onclick = edit;
      span.onkeydown = event => { if (event.key === 'Enter' || event.key === ' ') edit(event); };
      const update = next => {
        if (next.type !== node.type) return false;
        current = next;
        span.dataset.noteDate = next.attrs.date;
        span.dataset.past = String(next.attrs.date < localDay(new Date()));
        span.ariaLabel = '调整日期 ' + next.attrs.date;
        label.textContent = dayLabel(next.attrs.date);
        return true;
      };
      update(node);
      return { dom: span, update, stopEvent: event => event.type === 'click' || event.type === 'keydown' };
    };
  },
});

const tagName = value => String(value ?? '').trim().replace(/^#+|#+$/gu, '').trim();

export const InlineTag = Node.create({
  name: 'inlineTag', inline: true, group: 'inline', atom: true,
  addAttributes() {
    return { name: { default: '', parseHTML: element => tagName(element.dataset.noteTag), rendered: false } };
  },
  parseHTML() { return [{ tag: 'span[data-note-tag]', getAttrs: element => !!tagName(element.dataset.noteTag) && null }]; },
  renderText({ node }) { return '#' + node.attrs.name; },
  renderHTML({ node, HTMLAttributes }) {
    return ['span', mergeAttributes(HTMLAttributes, { 'data-note-tag': node.attrs.name, class: 'note-inline-tag' }),
      '#' + node.attrs.name];
  },
});

export const FileCard = Node.create({
  name: 'fileCard', group: 'block', atom: true, draggable: true,
  addOptions() { return { onAction: () => {} }; },
  addAttributes() {
    return {
      storedName: { default: '', parseHTML: el => el.dataset.storedName || '', rendered: false },
      name: { default: '', parseHTML: el => el.textContent, rendered: false },
      bytes: { default: 0, parseHTML: el => Number(el.dataset.bytes) || 0, rendered: false },
    };
  },
  parseHTML() { return [{ tag: 'a[data-note-file][data-stored-name]', priority: 75 }]; },
  renderHTML({ node, HTMLAttributes }) {
    return ['a', mergeAttributes(HTMLAttributes, { 'data-note-file': 'true', 'data-stored-name': node.attrs.storedName,
      'data-bytes': node.attrs.bytes, href: 'workfollow-note-asset://file/' + encodeURIComponent(node.attrs.storedName) }), node.attrs.name];
  },
  renderText({ node }) { return node.attrs.name; },
  addNodeView() {
    return ({ editor, node, getPos }) => {
      const dom = control('div', 'note-asset-card');
      dom.dataset.fileCard = 'true';
      dom.contentEditable = 'false';
      const badge = control('span', 'asset-kind');
      badge.innerHTML = icon('file');
      const info = control('div', 'asset-info');
      const name = control('div', 'asset-name'), detail = control('div', 'asset-description');
      info.append(name, detail);
      let current;
      const preview = iconButton('eye', '快速查看附件', () => this.options.onAction('previewFile', current.attrs.storedName, current.attrs.name));
      const reveal = iconButton('folder', '在访达中显示', () => this.options.onAction('revealFile', current.attrs.storedName));
      const remove = iconButton('trash', '移除附件卡片', () => {
        const pos = getPos();
        if (typeof pos === 'number') editor.commands.deleteRange({ from: pos, to: pos + current.nodeSize });
      });
      dom.append(badge, info, preview, reveal, remove);
      const update = next => {
        if (next.type !== node.type) return false;
        current = next;
        name.textContent = next.attrs.name;
        const extension = next.attrs.name.split('.').at(-1);
        badge.dataset.kind = (extension ?? '').toLowerCase();
        const size = next.attrs.bytes;
        detail.textContent = (extension?.length <= 6 ? extension.toUpperCase() + ' · ' : '') +
          new Intl.NumberFormat('zh-CN', { style: 'unit', unit: size >= 1048576 ? 'megabyte' : 'kilobyte',
            maximumFractionDigits: 1 }).format(size / (size >= 1048576 ? 1048576 : 1024));
        remove.hidden = !editor.isEditable;
        dom.dataset.storedName = next.attrs.storedName;
        return true;
      };
      update(node);
      return contentView(dom, null, update);
    };
  },
});

export const Bookmark = Node.create({
  name: 'bookmark', group: 'block', atom: true, draggable: true,
  addOptions() { return { onAction: () => {} }; },
  addAttributes() {
    return {
      href: { default: '', parseHTML: el => webLink(el.getAttribute('href')), rendered: false },
      title: { default: '', parseHTML: el => el.dataset.title || '', rendered: false },
      description: { default: '', parseHTML: el => el.dataset.description || '', rendered: false },
      favicon: { default: '', parseHTML: el => el.dataset.favicon || '', rendered: false },
    };
  },
  parseHTML() { return [{ tag: 'a[data-note-bookmark][href]', priority: 75 }]; },
  renderHTML({ node, HTMLAttributes }) {
    return ['a', mergeAttributes(HTMLAttributes, { href: webLink(node.attrs.href), 'data-note-bookmark': 'true',
      'data-title': node.attrs.title, 'data-description': node.attrs.description, 'data-favicon': node.attrs.favicon }),
      node.attrs.title || node.attrs.href];
  },
  renderText({ node }) { return node.attrs.title || node.attrs.href; },
  addNodeView() {
    return ({ editor, node, getPos }) => {
      const dom = control('div', 'note-asset-card note-bookmark');
      dom.contentEditable = 'false';
      const badge = control('span', 'asset-kind');
      const info = control('div', 'asset-info');
      const title = control('a', 'asset-name'), description = control('div', 'asset-description');
      info.append(title, description);
      let current;
      const refresh = iconButton('download', '获取网页信息', () => this.options.onAction('fetchBookmark', current.attrs.href, current.attrs.id));
      const remove = iconButton('trash', '移除书签', () => {
        const pos = getPos();
        if (typeof pos === 'number') editor.commands.deleteRange({ from: pos, to: pos + current.nodeSize });
      });
      dom.append(badge, info, refresh, remove);
      title.onclick = event => { event.preventDefault(); this.options.onAction('openLink', current.attrs.href); };
      const update = next => {
        if (next.type !== node.type) return false;
        current = next;
        const href = webLink(next.attrs.href), domain = href ? new URL(href).hostname : '';
        const favicon = next.attrs.favicon;
        badge.innerHTML = icon('bookmark');
        if (/^data:image\/(?:png|jpeg|gif|webp|x-icon);base64,/i.test(favicon)) {
          const image = control('img'); image.src = favicon; image.alt = ''; badge.replaceChildren(image);
        }
        title.href = href;
        title.textContent = next.attrs.title || domain || href;
        description.textContent = next.attrs.description || href;
        dom.dataset.href = href;
        refresh.hidden = remove.hidden = !editor.isEditable;
        return true;
      };
      update(node);
      return contentView(dom, null, update);
    };
  },
});

export function createWorkflow({ getEditor, getSession, taskMode, busy, post }) {
  const panel = control('div', 'panel wiki-suggestions');
  panel.role = 'listbox'; panel.ariaLabel = '链接笔记或任务'; panel.hidden = true;
  document.getElementById('menus').append(panel);
  const backlinks = control('details', 'note-backlinks'), summary = control('summary'), entries = control('div');
  backlinks.append(summary, entries);
  backlinks.hidden = true;
  backlinks.ontoggle = () => {
    if (backlinks.open && getSession()) post({ type: 'backlinks', token: getSession().token });
  };
  document.getElementById('canvas').after(backlinks);
  let request = 0, context, rows = [], index = 0, timer, dismissed;

  function close(remember = false) {
    if (remember) dismissed = context?.key;
    clearTimeout(timer);
    panel.hidden = true;
    context = undefined; rows = [];
  }

  function update() {
    const editor = getEditor(), session = getSession();
    if (!editor?.isEditable || !session || busy() || !editor.view.hasFocus()) { close(); return; }
    const { selection } = editor.state, { $from } = selection;
    if (context?.manual && context.doc === editor.state.doc) return;
    if (!selection.empty || !$from.parent.isTextblock || $from.parent.type.spec.code) { close(); return; }
    const prefix = $from.parent.textBetween(0, $from.parentOffset, '', '\ufffc');
    const link = prefix.match(/(?:\[\[|【【)([^\[\]【】\n]{0,64})$/u);
    const allowTokens = $from.parent.type.name !== 'noteTitle';
    const task = taskMode() ? taskCompletion(prefix) : null;
    const tag = allowTokens && !taskMode() && prefix.match(/(?:^|\s)(#[\p{L}\p{M}\p{N}_/-]{0,36})$/u);
    const date = allowTokens && !taskMode() && prefix.match(/(?:^|\s)(@[\p{Script=Han}]{0,3})$/u);
    const dateQuery = date ? date[1].slice(1) : '';
    const dates = date ? dateChoices().filter(item => item.title.startsWith(dateQuery)) : [];
    const match = link?.[0] ?? task?.marker ?? tag?.[1] ?? (dates.length ? date[1] : undefined);
    if (!match) { close(); dismissed = undefined; return; }
    const from = selection.from - match.length;
    if (!link && ['link', 'code'].some(name => editor.schema.marks[name] &&
        editor.state.doc.rangeHasMark(from, selection.from, editor.schema.marks[name]))) { close(); return; }
    const key = selection.from + ':' + match;
    if (context?.key === key || dismissed === key) return;
    clearTimeout(timer);
    const id = ++request;
    const kind = link ? 'link' : task?.kind ?? (tag ? 'tag' : 'date');
    const query = link ? link[1] : task?.query ?? (tag ? tag[1].slice(1) : dateQuery);
    context = { key, id, from, to: selection.from, token: session.token, kind, query, doc: editor.state.doc };
    if (kind === 'date') render(dates);
    else timer = setTimeout(() => post({ type: { link: 'searchLinks', tag: 'searchTags', taskTag: 'taskTags', taskList: 'taskLists' }[kind],
      token: session.token, request: id, query }), 70);
  }

  function select(i) {
    if (!rows.length) return;
    index = (i + rows.length) % rows.length;
    const options = panel.querySelectorAll('.wiki-option');
    for (const [at, row] of [...options].entries()) row.ariaSelected = String(at === index);
    options[index]?.scrollIntoView({ block: 'nearest' });
  }

  function insert(item) {
    const editor = getEditor();
    if (!item || !context || !editor?.isEditable || busy()) return;
    if (editor.state.doc !== context.doc || (!context.manual && editor.state.selection.from !== context.to)) { close(); return; }
    const { from, to, kind } = context;
    if (kind === 'taskTag' || kind === 'taskList') {
      const { token } = context;
      close();
      if (editor.chain().focus().deleteRange({ from, to }).run()) {
        post({ type: kind === 'taskTag' ? 'taskAddTag' : 'taskMoveList', token, name: item.name });
      }
      return;
    }
    const node = kind === 'link' && resourceLink(item.href)
      ? { type: 'wikiLink', attrs: { href: item.href, title: item.title, kind: item.kind } }
      : kind === 'tag' && tagName(item.name)
        ? { type: 'inlineTag', attrs: { name: tagName(item.name) } }
        : kind === 'date' && readLocalDay(item.date)
          ? { type: 'dateChip', attrs: { date: item.date } } : null;
    if (!node) return;
    close();
    editor.chain().focus().insertContentAt({ from, to }, node).run();
  }

  function receive({ token, request, items }) {
    if (!context || context.token !== token || context.id !== request) return false;
    if (context.kind === 'tag' && tagName(context.query) &&
        !items?.some(item => item.name.toLowerCase() === context.query.toLowerCase())) {
      items = [...(items || []), { name: context.query, create: true }];
    }
    render(items);
    return true;
  }

  function render(items) {
    rows = items || [];
    panel.dataset.kind = context.kind;
    panel.ariaLabel = { link: '链接笔记或任务', tag: '笔记标签', date: '选择日期', taskTag: '任务标签', taskList: '移动到清单' }[context.kind];
    panel.replaceChildren(...rows.map((item, i) => {
      const row = control('button', 'wiki-option');
      row.role = 'option';
      const glyph = control('span', 'inline-icon');
      if (context.kind === 'tag') {
        const dot = control('span', 'wiki-tag-dot');
        tagTint(dot, item.color);
        glyph.append(dot);
      }
      else glyph.innerHTML = icon(context.kind === 'date' ? 'directory:calendar' : context.kind === 'taskTag' ? 'tag' :
        context.kind === 'taskList' ? 'bullet' : item.kind === 'task' ? 'checkList' : 'file');
      const title = control('span', 'wiki-title'); title.textContent = item.title || item.name;
      const where = control('span', 'wiki-location'); where.textContent = item.date || (item.create ? '新建标签' : item.location || '');
      where.hidden = !where.textContent;
      row.append(glyph, title, where);
      row.onmousedown = event => event.preventDefault();
      row.onpointerenter = () => select(i);
      row.onclick = () => insert(item);
      return row;
    }));
    if (context.kind === 'date') {
      const form = control('div', 'note-date-picker');
      const input = control('input');
      input.type = 'date'; input.value = context.current || rows[0]?.date || localDay(new Date()); input.ariaLabel = '选择日期';
      const apply = control('button', 'primary'); apply.textContent = '插入';
      apply.onclick = () => insert({ date: input.value });
      form.onkeydown = event => {
        if (event.key === 'Escape') { event.preventDefault(); close(); getEditor().commands.focus(); }
        if (event.key === 'Enter') { event.preventDefault(); apply.click(); }
      };
      form.append(input, apply);
      panel.append(form);
    }
    if (!rows.length) {
      const empty = control('p'); empty.textContent = { tag: '输入标签名称', taskTag: '找不到匹配的标签',
        taskList: '找不到匹配的清单', link: '找不到相关笔记或任务' }[context.kind] || '';
      panel.append(empty);
    }
    placePopover(panel, context.anchor || getEditor().view.coordsAtPos(context.to));
    select(0);
  }

  function openDate(from, to, current, anchor) {
    const editor = getEditor(), session = getSession();
    if (!session || !editor?.isEditable || busy()) return;
    close();
    context = { from, to, kind: 'date', manual: true, token: session.token, doc: editor.state.doc, current, anchor };
    render(dateChoices());
  }

  function keyDown(event) {
    if (!context || panel.hidden || event.isComposing || busy()) return false;
    if (event.key === 'Escape') { close(true); return true; }
    if (event.key === 'ArrowUp' || event.key === 'ArrowDown') {
      select(index + (event.key === 'ArrowDown' ? 1 : -1)); return true;
    }
    if (event.key === 'Enter' && rows.length) { insert(rows[index]); return true; }
    return false;
  }

  function offerBookmark(view, raw) {
    const href = webLink(raw);
    const { $from, empty } = view.state.selection;
    if (!href || !empty || $from.parent.type.name !== 'paragraph' || $from.parent.content.size || /\s/.test(raw)) return false;
    const pos = $from.before(), blockID = $from.parent.attrs.id;
    const { schema } = view.state;
    view.dispatch(view.state.tr.replaceSelectionWith(schema.text(raw, [schema.marks.link.create({ href })])));
    const bar = control('div', 'panel bookmark-choice');
    document.querySelector('.bookmark-choice')?.remove();
    const plain = control('button', 'quiet');
    plain.textContent = '保持链接'; plain.onclick = () => bar.remove();
    const card = control('button', 'primary');
    card.textContent = '转为书签卡片';
    card.onclick = () => {
      const node = view.state.doc.nodeAt(pos);
      if (node?.attrs.id === blockID && node.textContent === raw && getEditor().isEditable) {
        const bookmark = schema.nodes.bookmark.create({ href });
        view.dispatch(view.state.tr.replaceWith(pos, pos + node.nodeSize, bookmark));
      }
      bar.remove();
    };
    bar.append(plain, card);
    document.getElementById('menus').append(bar);
    placePopover(bar, view.coordsAtPos(pos + 1));
    return true;
  }

  function showBacklinks({ token, items }) {
    if (getSession()?.token !== token) return;
    backlinks.hidden = !items?.length;
    summary.textContent = '被引用（' + (items?.length || 0) + '）';
    entries.replaceChildren(...(items || []).map(item => {
      const button = control('button', 'backlink-row');
      const glyph = control('span', 'inline-icon'); glyph.innerHTML = icon(item.kind === 'task' ? 'checkList' : 'file');
      button.append(glyph, document.createTextNode(item.title));
      if (item.location) button.ariaLabel = item.title + '，' + item.location;
      button.onclick = () => post({ type: 'openLink', url: item.href });
      return button;
    }));
  }

  document.addEventListener('pointerdown', event => {
    if (!panel.contains(event.target)) close();
    const chooser = document.querySelector('.bookmark-choice');
    if (chooser && !chooser.contains(event.target)) chooser.remove();
  });

  return { update, receive, keyDown, openDate, offerBookmark, showBacklinks, resetSuggestions: () => close(),
    reset() { close(); dismissed = undefined; backlinks.hidden = true; document.querySelector('.bookmark-choice')?.remove(); },
  };
}
