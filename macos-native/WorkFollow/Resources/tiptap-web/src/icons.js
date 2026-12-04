import folderGlyph from '../../Assets.xcassets/wf.dir.folder.imageset/icon.svg';
import documentGlyph from '../../Assets.xcassets/wf.dir.document.imageset/icon.svg';
import briefcaseGlyph from '../../Assets.xcassets/wf.dir.briefcase.imageset/icon.svg';
import peopleGlyph from '../../Assets.xcassets/wf.dir.people.imageset/icon.svg';
import calendarGlyph from '../../Assets.xcassets/wf.dir.calendar.imageset/icon.svg';
import checklistGlyph from '../../Assets.xcassets/wf.dir.checklist.imageset/icon.svg';
import bookGlyph from '../../Assets.xcassets/wf.dir.book.imageset/icon.svg';
import bookmarkGlyph from '../../Assets.xcassets/wf.dir.bookmark.imageset/icon.svg';
import lightbulbGlyph from '../../Assets.xcassets/wf.dir.lightbulb.imageset/icon.svg';
import chartGlyph from '../../Assets.xcassets/wf.dir.chart.imageset/icon.svg';
import scopeGlyph from '../../Assets.xcassets/wf.dir.scope.imageset/icon.svg';
import pinGlyph from '../../Assets.xcassets/wf.dir.pin.imageset/icon.svg';
import houseGlyph from '../../Assets.xcassets/wf.dir.house.imageset/icon.svg';
import cartGlyph from '../../Assets.xcassets/wf.dir.cart.imageset/icon.svg';
import airplaneGlyph from '../../Assets.xcassets/wf.dir.airplane.imageset/icon.svg';
import paintbrushGlyph from '../../Assets.xcassets/wf.dir.paintbrush.imageset/icon.svg';
import sparklesGlyph from '../../Assets.xcassets/wf.dir.sparkles.imageset/icon.svg';
import starGlyph from '../../Assets.xcassets/wf.dir.star.imageset/icon.svg';

const directoryIcons = {
  'directory:folder': folderGlyph,
  'directory:doc.text': documentGlyph,
  'directory:briefcase': briefcaseGlyph,
  'directory:person.2': peopleGlyph,
  'directory:calendar': calendarGlyph,
  'directory:checklist': checklistGlyph,
  'directory:book': bookGlyph,
  'directory:bookmark': bookmarkGlyph,
  'directory:lightbulb': lightbulbGlyph,
  'directory:chart.bar': chartGlyph,
  'directory:scope': scopeGlyph,
  'directory:pin': pinGlyph,
  'directory:house': houseGlyph,
  'directory:cart': cartGlyph,
  'directory:airplane': airplaneGlyph,
  'directory:paintbrush': paintbrushGlyph,
  'directory:sparkles': sparklesGlyph,
  'directory:star': starGlyph,
};

const paths = {
  paragraph: '<path d="M6 3h6M5 6h8M5 9h8M5 12h5"/>',
  h1: '<path d="M2.5 4v8m0-4h4m0-4v8m3-6 2-2v8"/>',
  h2: '<path d="M2 4v8m0-4h4m0-4v8m3-6a2 2 0 1 1 3.5 1.3L9 12h4"/>',
  h3: '<path d="M2 4v8m0-4h4m0-4v8m3-7.7h2a1.8 1.8 0 0 1 0 3.6M10 8h1a2 2 0 0 1 0 4H9"/>',
  heading: '<path d="M3 3.5v9m0-4.5h7m0-4.5v9m3-4v4"/>',
  bullet: '<path d="M6 4h7M6 8h7m-7 4h7M3 4h.01M3 8h.01M3 12h.01"/><path stroke-width="2.3" d="M3 4h.01M3 8h.01M3 12h.01"/>',
  ordered: '<path d="m2.5 5 1-1v3m-1 2a1.2 1.2 0 0 1 2 1c0 .5-.6 1.1-1.8 2h2m2.2-7H14M7 11h7"/>',
  checkList: '<rect x="2" y="3" width="4.5" height="4.5" rx="1"/><path d="m2.9 5 1.2 1.2 2.1-2.2M9 5.3h5M9 11.5h5"/><rect x="2" y="9.4" width="4.5" height="4.5" rx="1"/>',
  quote: '<path d="M7 4H3v4h3c0 2-1 3-2 4m9-8H9v4h3c0 2-1 3-2 4"/>',
  bold: '<path d="M4.5 3.5h4a2.2 2.2 0 1 1 0 4.4h-4m0-4.4v9h4.7a2.3 2.3 0 0 0 0-4.6"/>',
  italic: '<path d="M6 3.5h6M4 12.5h6M9.5 3.5l-3 9"/>',
  underline: '<path d="M4.5 3.5V8a3.5 3.5 0 0 0 7 0V3.5M3.5 13h9"/>',
  strike: '<path d="M10.8 5c-.2-1.5-1.6-2-3-2-2.3 0-3.5 1.1-3.5 2.5 0 1.1.6 1.7 1.4 2M5.2 11.6a4 4 0 0 0 3.3 1.3c1.8-.1 3.1-.9 3.1-2.4 0-1-.6-1.5-1.5-2M2 8h12"/>',
  clearFormat: '<path d="M4.5 3.5h8.5M9 3.5 7.4 9.2m-.9 3.3h2.2M3 13l10-10"/>',
  undo: '<path d="M3.5 6.5h6a3.5 3.5 0 1 1 0 7H6M6 4 3.5 6.5 6 9"/>',
  redo: '<path d="M12.5 6.5h-6a3.5 3.5 0 1 0 0 7H10m0-9.5 2.5 2.5L10 9"/>',
  code: '<path d="M5.7 4.3 2.3 8l3.4 3.7m4.6-7.4L13.7 8l-3.4 3.7"/>',
  link: '<path d="M6 5H4.5a3 3 0 0 0 0 6H6m4-6h1.5a3 3 0 0 1 0 6H10M5.2 8h5.6"/>',
  tag: '<path d="M2.5 3h5.2l6 6-4.7 4.7-6.5-6.5Z"/><circle cx="5.2" cy="5.7" r=".7"/>',
  bell: '<path d="M3 11.5h10l-1.5-2.4V6a3.5 3.5 0 0 0-7 0v3.1ZM6.5 13.5a1.7 1.7 0 0 0 3 0"/>',
  unlink: '<path d="M5.2 5H4a3 3 0 0 0 0 6h1.5M10.8 5H12a3 3 0 0 1 0 6h-1.5m-5 1L10 4"/>',
  color: '<path d="m4 12 4-9 4 9M5.3 9h5.4M3 14h10"/>',
  highlight: '<path d="m4 10 5.9-6 2.7 2.8-6 5.8H4v-2.6ZM3 14h10"/>',
  plus: '<path d="M8 3.3v9.4M3.3 8h9.4"/>',
  grip: '<path stroke-width="2.2" d="M5.5 4h.01m4.99 0h.01M5.5 8h.01m4.99 0h.01m-5 4h.01m4.99 0h.01"/>',
  close: '<path d="m4 4 8 8m0-8-8 8"/>',
  clear: '<circle cx="8" cy="8" r="5.5"/><path d="m4.1 11.9 7.8-7.8"/>',
  up: '<path d="M8 13V3M4 7l4-4 4 4"/>',
  down: '<path d="M8 3v10m-4-4 4 4 4-4"/>',
  chevronDown: '<path d="m4 6 4 4 4-4"/>',
  chevronRight: '<path d="m6 4 4 4-4 4"/>',
  chevronLeft: '<path d="m10 4-4 4 4 4"/>',
  check: '<path d="m3.5 8.3 2.8 2.8 6.2-6.2"/>',
  note: '<circle cx="8" cy="8" r="6.15"/><path d="M8 7v4M8 5h.01"/>',
  tip: '<path d="M6 11a5 5 0 1 1 4 0l-.5 1H6.5l-.5-1m.8 3h2.4"/>',
  important: '<path d="M13.4 2.8H2.6v8.5h2.6v2.1l3-2.1h5.2ZM8 5v2.1M8 9h.01"/>',
  warning: '<path d="m8 2.3 6.2 11H1.8L8 2.3ZM8 6v3M8 11h.01"/>',
  caution: '<path d="M5.2 1.8h5.6l3.4 3.4v5.6l-3.4 3.4H5.2l-3.4-3.4V5.2ZM8 4.5v4.1M8 11h.01"/>',
  divider: '<path d="M2.5 8h11"/>',
  math: '<path d="M12 3.5H4l4.2 4.3L4 12.5h8"/>',
  diagram: '<rect x="1.5" y="2.5" width="4.5" height="4" rx="1"/><rect x="10" y="9.5" width="4.5" height="4" rx="1"/><path d="M6 4.5h4a2.5 2.5 0 0 1 2.5 2.5v2.5"/>',
  carousel: '<rect x="4" y="4" width="8" height="8" rx="1.4"/><path d="M1.6 5.5v5m12.8-5v5"/>',
  image: '<rect x="2" y="2.7" width="12" height="10.6" rx="1.6"/><circle cx="5.8" cy="5.8" r="1"/><path d="m2.5 11 3-2.2 2 1.6 2.8-3 3.1 3.5"/>',
  table: '<rect x="2" y="3" width="12" height="10" rx="1.3"/><path d="M2 6.5h12M2 9.8h12M6 3v10m4-10v10"/>',
  addRow: '<path d="M2 3.5h12v4H2zM5.7 11H10m-2.15-2.2v4.4"/>',
  addColumn: '<path d="M3.5 2h4v12h-4zM11 5.7v4.6m-2.2-2.3h4.4"/>',
  deleteRow: '<path d="M2 3.5h12v4H2zm4 6 4 4m0-4-4 4"/>',
  deleteColumn: '<path d="M3.5 2h4v12h-4Zm6 4 4 4m0-4-4 4"/>',
  merge: '<path d="M2 4h12v8H2zm2.3 4h7.4m-1.8-1.8L11.7 8l-1.8 1.8"/>',
  left: '<path d="M3 3.5h10M3 6.5h7M3 9.5h10m-10 3h7"/>',
  center: '<path d="M3 3.5h10m-8 3h6m-8 3h10m-8 3h6"/>',
  right: '<path d="M3 3.5h10m-7 3h7m-10 3h10m-7 3h7"/>',
  indent: '<path d="M2.5 3.5h11m-6 3h6m-6 3h6m-11 3h11M2.5 6l2 2-2 2"/>',
  outdent: '<path d="M2.5 3.5h11m-6 3h6m-6 3h6m-11 3h11M4.5 6l-2 2 2 2"/>',
  full: '<path d="M2 4v8m12-8v8m-9-4h6m-4-2L5 8l2 2m2-4 2 2-2 2"/>',
  copy: '<rect x="5.5" y="5.5" width="8.3" height="8.3" rx="1.3"/><path d="M10.5 5.5V3.2c0-.7-.5-1.2-1.2-1.2H3.4c-.7 0-1.3.5-1.3 1.2v6c0 .7.6 1.3 1.3 1.3h2.1"/>',
  trash: '<path d="M2.8 4.3h10.4M6.1 4.3V2.8h3.8v1.5M4.2 4.5l.6 8.9h6.4l.6-8.9M6.7 7v4m2.6-4v4"/>',
  eye: '<path d="M1.8 8s2.3-4.2 6.2-4.2 6.2 4.2 6.2 4.2-2.3 4.2-6.2 4.2S1.8 8 1.8 8Z"/><circle cx="8" cy="8" r="1.7"/>',
  split: '<rect x="2" y="3" width="12" height="10" rx="1.3"/><path d="M8 3v10"/>',
  wrap: '<path d="M2.5 4.5h11m-11 3h8a2 2 0 0 1 0 4H7m2-2-2 2 2 2"/>',
  numbers: '<path d="M5.7 2.5 4 13.5m8-11-1.7 11M3 6h11M2.5 10h11"/>',
  download: '<path d="M8 2.5v7m-2.7-2.7L8 9.5l2.7-2.7M3 11v2.5h10V11"/>',
  zoom: '<circle cx="6.9" cy="6.9" r="4"/><path d="m10 10 3.4 3.4M5.2 6.9h3.4M6.9 5.2v3.4"/>',
  replace: '<path d="M3 5a5 5 0 0 1 8.8-1.2L13 5.5m0-3v3.4H9.5M13 11a5 5 0 0 1-8.8 1.2L3 10.5m0 3v-3.4h3.5"/>',
  file: '<path d="M4 2.3h5.2l3 3v8.4H4zM9 2.5V6h3"/>',
  folder: '<path d="M2 4h5l1.2 1.5H14v7H2Z"/>',
  bookmark: '<path d="M4 2.8h8v10.5l-4-2.8-4 2.8Z"/>',
  sparkles: '<path d="m7 2 1.4 4.6L13 8l-4.6 1.4L7 14l-1.4-4.6L1 8l4.6-1.4L7 2Zm5.5 0v4m-2-2h4"/>',
};

const sfSymbols = {
  paragraph: 'text.alignleft',
  bullet: 'list.bullet',
  ordered: 'list.number',
  checkList: 'checklist',
  quote: 'text.quote',
  bold: 'bold',
  italic: 'italic',
  underline: 'underline',
  strike: 'strikethrough',
  clearFormat: 'eraser',
  undo: 'arrow.uturn.backward',
  redo: 'arrow.uturn.forward',
  code: 'chevron.left.forwardslash.chevron.right?size=12.5',
  link: 'link',
  tag: 'tag',
  bell: 'bell',
  highlight: 'highlighter',
  color: 'paintpalette',
  paste: 'doc.on.clipboard',
  plus: 'plus?size=13',
  close: 'xmark?size=12&weight=medium',
  clear: 'nosign?size=13',
  up: 'arrow.up?size=12.5',
  down: 'arrow.down?size=12.5',
  chevronDown: 'chevron.down?size=10.5&weight=semibold',
  chevronRight: 'chevron.right?size=10.5&weight=semibold',
  chevronLeft: 'chevron.left?size=10.5&weight=semibold',
  check: 'checkmark?size=11.5&weight=semibold',
  note: 'info.circle',
  tip: 'lightbulb',
  important: 'exclamationmark.bubble',
  warning: 'exclamationmark.triangle',
  caution: 'exclamationmark.octagon',
  divider: 'minus',
  math: 'x.squareroot',
  diagram: 'point.3.connected.trianglepath.dotted',
  carousel: 'rectangle.stack',
  image: 'photo',
  table: 'tablecells',
  left: 'text.alignleft',
  center: 'text.aligncenter',
  right: 'text.alignright',
  indent: 'increase.indent',
  outdent: 'decrease.indent',
  full: 'arrow.up.left.and.arrow.down.right?size=12.5',
  copy: 'doc.on.doc',
  trash: 'trash',
  eye: 'eye',
  split: 'rectangle.split.2x1',
  wrap: 'arrow.turn.down.left?size=12.5',
  numbers: 'number?size=12.5',
  download: 'arrow.down.to.line',
  zoom: 'plus.magnifyingglass',
  replace: 'arrow.triangle.2.circlepath',
  file: 'paperclip',
  folder: 'folder',
  bookmark: 'bookmark',
  sparkles: 'sparkles',
};

const headingGlyphs = {
  h1: '1',
  h2: '2',
  h3: '3',
  heading: '',
};

const useNativeSymbols = () => typeof window !== 'undefined' && !!window.webkit?.messageHandlers?.tipTapNotes;

export function svgIcon(name) {
  const glyph = directoryIcons[name];
  if (glyph) return glyph.replace('fill="#000000"', 'fill="currentColor" width="16" height="16" aria-hidden="true"');
  return '<svg viewBox="0 0 16 16" width="16" height="16" fill="none" stroke="currentColor" stroke-width="1.45" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true">' + (paths[name] || paths.file) + '</svg>';
}

export function icon(name) {
  const glyph = directoryIcons[name];
  if (glyph) return glyph.replace('fill="#000000"', 'fill="currentColor" width="16" height="16" aria-hidden="true"');
  if (Object.hasOwn(headingGlyphs, name)) {
    const level = headingGlyphs[name];
    return `<span class="wf-heading-glyph" aria-hidden="true">H${level ? `<sub>${level}</sub>` : ''}</span>`;
  }
  const dataUri = typeof window !== 'undefined' ? window.__wfSymbols?.[name] : null;
  if (dataUri) {
    const base = (sfSymbols[name] || name).split('?')[0];
    return `<span class="wf-symbol" data-symbol="${base}" style="--wf-sym:url('${dataUri}')" aria-hidden="true"></span>`;
  }
  return svgIcon(name);
}

export function colorIndicator(kind) {
  const glyph = kind === 'highlight'
    ? icon('highlight')
    : '<span class="wf-color-letter" aria-hidden="true">A</span>';
  return `<span class="wf-color-indicator">${glyph}<span class="wf-color-bar" aria-hidden="true"></span></span>`;
}

export function iconButton(symbol, label, onClick, className = 'icon', tip = label) {
  const button = document.createElement('button');
  button.type = 'button';
  button.className = className;
  button.title = tip;
  button.ariaLabel = label;
  button.innerHTML = icon(symbol);
  if (onClick) button.addEventListener('click', onClick);
  return button;
}
