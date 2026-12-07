import { NodeSelection, TextSelection } from '@tiptap/pm/state';
import { Fragment, Slice } from '@tiptap/pm/model';
import { CellSelection, cellAround, findTable, rowIsHeader, TableMap } from '@tiptap/pm/tables';
import { control } from './blocks.js';
import { icon, iconButton, colorIndicator } from './icons.js';
import { createPopoverSelect, closePopover, placePopover, repositionPopover } from './popover-select.js';
import { tones, defaultHighlightHex, normalizeHex } from './colors.js';
import { createColorPalette } from './color-palette.js';
import { bodyStart, canConvert, clearFormatting, convertBlock, currentBlock, currentParagraphStyle, editorIndent, reorderBlock, setParagraphStyle } from './editing.js';
import { columnLayout } from './columns.js';
import { applyBlockBatch, attachBlockMarquee, moveSelectedBlocks, selectBlocks, selectedBlocks, toggleBlock } from './multi-select.js';
import { taskCommands, taskSlashFormats } from './task-editing.js';

const basic = '基础块', media = '媒体与图表', advanced = '高级结构';
const formats = [
  ['正文', 'paragraph text wenben', 'paragraph', 'paragraph', chain => chain.setParagraph(), basic],
  ...[1, 2, 3, 4, 5, 6].map(level => ['标题 ' + level, 'heading h' + level + ' biaoti', level < 4 ? 'h' + level : 'heading',
    'h' + level, chain => chain.setHeading({ level }), basic, '#'.repeat(level)]),
  ['无序列表', 'bullet list wulie', 'bullet', 'bulletList', chain => chain.toggleBulletList(), basic, '-'],
  ['有序列表', 'ordered numbered list', 'ordered', 'orderedList', chain => chain.toggleOrderedList(), basic, '1.'],
  ['检查项', 'task checklist todo jiancha', 'checkList', 'taskList', chain => chain.toggleTaskList(), basic, '[ ]'],
  ['引用', 'quote yinyong', 'quote', 'blockquote', chain => chain.toggleBlockquote(), basic, '>'],
  ['表格', 'table biaoge', 'table', 'table', chain => chain.insertTable({ rows: 3, cols: 3, withHeaderRow: true }), basic],
  ['图片', 'image picture photo tupian', 'image', 'imageBlock', null, media],
  ['文件', 'file attachment wenjian', 'file', 'fileCard', null, media],
  ['代码块', 'code fence daima', 'code', 'codeBlock', chain => chain.setCodeBlock(), media, String.fromCharCode(96).repeat(3)],
  ['Mermaid 图表', 'mermaid diagram flowchart', 'diagram', 'mermaid', chain => chain.setCodeBlock({ language: 'mermaid' }), media],
  ['轮播', 'carousel slides', 'carousel', 'carousel', chain => chain.setCodeBlock({ language: 'carousel' }), media],
  ['公式', 'math equation latex gongshi', 'math', 'mathBlock', chain => chain.insertContent({ type: 'mathBlock' }), media, '$$'],
  ['日期', 'date riqi', 'directory:calendar', 'dateChip', null, advanced, '@今天'],
  ['分割线', 'divider rule', 'divider', 'horizontalRule', chain => chain.setHorizontalRule(), advanced, '---'],
  ['两栏布局', '分栏 两栏 columns two', 'split', 'twoColumns', chain => chain.insertContent(columnLayout(2)), advanced],
  ['三栏布局', '分栏 三栏 columns three', 'split', 'threeColumns', chain => chain.insertContent(columnLayout(3)), advanced],
  ['提示卡片', 'callout note tip alert warning', 'note', 'callout', chain => chain.insertContent({ type: 'callout', content: [{ type: 'paragraph' }] }), advanced, '> [!NOTE]'],
  ['折叠块', 'toggle details zhedie', 'chevronRight', 'toggle', chain => chain.insertContent({ type: 'toggle', content: [{ type: 'paragraph' }] }), advanced, '>>>'],
];
const flowTypes = new Set(['paragraph', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'bulletList', 'orderedList', 'taskList', 'blockquote', 'codeBlock']);
const blockTypes = new Set([...flowTypes, 'callout', 'toggle']);
const inlineMarks = {
  bold: 'toggleBold', italic: 'toggleItalic', underline: 'toggleUnderline',
  strike: 'toggleStrike', code: 'toggleCode',
};
const activeFormats = [...Object.keys(inlineMarks), 'link', 'bulletList', 'orderedList', 'taskList', 'blockquote'];
const insertMoreIDs = new Set(['callout', 'toggle', 'codeBlock', 'horizontalRule', 'fileCard', 'dateChip', 'mermaid', 'mathBlock', 'carousel', 'twoColumns', 'threeColumns']);
const typeOptions = allowed => formats.filter(row => allowed.has(row[3]))
  .map(([label, keywords, icon, value, , group]) => ({ label, keywords, icon, value, group }));
const hasBlockHandle = node => ['table', 'codeBlock', 'callout', 'toggle', 'columns'].includes(node.type.name);
const blockType = node => node?.type.name === 'heading' ? 'h' + node.attrs.level : node?.type.name;
const aiOptions = [
  { value: 'polish', label: '润色', icon: 'sparkles' }, { value: 'shorten', label: '精简', icon: 'sparkles' },
  { value: 'expand', label: '扩写', icon: 'sparkles' }, { value: 'translate', label: '翻译', icon: 'sparkles' },
  { value: 'extract', label: '改写为待办清单', icon: 'checkList' },
];

function menuButton(className, label, content, action, tip = label) {
  const button = control('button', className, tip);
  button.ariaLabel = label;
  if (content.startsWith('<')) button.innerHTML = content;
  else button.textContent = content;
  button.addEventListener('click', action);
  return button;
}

const place = (panel, anchor, side) => placePopover(panel, anchor, side === 'above');

function preventFocusLoss(container) {
  container.addEventListener('mousedown', event => {
    if (event.target.closest('button:not([draggable="true"])')) event.preventDefault();
  });
}

function activeColumn(state) {
  const { selection } = state;
  const cell = selection.$headCell ?? cellAround(selection.$head);
  const table = cell && findTable(cell);
  if (!table) return;
  const map = TableMap.get(table.node);
  const column = map.colCount(cell.pos - table.start);
  const cells = new Set();
  for (let row = 0; row < map.height; row++) cells.add(map.map[row * map.width + column]);
  return { table, cells };
}

function setColumnAlignment(editor, alignment) {
  const column = activeColumn(editor.state);
  if (!column) return;
  const { table, cells } = column;
  const tr = editor.state.tr;
  for (const cellPos of cells) {
    const cell = table.node.nodeAt(cellPos);
    tr.setNodeMarkup(table.start + cellPos, undefined, { ...cell.attrs, align: alignment });
  }
  editor.view.dispatch(tr);
  editor.commands.focus();
}

export function createMenus({ busy, noteActions, taskMode, allowsAI, taskCommand, importImage, importFiles, openLink, blockLink, aiSelection, createTasks, insertDate,
  copySelection, copyText, copyMarkdown, pastePlain, onRecentColors, refreshBubble, nativeToolbar, onFormatState,
  toolbar = document.getElementById('format-bar') }) {
  const surface = document.getElementById('menus');
  const page = document.getElementById('page');
  const colors = createColorPalette(surface, onRecentColors);
  const bubble = control('div', 'panel format-bubble');
  bubble.ariaLabel = '选区格式';
  const slash = control('div', 'panel slash-menu');
  const slashList = control('div', 'slash-options');
  slash.append(slashList);
  slash.role = 'listbox';
  slash.ariaLabel = '插入块';
  const blockMenu = control('div', 'panel block-menu');
  const contextMenu = control('div', 'panel note-context-menu');
  contextMenu.ariaLabel = '笔记操作';
  contextMenu.tabIndex = -1;
  const batch = control('div', 'panel note-batch-tools');
  batch.ariaLabel = '多块操作';
  const table = control('div', 'panel table-tools');
  table.ariaLabel = '表格操作';
  const handle = control('div', 'block-handle');
  const drag = iconButton('grip', '拖动或编辑块', toggleBlockMenu);
  const indicator = control('div', 'block-drop-indicator');
  indicator.hidden = true;
  const rowEdge = iconButton('plus', '末尾添加一行', () => appendTable(false), 'table-edge row-edge');
  const columnEdge = iconButton('plus', '末尾添加一列', () => appendTable(true), 'table-edge column-edge');
  const rowSelect = iconButton('left', '选中整行', () => selectTableEdge(false), 'table-select-edge table-row-select');
  const columnSelect = iconButton('center', '选中整列', () => selectTableEdge(true), 'table-select-edge table-column-select');
  for (const button of [rowSelect, columnSelect]) {
    button.hidden = true;
    preventFocusLoss(button);
    surface.append(button);
  }
  rowEdge.hidden = columnEdge.hidden = true;
  surface.append(indicator, rowEdge, columnEdge);
  preventFocusLoss(surface);
  drag.draggable = true;
  handle.append(drag);
  surface.append(bubble, slash, blockMenu, contextMenu, batch, table, handle);
  for (const el of [slash, blockMenu, contextMenu, batch, table, handle]) el.hidden = true;
  for (const el of [bubble, slash, blockMenu, table, handle]) preventFocusLoss(el);

  let editor, activeBlock, currentSlash, dismissed, selectionIndex = 0, slashRows = [];
  let pointerSelecting = false;
  let frame, dragPosition, dropPosition, dragDocument, hoveredTable, hoveredCell, hoverFrame;
  let activeBlockMenu;
  let tableControlsState;

  function chain() { return editor.chain().focus(); }

  const ai = createPopoverSelect({ label: 'AI 写作', className: 'bubble-ai', triggerIcon: 'sparkles',
    options: aiOptions, onSelect: value => aiSelection?.(value) });
  ai.button.classList.add('ai-writing-trigger');
  bubble.append(ai.button);
  bubble.append(iconButton('checkList', '转为待办（⌥⌘T）', createTasks, 'icon create-tasks'));
  const bubbleSep = control('span', 'bubble-sep');
  bubble.append(bubbleSep);

  for (const [label, tip, symbol, run] of [
    ['粗体', '粗体（⌘B）', 'bold', c => c.toggleBold()],
    ['斜体', '斜体（⌘I）', 'italic', c => c.toggleItalic()],
    ['行内代码', '行内代码（⌘E）', 'code', c => c.toggleCode()],
  ]) {
    const button = iconButton(symbol, label, () => { run(chain()).run(); updateFormatStates(); }, 'icon mark-' + symbol, tip);
    button.dataset.mark = symbol;
    bubble.append(button);
  }
  const bubbleInk = menuButton('icon bubble-ink', '文字颜色', '', () => {
    const attrs = editor.getAttributes('textStyle');
    colors.open(bubbleInk.getBoundingClientRect(), [{
      axis: 'ink',
      label: '文字颜色',
      allowHex: true,
      currentTone: attrs?.tone || null,
      currentHex: !attrs?.tone ? normalizeHex(attrs?.color) : null,
      apply(choice) {
        if (editor.isEditable && !busy()) applyInk(choice);
        updateFormatStates();
      },
    }], { name: 'bubble-ink', recentActions: true });
  }, '文字颜色');
  bubbleInk.innerHTML = colorIndicator('ink');
  bubbleInk.dataset.mark = 'textStyle';
  const bubbleHighlight = menuButton('icon bubble-highlight', '背景高亮', '',
    () => palette(bubbleHighlight, 'background', applyHighlight), '背景高亮（⌥⌘H）');
  bubbleHighlight.innerHTML = colorIndicator('highlight');
  bubbleHighlight.dataset.mark = 'highlight';
  const bubbleLink = iconButton('link', '添加链接', () => editLink(), 'icon', '添加链接（⌥⌘K）');
  bubbleLink.dataset.mark = 'link';
  bubble.append(bubbleInk, bubbleHighlight, bubbleLink);

  function runBatch(action, value) {
    if (!busy()) applyBlockBatch(editor.view, action, value);
    syncBatch();
  }
  const batchCount = control('span', 'note-batch-count');
  const batchGrip = iconButton('grip', '拖动所选块');
  batchGrip.draggable = true;
  batchGrip.addEventListener('dragstart', event => {
    const first = selectedBlocks(editor.state)[0];
    if (first) startBlockDrag(event, { ...first, element: editor.view.nodeDOM(first.pos) });
  });
  batchGrip.addEventListener('dragend', endBlockDrag);
  const batchColor = iconButton('color', '批量设置块背景色', () => {
    const choices = new Set(selectedBlocks(editor.state).filter(({ node }) => Object.hasOwn(node.attrs, 'bg'))
      .map(({ node }) => node.attrs.bg ?? null));
    palette(batchColor, 'batch', tone => runBatch('background', tone), choices.size === 1 ? choices.values().next().value : undefined);
  });
  const batchWrap = createPopoverSelect({ label: '收进', triggerIcon: 'folder', triggerLabel: '收进',
    options: [
      { value: 'toggle', label: '折叠块', icon: 'chevronRight' },
      { value: 'callout', label: '提示卡片', icon: 'note' },
      { value: 'blockquote', label: '引用', icon: 'quote' },
    ], onSelect: value => runBatch(value),
  });
  batch.append(batchGrip, batchCount, batchColor, batchWrap.button,
    iconButton('copy', '复制所选块', () => copyMarkdown(selectedBlocks(editor.state).map(block => block.node))),
    iconButton('trash', '删除所选块（⌫）', () => runBatch('delete')));
  attachBlockMarquee({ page, getEditor: () => editor, busy, changed: syncBatch });

  function syncBatch() {
    if (!editor?.isEditable || busy()) { batch.hidden = true; return; }
    const blocks = selectedBlocks(editor.state);
    if (!blocks.length) { batch.hidden = true; return; }
    const top = toolbarBottom();
    let anchor;
    for (const { pos } of blocks) {
      const rect = editor.view.nodeDOM(pos)?.getBoundingClientRect();
      if (rect && rect.bottom > top && rect.top < innerHeight) { anchor = rect; break; }
    }
    if (!anchor) { batch.hidden = true; return; }
    batchCount.textContent = blocks.length + ' 块';
    batchColor.disabled = !blocks.some(block => Object.hasOwn(block.node.attrs, 'bg'));
    place(batch, { left: Math.max(anchor.left, anchor.right - 214), top: anchor.top, bottom: anchor.top }, 'above');
  }

  function normalizeLinkHref(raw) {
    const trimmed = raw.trim();
    if (!trimmed) return '';
    if (/^(?:https?:\/\/|mailto:|file:\/\/\/|workfollow:)/i.test(trimmed)) return trimmed;
    if (/^[\w.-]+\.[a-z]{2,}(?:[/:?#].*)?$/i.test(trimmed)) return 'https://' + trimmed;
    return null;
  }

  function editLink(anchorRect, explicitRange) {
    if (!editor.isEditable) return;
    surface.querySelector('.link-popover')?.remove();
    const selection = explicitRange ?? editor.state.selection;
    const existingHref = editor.getAttributes('link').href || '';
    const form = control('form', 'panel link-popover');
    const glyph = control('span', 'link-prefix');
    glyph.innerHTML = icon('link');
    const field = control('input');
    field.value = existingHref;
    field.placeholder = 'https://…';
    field.ariaLabel = '链接地址';
    const apply = control('button', 'primary');
    apply.type = 'submit';
    apply.textContent = '应用';
    form.append(glyph, field, apply);
    const close = () => form.remove();
    if (existingHref) {
      const removeBtn = iconButton('trash', '移除链接', () => {
        chain().setTextSelection({ from: selection.from, to: selection.to }).unsetLink().run();
        close();
      }, 'icon danger', '移除链接');
      removeBtn.type = 'button';
      form.append(removeBtn);
    }
    surface.append(form);
    place(form, anchorRect || bubble.getBoundingClientRect());
    form.addEventListener('submit', event => {
      event.preventDefault();
      const normalized = normalizeLinkHref(field.value);
      const focused = chain().setTextSelection({ from: selection.from, to: selection.to });
      if (normalized === '') focused.unsetLink().run();
      else if (normalized) focused.setLink({ href: normalized }).run();
      else { field.setCustomValidity('请输入有效的链接地址'); field.reportValidity(); return; }
      close();
    });
    field.addEventListener('input', () => field.setCustomValidity(''));
    form.addEventListener('focusout', event => { if (!form.contains(event.relatedTarget)) close(); });
    form.addEventListener('keydown', event => { if (event.key === 'Escape') { close(); editor.commands.focus(); } });
    field.focus();
    field.select();
  }

  function showLinkBar(linkEl) {
    surface.querySelector('.link-bar')?.remove();
    const href = linkEl.getAttribute('href') || '';
    if (!href) return;
    const bar = control('div', 'panel link-bar');
    const prefix = control('span', 'link-prefix');
    prefix.innerHTML = icon('link');
    const urlLabel = control('span', 'link-bar-url');
    urlLabel.textContent = href;
    urlLabel.title = href;
    const sep = control('span', 'bubble-sep');
    const openBtn = menuButton('quiet', '打开链接', '打开', () => {
      bar.remove();
      openLink?.(href);
    }, '打开链接');
    const copyBtn = iconButton('copy', '复制链接', () => {
      copyText?.(href);
      copyBtn.innerHTML = icon('check');
      copyBtn.setAttribute('aria-pressed', 'true');
      setTimeout(() => {
        if (!copyBtn.isConnected) return;
        copyBtn.innerHTML = icon('copy');
        copyBtn.removeAttribute('aria-pressed');
      }, 1000);
    }, 'icon', '复制链接');
    const editBtn = menuButton('quiet', '编辑链接', '编辑', () => {
      const rect = bar.getBoundingClientRect();
      bar.remove();
      try {
        const pos = editor.view.posAtDOM(linkEl, 0);
        editor.chain().focus().setTextSelection(pos + 1).extendMarkRange('link').run();
        editLink(rect, editor.state.selection);
      } catch { editLink(rect); }
    }, '编辑链接');
    const unlinkBtn = iconButton('trash', '移除链接', () => {
      bar.remove();
      try {
        const pos = editor.view.posAtDOM(linkEl, 0);
        editor.chain().focus().setTextSelection(pos + 1).extendMarkRange('link').unsetLink().run();
      } catch { chain().unsetLink().run(); }
    }, 'icon danger', '移除链接');
    bar.append(prefix, urlLabel, sep, openBtn, copyBtn, editBtn, unlinkBtn);
    preventFocusLoss(bar);
    surface.append(bar);
    place(bar, linkEl.getBoundingClientRect());
  }

  function palette(trigger, name, apply, current) {
    const isHighlight = name === 'background';
    const hl = isHighlight ? editor.getAttributes('highlight') : null;
    colors.open(trigger.getBoundingClientRect(), [{
      axis: isHighlight ? 'highlight' : 'background',
      label: isHighlight ? '背景高亮' : '背景色',
      allowHex: isHighlight,
      currentTone: isHighlight ? hl?.tone || null : current,
      currentHex: isHighlight && !hl?.tone ? normalizeHex(hl?.color) : null,
      apply(choice) {
        if (editor.isEditable && !busy()) apply(isHighlight ? choice : (choice?.tone ?? null));
        updateFormatStates();
      },
    }], { name, recentActions: isHighlight });
  }

  function applyInk(choice) {
    if (!choice) return chain().unsetMark('textStyle').run();
    const tone = typeof choice === 'string' ? choice : choice.tone;
    if (tone && tones[tone]) return chain().setMark('textStyle', { color: tones[tone].ink, tone }).run();
    const hex = normalizeHex(choice.hex);
    return hex ? chain().setMark('textStyle', { color: hex, tone: null }).run() : chain().unsetMark('textStyle').run();
  }

  function applyHighlight(choice) {
    if (!choice) return chain().unsetHighlight().run();
    const tone = typeof choice === 'string' ? choice : choice.tone;
    if (tone && tones[tone]) return chain().setHighlight({ color: tones[tone].fill, tone }).run();
    const hex = normalizeHex(choice.hex);
    return hex ? chain().setHighlight({ color: hex, tone: null }).run() : chain().unsetHighlight().run();
  }
  const alignable = node => ['paragraph', 'heading', 'noteTitle'].includes(node.type.name);

  function inlineCommand(name) {
    if (!editor?.isEditable || busy() || !editor.view.hasFocus()) return false;
    const { $from, to } = editor.state.selection;
    if ($from.parent.type.spec.code || $from.parent.type.name === 'noteTitle') return false;
    if (name === 'toggleStrike') return chain().toggleStrike().run();
    if (name === 'toggleHighlight') {
      return applyHighlight(editor.isActive('highlight') ? null : colors.latestHighlight ?? { tone: 'amber' });
    }
    if (name === 'addLink') {
      editLink(editor.view.coordsAtPos(to));
      return true;
    }
    return false;
  }

  function clearStyle() {
    if (editor?.isEditable && !busy()) clearFormatting(editor.view);
    updateFormatStates();
  }

  function alignSelection(value) {
    if (!editor.isEditable || busy()) return;
    const { state, view } = editor;
    const { from, to, $from, empty } = state.selection;
    const tr = state.tr;
    const align = value === 'left' ? null : value;
    const set = (node, pos) => {
      if (alignable(node) && node.attrs.align !== align) tr.setNodeMarkup(pos, undefined, { ...node.attrs, align });
    };
    if (empty && $from.depth) set($from.parent, $from.before());
    else if (!empty) state.doc.nodesBetween(from, to, set);
    if (tr.docChanged) view.dispatch(tr);
    view.focus();
    updateFormatStates();
  }

  function runFormatItem(item, range) {
    if (!item || !editor?.isEditable || busy()) return;
    if (item[3] === 'dateChip') {
      const { from, to } = range ?? editor.state.selection;
      insertDate(from, to);
      return;
    }
    const action = chain();
    if (range && range.from !== range.to) action.deleteRange(range);
    if (taskMode() && taskCommands.includes(item)) {
      action.run(); taskCommand(item[3]);
      return;
    }
    if (item[4]) {
      item[4](action).run();
      if (item[0] === '公式') {
        requestAnimationFrame(() => {
          const buttons = editor.view.dom.querySelectorAll('.note-math-block .formula-button');
          const empty = [...buttons].findLast(btn => btn.textContent === '输入公式');
          empty?.click();
        });
      }
    } else {
      action.run();
      (item[3] === 'fileCard' ? importFiles : importImage)?.(editor.state.selection.from);
    }
    updateFormatStates();
  }

  function runFormatById(id) {
    if (!editor?.isEditable || busy() || editor.state.selection.$from.parent.type.name === 'noteTitle') return;
    const taskItem = taskMode() ? taskCommands.find(row => row[3] === id) : null;
    runFormatItem(taskItem || formats.find(row => row[3] === id));
  }

  function toolbarAction({ action, value, axis, choice, recents }) {
    if (!editor?.isEditable || busy()) return;
    const { view } = editor;
    const { selection } = view.state;
    const { $from } = selection;
    view.focus();
    if (action === 'undo' || action === 'redo') editor.commands[action]();
    else if (action === 'align' && ['left', 'center', 'right'].includes(value)) alignSelection(value);
    else if ($from.parent.type.name !== 'noteTitle') {
      if (action === 'paragraph' && blockTypes.has(value)) setParagraphStyle(view, value);
      else if (!$from.parent.type.spec.code) {
        if (action === 'mark' && Object.hasOwn(inlineMarks, value)) chain()[inlineMarks[value]]().run();
        else if (action === 'link') inlineCommand('addLink');
        else if (action === 'clear') clearFormatting(view);
        else if (action === 'indent' && (value === 1 || value === -1) && !findTable($from)) editorIndent(view, value);
        else if (action === 'insert') runFormatById(value);
        else if (action === 'color' && (axis === 'ink' || axis === 'highlight')) {
          colors.restore(recents);
          const applied = axis === 'ink' ? applyInk(choice) : applyHighlight(choice);
          if (applied && choice) colors.remember(axis, choice);
        }
      }
    }
    updateFormatStates();
  }

  let toolbarControls;
  if (toolbar) {
    preventFocusLoss(toolbar);
    const group = () => control('div', 'format-bar-group');
    const sep = () => control('span', 'format-bar-sep');
    const historyGroup = group();
    const undoBtn = iconButton('undo', '撤销', () => { chain().undo().run(); updateFormatStates(); }, 'icon toolbar-undo', '撤销（⌘Z）');
    const redoBtn = iconButton('redo', '重做', () => { chain().redo().run(); updateFormatStates(); }, 'icon toolbar-redo', '重做（⇧⌘Z）');
    historyGroup.append(undoBtn, redoBtn);

    const blockGroup = group();
    const toolbarBlockSwitch = createPopoverSelect({
      label: '段落样式', className: 'toolbar-block-type', options: typeOptions(blockTypes),
      onSelect(value) {
        if (editor.isEditable && !busy()) setParagraphStyle(editor.view, value);
        updateFormatStates();
      },
    });
    blockGroup.append(toolbarBlockSwitch.button);

    const textGroup = group();
    const markButtons = [
      ['粗体', '粗体（⌘B）', 'bold', c => c.toggleBold()],
      ['斜体', '斜体（⌘I）', 'italic', c => c.toggleItalic()],
      ['下划线', '下划线（⌘U）', 'underline', c => c.toggleUnderline()],
      ['删除线', '删除线（⇧⌘X）', 'strike', c => c.toggleStrike()],
      ['行内代码', '行内代码（⌘E）', 'code', c => c.toggleCode()],
    ].map(([label, tip, symbol, run]) => {
      const btn = iconButton(symbol, label, () => { run(chain()).run(); updateFormatStates(); }, 'icon mark-' + symbol, tip);
      btn.dataset.mark = symbol;
      return btn;
    });
    const toolbarColor = menuButton('icon toolbar-color', '文字颜色', '', () => {
      const attrs = editor.getAttributes('textStyle');
      colors.open(toolbarColor.getBoundingClientRect(), [{
        axis: 'ink',
        label: '文字颜色',
        allowHex: true,
        currentTone: attrs?.tone || null,
        currentHex: !attrs?.tone ? normalizeHex(attrs?.color) : null,
        apply(choice) { if (editor.isEditable && !busy()) applyInk(choice); updateFormatStates(); },
      }], { name: 'toolbar-color', recentActions: true });
    });
    toolbarColor.innerHTML = colorIndicator('ink');
    toolbarColor.ariaHasPopup = 'true';
    const toolbarHighlight = menuButton('icon toolbar-highlight', '背景高亮', '', () => {
      const attrs = editor.getAttributes('highlight');
      colors.open(toolbarHighlight.getBoundingClientRect(), [{
        axis: 'highlight',
        label: '背景高亮',
        allowHex: true,
        currentTone: attrs?.tone || null,
        currentHex: !attrs?.tone ? normalizeHex(attrs?.color) : null,
        apply(choice) { if (editor.isEditable && !busy()) applyHighlight(choice); updateFormatStates(); },
      }], { name: 'toolbar-highlight', recentActions: true });
    }, '背景高亮（⌥⌘H）');
    toolbarHighlight.innerHTML = colorIndicator('highlight');
    toolbarHighlight.ariaHasPopup = 'true';
    const clearFormatBtn = iconButton('clearFormat', '清除格式', clearStyle, 'icon toolbar-clear');
    textGroup.append(...markButtons, toolbarColor, toolbarHighlight, clearFormatBtn);

    const listGroup = group();
    const listButtons = [
      ['无序列表', '无序列表（⇧⌘8）', 'bullet', 'bulletList', c => c.toggleBulletList()],
      ['有序列表', '有序列表（⇧⌘7）', 'ordered', 'orderedList', c => c.toggleOrderedList()],
      ['检查项', '检查项（⇧⌘9）', 'checkList', 'taskList', c => c.toggleTaskList()],
    ].map(([label, tip, symbol, nodeName, run]) => {
      const btn = iconButton(symbol, label, () => { run(chain()).run(); updateFormatStates(); }, 'icon', tip);
      btn.dataset.node = nodeName;
      return btn;
    });
    const alignment = createPopoverSelect({ label: '段落对齐', className: 'toolbar-alignment', iconOnly: true,
      options: [['left', '左对齐'], ['center', '居中对齐'], ['right', '右对齐']]
        .map(([value, label]) => ({ value, label, icon: value })),
      onSelect: alignSelection,
    });
    const indent = createPopoverSelect({ label: '缩进', className: 'toolbar-indent', iconOnly: true, triggerIcon: 'indent',
      options: [
        { value: 'in', label: '增加缩进', icon: 'indent', shortcut: 'Tab' },
        { value: 'out', label: '减少缩进', icon: 'outdent', shortcut: '⇧Tab' },
      ],
      onSelect(value) {
        if (!editor.isEditable || busy()) return;
        editorIndent(editor.view, value === 'in' ? 1 : -1);
        editor.view.focus();
      },
    });
    listGroup.append(...listButtons, alignment.button, indent.button);

    const insertGroup = group();
    const quoteBtn = iconButton('quote', '引用', () => { chain().toggleBlockquote().run(); updateFormatStates(); }, 'icon');
    quoteBtn.dataset.node = 'blockquote';
    const tableBtn = iconButton('table', '插入表格', () => runFormatById('table'), 'icon toolbar-table');
    const imageBtn = iconButton('image', '插入图片', () => runFormatById('imageBlock'), 'icon toolbar-image');
    const linkBtn = iconButton('link', '添加链接', () => editLink(linkBtn.getBoundingClientRect()), 'icon toolbar-link', '添加链接（⌥⌘K）');
    linkBtn.dataset.mark = 'link';
    const insertMore = createPopoverSelect({
      label: '插入块', className: 'toolbar-insert', triggerIcon: 'plus', triggerLabel: '插入',
      options: () => typeOptions(insertMoreIDs).filter(item => noteActions() || item.value !== 'dateChip')
        .map(item => ({ ...item, section: item.group === media ? media : '结构块' }))
        .sort((a, b) => Number(a.section === media) - Number(b.section === media)),
      onSelect: value => runFormatById(value),
    });
    insertGroup.append(quoteBtn, tableBtn, imageBtn, linkBtn, insertMore.button);

    toolbar.replaceChildren(historyGroup, sep(), blockGroup, sep(), textGroup, sep(), listGroup, sep(), insertGroup);
    toolbarControls = {
      undoBtn, redoBtn, toolbarBlockSwitch, markButtons, toolbarColor, toolbarHighlight, alignment, indent,
      clearFormatBtn, listButtons, quoteBtn, tableBtn, imageBtn, linkBtn, insertMore,
    };
    const updateOverflow = () => {
      const overflow = toolbar.scrollWidth - toolbar.clientWidth;
      toolbar.toggleAttribute('data-scroll-left', toolbar.scrollLeft > 1);
      toolbar.toggleAttribute('data-scroll-right', overflow - toolbar.scrollLeft > 1);
    };
    const barSize = new ResizeObserver(updateOverflow);
    barSize.observe(toolbar);
    toolbar.addEventListener('scroll', updateOverflow, { passive: true });
  }

  for (const [symbol, label, command] of [
    ['addRow', '上方插入行', 'addRowBefore'], ['addRow', '下方插入行', 'addRowAfter'],
    ['addColumn', '左侧插入列', 'addColumnBefore'], ['addColumn', '右侧插入列', 'addColumnAfter'],
    ['deleteRow', '删除当前行', 'deleteRow'], ['deleteColumn', '删除当前列', 'deleteColumn'],
  ]) {
    const button = iconButton(symbol, label, () => chain()[command]().run());
    button.dataset.variant = command;
    table.append(button);
  }
  const tableSeparator = () => control('span', 'bubble-sep');
  table.append(tableSeparator());
  const columnAlignments = new Map([['left', '列居左'], ['center', '列居中'], ['right', '列居右']]
    .map(([alignment, label]) => [alignment, iconButton(alignment, label, () => setColumnAlignment(editor, alignment))]));
  table.append(...columnAlignments.values(), tableSeparator());
  const header = iconButton('table', '切换首行表头', () => chain().toggleHeaderRow().run());
  const cellColor = iconButton('color', '单元格底色', () => {
    const { state } = editor, { selection } = state;
    const cell = selection.$headCell ?? cellAround(selection.$head);
    const tone = cell ? state.doc.nodeAt(cell.pos)?.attrs.backgroundColor : null;
    palette(cellColor, 'cell', value => chain().setCellAttribute('backgroundColor', value).run(), tone || null);
  });
  table.append(header, cellColor, iconButton('merge', '合并或拆分单元格', () => chain().mergeOrSplit().run()),
    tableSeparator(), iconButton('trash', '删除表格', () => chain().deleteTable().run(), 'icon danger'));

  function appendTable(column) {
    const element = hoveredTable;
    if (!element?.isConnected) return;
    const cell = element.querySelector('tr:last-child > :last-child');
    if (!cell) return;
    const start = editor.view.posAtDOM(cell, 0);
    chain().setTextSelection(start + 1)[column ? 'addColumnAfter' : 'addRowAfter']().run();
    cancelAnimationFrame(hoverFrame);
    hoverFrame = requestAnimationFrame(positionTableEdges);
  }

  function positionTableEdges() {
    rowSelect.hidden = columnSelect.hidden = true;
    if (!hoveredTable?.isConnected || !editor.isEditable) { rowEdge.hidden = columnEdge.hidden = true; return; }
    const rect = hoveredTable.getBoundingClientRect();
    const bounds = page.getBoundingClientRect();
    const left = Math.max(rect.left, bounds.left), top = Math.max(rect.top, bounds.top);
    const right = Math.min(rect.right, bounds.right), bottom = Math.min(rect.bottom, bounds.bottom);
    const edgeGap = 4, edgeThickness = 15;
    rowEdge.hidden = rect.bottom + edgeGap + edgeThickness > bounds.bottom || rect.bottom < bounds.top || right <= left;
    columnEdge.hidden = rect.right + edgeGap + edgeThickness > bounds.right || rect.right < bounds.left || bottom <= top;
    Object.assign(rowEdge.style, { left: left + 'px', top: rect.bottom + edgeGap + 'px', width: (right - left) + 'px' });
    Object.assign(columnEdge.style, { left: rect.right + edgeGap + 'px', top: top + 'px', height: (bottom - top) + 'px' });
    if (!hoveredCell?.isConnected || !hoveredTable.contains(hoveredCell)) return;
    const cell = hoveredCell.getBoundingClientRect();
    const rowTop = Math.max(cell.top, bounds.top, toolbarBottom());
    const rowBottom = Math.min(cell.bottom, bounds.bottom);
    const columnLeft = Math.max(cell.left, bounds.left);
    const columnRight = Math.min(cell.right, bounds.right);
    rowSelect.hidden = rowTop >= rowBottom || rect.left - 8 < bounds.left;
    columnSelect.hidden = columnLeft >= columnRight || rect.top - 8 < Math.max(bounds.top, toolbarBottom());
    Object.assign(rowSelect.style, { left: rect.left - 8 + 'px', top: rowTop + 'px', height: rowBottom - rowTop + 'px' });
    Object.assign(columnSelect.style, { top: rect.top - 8 + 'px', left: columnLeft + 'px', width: columnRight - columnLeft + 'px' });
  }

  function selectTableEdge(column) {
    if (!editor?.isEditable || busy() || !hoveredCell?.isConnected) return;
    const { state, view } = editor;
    const cell = cellAround(state.doc.resolve(view.posAtDOM(hoveredCell, 0)));
    if (!cell) return;
    const selection = column ? CellSelection.colSelection(cell) : CellSelection.rowSelection(cell);
    view.dispatch(state.tr.setSelection(selection).setMeta('addToHistory', false));
    view.focus();
  }

  function updateFormatStates() {
    if (!editor) return;
    for (const button of bubble.querySelectorAll('[data-mark]')) button.ariaPressed = String(editor.isActive(button.dataset.mark));
    const native = nativeToolbar();
    if (!toolbarControls && !native) return;
    // Keep the last known toolbar state while IME composition is active so the top formatting bar does not flash gray on every word.
    if (busy()) return;
    const editable = editor.isEditable;
    const { $from } = editor.state.selection;
    const paragraph = currentParagraphStyle(editor.state.selection);
    const inTitle = $from.parent.type.name === 'noteTitle';
    const inCode = !!$from.parent.type.spec.code;
    const bodyEditable = editable && !inTitle;
    const inlineEditable = bodyEditable && !inCode;
    const textAttrs = editor.getAttributes('textStyle') || {};
    const textTone = textAttrs.tone || '';
    const textHex = !textTone ? normalizeHex(textAttrs.color) || '' : '';
    const hlAttrs = editor.getAttributes('highlight') || {};
    const hlTone = hlAttrs.tone || '';
    const hlHex = !hlTone ? normalizeHex(hlAttrs.color) || '' : '';
    const ink = textTone ? { tone: textTone } : textHex ? { hex: textHex } : null;
    const highlight = hlTone ? { tone: hlTone } : hlHex ? { hex: hlHex } : null;
    const inkPreview = ink || colors.latestInk;
    const inkIndicator = !inlineEditable ? '' : inkPreview?.tone ? `var(--ink-${inkPreview.tone})` : inkPreview?.hex || '';
    bubbleInk.ariaPressed = String(inlineEditable && !!ink);
    bubbleInk.dataset.tone = inlineEditable ? inkPreview?.tone || '' : '';
    bubbleInk.dataset.hex = inlineEditable ? inkPreview?.hex || '' : '';
    bubbleInk.style.setProperty('--indicator-color', inkIndicator);
    const hlPreview = highlight || colors.latestHighlight;
    const hlIndicator = !inlineEditable ? '' : hlPreview?.tone ? `var(--tone-${hlPreview.tone})` : hlPreview?.hex || defaultHighlightHex;
    for (const el of [bubbleHighlight, ...(!native && toolbarControls ? [toolbarControls.toolbarHighlight] : [])]) {
      el.dataset.tone = inlineEditable ? hlPreview?.tone || '' : '';
      el.dataset.hex = inlineEditable ? hlPreview?.hex || '' : '';
      el.style.setProperty('--indicator-color', hlIndicator);
    }
    const type = blockTypes.has(paragraph?.format) ? paragraph.format : 'paragraph';
    const align = ['center', 'right'].includes($from.parent.attrs.align) ? $from.parent.attrs.align : 'left';
    const canAlign = editable && alignable($from.parent);
    const canIndent = inlineEditable && !!paragraph && !findTable($from);
    const canUndo = editable && editor.can().undo();
    const canRedo = editable && editor.can().redo();
    if (native) {
      onFormatState({
        paragraph: type, canSetParagraph: bodyEditable && !!paragraph, inlineEditable,
        active: inlineEditable ? activeFormats.filter(format => editor.isActive(format)) : [],
        ink, highlight, alignment: canAlign ? align : null, canIndent, canUndo, canRedo,
      });
      return;
    }
    const {
      undoBtn, redoBtn, toolbarBlockSwitch, markButtons, toolbarColor, toolbarHighlight, alignment, indent,
      clearFormatBtn, listButtons, quoteBtn, tableBtn, imageBtn, linkBtn, insertMore,
    } = toolbarControls;
    undoBtn.disabled = !canUndo;
    redoBtn.disabled = !canRedo;
    toolbarBlockSwitch.button.disabled = !bodyEditable || !paragraph;
    toolbarBlockSwitch.set(type);
    for (const btn of markButtons) {
      btn.disabled = !inlineEditable;
      btn.ariaPressed = String(inlineEditable && editor.isActive(btn.dataset.mark));
    }
    toolbarColor.disabled = !inlineEditable;
    toolbarColor.ariaPressed = String(inlineEditable && !!ink);
    toolbarColor.dataset.tone = inlineEditable ? inkPreview?.tone || '' : '';
    toolbarColor.dataset.hex = inlineEditable ? inkPreview?.hex || '' : '';
    toolbarColor.style.setProperty('--indicator-color', inkIndicator);
    toolbarHighlight.disabled = !inlineEditable;
    toolbarHighlight.ariaPressed = String(inlineEditable && (!!highlight || editor.isActive('highlight')));
    alignment.button.disabled = !canAlign;
    alignment.set(align);
    indent.button.disabled = !canIndent;
    clearFormatBtn.disabled = !inlineEditable;

    for (const btn of listButtons) {
      btn.disabled = !inlineEditable;
      btn.ariaPressed = String(inlineEditable && editor.isActive(btn.dataset.node));
    }
    quoteBtn.disabled = !inlineEditable;
    quoteBtn.ariaPressed = String(inlineEditable && editor.isActive('blockquote'));
    tableBtn.disabled = !inlineEditable;
    imageBtn.disabled = !inlineEditable;
    linkBtn.disabled = !inlineEditable;
    linkBtn.ariaPressed = String(inlineEditable && editor.isActive('link'));
    insertMore.button.disabled = !inlineEditable;
  }

  function runSlash(index) {
    const item = slashRows[index], entry = currentSlash;
    if (!item || !entry) return;
    closeSlash();
    runFormatItem(item, { from: entry.from, to: entry.to });
  }

  function closeSlash(remember = false) {
    if (remember) dismissed = currentSlash?.key;
    currentSlash = undefined; slash.hidden = true;
  }

  function querySlash() {
    if (busy() || !editor?.isEditable || !editor.view.hasFocus()) { closeSlash(); return; }
    const { selection } = editor.state;
    if (!selection.empty || !selection.$from.parent.isTextblock || selection.$from.parent.type.name === 'noteTitle' ||
      selection.$from.parent.type.spec.code) { closeSlash(); return; }
    const prefix = selection.$from.parent.textBetween(0, selection.$from.parentOffset, '\n', '\ufffc');
    const match = prefix.match(/^[/／](.{0,36})$/u);
    if (!match) { closeSlash(); return; }
    const query = (match?.[1] ?? '').trim().toLowerCase();
    const key = selection.from + '|' + prefix;
    if (dismissed === key) return;
    if (currentSlash?.key !== key) {
      currentSlash = { from: match ? selection.from - match[0].length : selection.from, to: selection.from, key };
      const exact = query.replace(/\s+/g, '');
      const deep = /^(?:(?:h|heading|标题)[4-6]|#{4,6})$/.test(exact);
      slashRows = (taskMode() ? taskSlashFormats(formats) : formats).filter(([title, keywords, , id, , , hint]) => {
        if (!noteActions() && id === 'dateChip') return false;
        if (/^h[4-6]$/.test(id) && !deep) return false;
        return !query || title.toLowerCase().replace(/\s+/g, '').includes(exact) || keywords.includes(query) || id === exact || hint === exact;
      });
      selectionIndex = 0;
      slashList.replaceChildren();
      let previousGroup;
      slashRows.forEach(([title, , symbol, id, , group, hint], index) => {
        if (previousGroup && previousGroup !== group) slashList.append(control('hr'));
        previousGroup = group;
        const row = menuButton('slash-row', title, '', () => runSlash(index));
        row.role = 'option';
        row.dataset.format = id;
        const leading = control('span', 'slash-icon');
        leading.innerHTML = icon(symbol);
        row.append(leading, document.createTextNode(title));
        if (hint) { const code = control('kbd'); code.textContent = hint; row.append(code); }
        row.addEventListener('pointermove', () => selectRow(index, false));
        slashList.append(row);
      });
      selectRow(0, false);
    }
    if (!slashRows.length) { slash.hidden = true; return; }
    place(slash, editor.view.coordsAtPos(selection.from));
  }

  function selectRow(index, scroll) {
    if (slashRows.length === 0) return;
    selectionIndex = (index + slashRows.length) % slashRows.length;
    [...slash.querySelectorAll('.slash-row')].forEach((row, rowIndex) => { row.ariaSelected = String(selectionIndex === rowIndex); });
    if (scroll) slash.querySelectorAll('.slash-row')[selectionIndex]?.scrollIntoView({ block: 'nearest' });
  }

  function keyDown(view, event) {
    if (busy() || event.isComposing || event.keyCode === 229 || view.composing || !editor.isEditable) return false;
    if (event.metaKey && !event.ctrlKey) {
      const key = event.key.toLowerCase();
      if (event.shiftKey && !event.altKey && key === 'x' && inlineCommand('toggleStrike')) return true;
      if (event.altKey && !event.shiftKey) {
        if ((key === 'h' || event.code === 'KeyH') && inlineCommand('toggleHighlight')) return true;
        if ((key === 'k' || event.code === 'KeyK') && inlineCommand('addLink')) return true;
      }
    }
    const blocks = selectedBlocks(view.state);
    if (blocks.length) {
      if (event.key === 'Escape') { selectBlocks(view, new Set()); syncBatch(); return true; }
      if (!event.metaKey && !event.altKey && ['Backspace', 'Delete'].includes(event.key)) {
        runBatch('delete'); return true;
      }
      if (event.metaKey && !event.altKey && event.key.toLowerCase() === 'c') {
        copyMarkdown(blocks.map(block => block.node)); return true;
      }
    }
    if (event.metaKey && !event.altKey && !event.shiftKey && !event.ctrlKey && event.key.toLowerCase() === 'd') {
      const block = blockMenu.hidden ? currentBlock(view) : activeBlockMenu;
      if (block && block.pos >= bodyStart(view.state.doc)) {
        duplicateBlock(block);
        hideHandle();
        return true;
      }
    }
    if (!blockMenu.hidden && !event.metaKey && !event.altKey && (event.key === 'Backspace' || event.key === 'Delete')) {
      deleteBlock(activeBlockMenu);
      return true;
    }
    if (!blockMenu.hidden && event.key === 'Escape') { blockMenu.hidden = true; return true; }
    if (slash.hidden) return false;
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      selectRow(selectionIndex + (event.key === 'ArrowDown' ? 1 : -1), true);
      return true;
    }
    if (event.key === 'Enter' && !event.shiftKey) { runSlash(selectionIndex); return true; }
    if (event.key === 'Escape') { closeSlash(true); return true; }
    return false;
  }

  function blockAtTarget(target) {
    const view = editor.view;
    if (!target || !view.dom.contains(target)) return;
    let element = target;
    while (element?.parentElement && element.parentElement !== view.dom) element = element.parentElement;
    if (element?.parentElement !== view.dom || element.matches('h1[data-note-title]')) return;
    const pos = view.posAtDOM(element, 0, -1);
    const $pos = view.state.doc.resolve(pos);
    const start = $pos.depth ? $pos.before(1) : pos;
    const node = view.state.doc.nodeAt(start);
    if (node && view.nodeDOM(start) === element) return { pos: start, node, element };
  }

  function toolbarBottom() {
    if (!toolbar) return 0;
    const rect = toolbar.getBoundingClientRect();
    return rect.height > 0 ? rect.bottom : 0;
  }
  function hideHandle() { activeBlock = undefined; handle.hidden = true; blockMenu.hidden = true; }
  function moveHandle() {
    if (!activeBlock?.element.isConnected) { hideHandle(); return; }
    activeBlock = blockAtTarget(activeBlock.element);
    if (!activeBlock || !hasBlockHandle(activeBlock.node)) { hideHandle(); return; }
    const minTop = toolbarBottom();
    const rect = activeBlock.element.getBoundingClientRect();
    if (rect.bottom <= minTop || rect.top >= innerHeight) { hideHandle(); return; }
    const fold = activeBlock.element.querySelector(':scope > .section-fold-controls > .section-fold-toggle')
      ?.getBoundingClientRect();
    const left = (fold?.left ?? rect.left) - handle.offsetWidth - 4;
    handle.style.left = Math.max(3, left) + 'px';
    handle.style.top = Math.max(minTop + 2, fold && left < 3 ? fold.bottom + 2 : rect.top) + 'px';
  }

  function duplicateBlock(block) {
    const clone = JSON.parse(JSON.stringify(block.node.toJSON()), (key, value) => key === 'id' ? undefined : value);
    chain().insertContentAt(block.pos + block.node.nodeSize, clone).run();
  }

  function deleteBlock(block) {
    hideHandle();
    chain().deleteRange({ from: block.pos, to: block.pos + block.node.nodeSize }).run();
  }

  function toggleBlockMenu(event) {
    if (!activeBlock) return;
    if (event?.shiftKey && editor.isEditable && !busy()) {
      event.preventDefault();
      blockMenu.hidden = true;
      toggleBlock(editor.view, activeBlock.pos);
      editor.view.focus();
      syncBatch();
      return;
    }
    if (!blockMenu.hidden) { blockMenu.hidden = true; return; }
    const block = activeBlock;
    activeBlockMenu = block;
    fillBlockMenu(blockMenu, block, false);
    place(blockMenu, drag.getBoundingClientRect());
  }

  function row(symbol, label, run, hint) {
    const button = menuButton('slash-row', label, '', run);
    const glyph = control('span', 'inline-icon'); glyph.innerHTML = icon(symbol);
    button.append(glyph, document.createTextNode(label));
    button.classList.toggle('danger', symbol === 'trash');
    if (hint) { const code = control('kbd'); code.textContent = hint; button.append(code); }
    return button;
  }

  function fillBlockMenu(panel, block, clipboard) {
    panel.replaceChildren();
    if (clipboard) {
      panel.append(row('copy', '复制为 Markdown', () => { panel.hidden = true; copyMarkdown([block.node]); }),
        row('paste', '粘贴为纯文本', () => {
          panel.hidden = true;
          editor.view.dispatch(editor.state.tr.setSelection(TextSelection.near(editor.state.doc.resolve(block.pos))));
          pastePlain();
        }), control('hr'));
    }
    if (canConvert(block.node)) {
      const format = createPopoverSelect({ label: '转换为', triggerLabel: '转换为', className: 'block-convert', options: typeOptions(blockTypes),
        onSelect: value => { panel.hidden = true; convertBlock(editor.view, block, value); } });
      format.set(blockType(block.node));
      panel.append(format.button);
    }
    const colorButton = row('color', '块背景色', () => palette(colorButton, 'block', tone => {
      const current = editor.state.doc.nodeAt(block.pos);
      if (current?.attrs.id === block.node.attrs.id && Object.hasOwn(current.attrs, 'bg')) {
        editor.view.dispatch(editor.state.tr.setNodeMarkup(block.pos, undefined, { ...current.attrs, bg: tone }));
      }
      panel.hidden = true;
    }, editor.state.doc.nodeAt(block.pos)?.attrs.bg ?? null));
    colorButton.hidden = !Object.hasOwn(block.node.attrs, 'bg');
    panel.append(colorButton);
    if (noteActions()) panel.append(row('link', '复制块链接', () => {
      if (block.node.attrs.id) blockLink?.(block.node.attrs.id);
      panel.hidden = true;
    }));
    panel.append(row('copy', '复制块', () => { panel.hidden = true; hideHandle(); duplicateBlock(block); }, '⌘D'),
    row('trash', '删除块', () => { panel.hidden = true; deleteBlock(block); }, '⌫'));
  }

  function showContextMenu(event) {
    contextMenu.hidden = true;
    if (!editor?.isEditable || busy() || !editor.view.dom.contains(event.target)) return false;
    closePopover(); colors.close();
    if (event.altKey) return false;
    const anchor = { left: event.clientX, top: event.clientY, bottom: event.clientY };
    const selection = editor.state.selection;
    if (selection instanceof TextSelection && !selection.empty) {
      const dismiss = action => () => { contextMenu.hidden = true; action(); };
      const writing = createPopoverSelect({ label: 'AI 写作', triggerIcon: 'sparkles', options: aiOptions,
        onSelect: value => { contextMenu.hidden = true; aiSelection?.(value); } });
      const highlight = row('highlight', '高亮', () => palette(highlight, 'background', tone => {
        contextMenu.hidden = true; applyHighlight(tone);
      }));
      contextMenu.replaceChildren(
        row('copy', '复制', dismiss(copySelection)),
        row('copy', '复制为 Markdown', dismiss(() => copyMarkdown())),
        row('paste', '粘贴为纯文本', dismiss(pastePlain)), control('hr'),
        ...(allowsAI() ? [writing.button] : []),
        ...(noteActions() ? [row('checkList', '转为待办', dismiss(createTasks), '⌥⌘T')] : []),
        ...(allowsAI() || noteActions() ? [control('hr')] : []),
        highlight, row('link', '添加链接', dismiss(() => editLink(anchor, selection))),
        row('clearFormat', '清除格式', dismiss(clearStyle)));
    } else {
      const block = blockAtTarget(event.target);
      if (!block) return false;
      fillBlockMenu(contextMenu, block, true);
    }
    event.preventDefault();
    closeSlash(); hideHandle();
    place(contextMenu, anchor);
    contextMenu.focus({ preventScroll: true });
    return true;
  }
  contextMenu.onkeydown = event => {
    if (event.key === 'Escape') { event.preventDefault(); contextMenu.hidden = true; editor.view.focus(); }
  };

  function updateDrop(event) {
    if (dragPosition == null || !editor?.isEditable || !page.contains(event.target)) return;
    const { view } = editor;
    const bounds = view.dom.getBoundingClientRect();
    const left = Math.max(bounds.left + 1, Math.min(bounds.right - 1, event.clientX));
    const nearest = () => {
      const coords = view.posAtCoords({ left, top: event.clientY });
      if (!coords) return event.clientY >= bounds.bottom ? view.dom.lastElementChild : null;
      const resolved = view.state.doc.resolve(coords.pos);
      const top = resolved.depth ? resolved.before(1) : coords.pos;
      return view.nodeDOM(top) ?? view.dom.lastElementChild;
    };
    const block = blockAtTarget(event.target) ?? blockAtTarget(nearest());
    if (!block) { indicator.hidden = true; dropPosition = undefined; return; }
    event.preventDefault();
    const rect = block.element.getBoundingClientRect();
    const top = event.clientY < (rect.top + rect.bottom) / 2;
    dropPosition = top ? block.pos : block.pos + block.node.nodeSize;
    indicator.hidden = !dragDocument && (dropPosition === dragPosition ||
      dropPosition === dragPosition + view.state.doc.nodeAt(dragPosition)?.nodeSize);
    Object.assign(indicator.style, { left: rect.left + 'px', width: rect.width + 'px', top: (top ? rect.top - 2 : rect.bottom + 2) + 'px' });
  }
  function endDrop() { dragPosition = dropPosition = dragDocument = undefined; indicator.hidden = true; }
  page.addEventListener('dragover', updateDrop);
  page.addEventListener('dragleave', event => { if (!page.contains(event.relatedTarget)) { indicator.hidden = true; dropPosition = undefined; } });
  page.addEventListener('drop', event => {
    if (dragPosition == null || dropPosition == null || event.altKey) { endDrop(); return; }
    event.preventDefault();
    event.stopPropagation();
    if (dragDocument) moveSelectedBlocks(editor.view, dropPosition, dragDocument);
    else reorderBlock(editor.view, dragPosition, dropPosition);
    editor.view.dragging = null;
    endDrop();
  }, true);

  function startBlockDrag(event, block = activeBlock) {
    if (!block || !event.dataTransfer) return;
    const view = editor.view;
    const blocks = selectedBlocks(view.state);
    const group = blocks.some(selected => selected.pos === block.pos);
    let selection, content;
    if (group) {
      dragDocument = view.state.doc;
      content = new Slice(Fragment.fromArray(blocks.map(selected => selected.node)), 0, 0);
    } else {
      selectBlocks(view, new Set());
      selection = NodeSelection.create(view.state.doc, block.pos);
      view.dispatch(view.state.tr.setSelection(selection));
      content = selection.content();
    }
    const { slice, dom, text } = view.serializeForClipboard(content);
    event.dataTransfer.setData('text/html', dom.innerHTML);
    event.dataTransfer.setData('text/plain', text);
    event.dataTransfer.effectAllowed = group ? 'move' : 'copyMove';
    event.dataTransfer.setDragImage(block.element, 20, 13);
    dragPosition = block.pos;
    if (!group) view.dragging = { slice, move: true, node: selection };
    blockMenu.hidden = true;
  }
  function endBlockDrag() {
    endDrop();
    const move = editor.view.dragging;
    setTimeout(() => { if (editor?.view.dragging === move) editor.view.dragging = null; }, 0);
    hideHandle();
  }
  drag.addEventListener('dragstart', event => startBlockDrag(event));
  drag.addEventListener('dragend', endBlockDrag);

  document.addEventListener('pointermove', event => {
    if (!editor?.isEditable || pointerSelecting || busy()) return;
    if (handle.contains(event.target) || blockMenu.contains(event.target) ||
        [rowEdge, columnEdge, rowSelect, columnSelect].some(button => button.contains(event.target))) return;
    const wrapper = event.target.closest('.tableWrapper');
    const cell = wrapper ? event.target.closest('td,th') ?? (wrapper === hoveredTable ? hoveredCell : null) : null;
    if (wrapper !== hoveredTable || cell !== hoveredCell) {
      hoveredTable = wrapper;
      hoveredCell = cell;
      cancelAnimationFrame(hoverFrame);
      hoverFrame = requestAnimationFrame(positionTableEdges);
    }
    if (activeBlock?.element.contains(event.target)) return;
    const block = blockAtTarget(event.target);
    if (!block) {
      if (activeBlock) {
        const rect = handle.getBoundingClientRect();
        if (event.clientY >= rect.top - 5 && event.clientY <= rect.bottom + 8 && event.clientX >= rect.left - 12 && event.clientX <= rect.right + 13) return;
      }
      if (blockMenu.hidden) hideHandle();
      return;
    }
    if (!hasBlockHandle(block.node)) { hideHandle(); return; }
    activeBlock = block;
    blockMenu.hidden = true;
    handle.hidden = false;
    moveHandle();
  });
  document.addEventListener('pointerdown', event => {
    if (surface.contains(event.target) || bubble.contains(event.target) || toolbar?.contains(event.target)) return;
    contextMenu.hidden = true;
    if (editor && event.button === 0 && selectBlocks(editor.view, new Set())) syncBatch();
    if (editor?.view.dom.contains(event.target) && event.button === 0) {
      pointerSelecting = true;
      refreshBubble?.();
    }
    if (!blockMenu.hidden) blockMenu.hidden = true;
    surface.querySelector('.link-bar')?.remove();
    colors.close();
    if (!editor?.view.dom.contains(event.target)) closeSlash();
  });
  function endPointerSelection() {
    const wasSelecting = pointerSelecting;
    pointerSelecting = false;
    if (!wasSelecting) return;
    update();
    if (editor?.isEditable && editor.view.hasFocus() && !editor.state.selection.empty) {
      refreshBubble?.();
    }
    requestAnimationFrame(() => {
      if (!pointerSelecting && editor?.isEditable && editor.view.hasFocus() && !editor.state.selection.empty) {
        refreshBubble?.();
      }
    });
  }
  window.addEventListener('pointerup', endPointerSelection);
  window.addEventListener('pointercancel', endPointerSelection);
  function reposition() {
    cancelAnimationFrame(frame);
    frame = requestAnimationFrame(() => {
      moveHandle();
      positionTableEdges();
      repositionPopover();
      if (!slash.hidden) querySlash();
      if (editor) positionTableTools();
      syncBatch();
    });
  }
  page.addEventListener('scroll', reposition, { passive: true });
  window.addEventListener('resize', reposition);

  function positionTableTools() {
    const { selection } = editor.state;
    const selectedTable = editor.isEditable && !busy() && findTable(selection.$headCell ?? selection.$head);
    const element = selectedTable ? editor.view.nodeDOM(selectedTable.pos) : null;
    if (!element?.isConnected) { table.hidden = true; return; }
    const rect = element.getBoundingClientRect();
    if (rect.bottom <= 0 || rect.top >= innerHeight) { table.hidden = true; return; }
    if (tableControlsState !== editor.state) {
      tableControlsState = editor.state;
      const column = activeColumn(editor.state);
      const alignments = column && new Set([...column.cells].map(pos => column.table.node.nodeAt(pos).attrs.align || 'left'));
      for (const [alignment, button] of columnAlignments) {
        button.ariaPressed = String(alignments?.size === 1 && alignments.has(alignment));
      }
      header.ariaPressed = String(rowIsHeader(TableMap.get(selectedTable.node), selectedTable.node, 0));
    }
    place(table, rect, 'above');
  }

  function update() {
    if (!editor) return;
    if (activeBlock) moveHandle();
    updateFormatStates();
    querySlash();
    positionTableTools();
    syncBatch();
  }

  function reset() {
    document.documentElement.removeAttribute('data-native-format-panel');
    closeSlash(); hideHandle(); closePopover(); colors.close();
    contextMenu.hidden = batch.hidden = true;
    table.hidden = rowEdge.hidden = columnEdge.hidden = rowSelect.hidden = columnSelect.hidden = true;
    hoveredTable = hoveredCell = undefined;
    dismissed = undefined; endDrop();
    tableControlsState = undefined;
    for (const panel of surface.querySelectorAll('.link-popover,.link-bar,.formula-popover')) panel.remove();
  }
  return {
    bubble, keyDown, inlineCommand, toolbarAction, updateFormatStates, reset, update, showLinkBar, showContextMenu, restoreColors(items) {
      colors.restore(items);
      updateFormatStates();
    },
    attach(value) { editor = value; },
    shouldShow({ view, state, from, to }) {
      const { $from, $to } = state.selection;
      bubble.dataset.code = String(!!$from.parent.type.spec.code && $from.sameParent($to));
      return (allowsAI() || bubble.dataset.code !== 'true') && editor?.isEditable && view.hasFocus() && !busy() && !pointerSelecting && !selectedBlocks(state).length &&
        state.selection instanceof TextSelection && from < to && state.doc.textBetween(from, to).trim().length > 0;
    },
  };
}
