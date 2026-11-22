import test from 'node:test';
import assert from 'node:assert/strict';
import { createSchema, fromNative, documentRows, uuid, nodeSpecs, markSpecs, blockDOMAttrs, blockAttrsFromDOM, applyBlockDOMAttrs, blockDOMAttrNames } from '../src/schema.js';

const schema = createSchema();
const camel = name => name.slice(5).replace(/-([a-z])/g, (_, c) => c.toUpperCase());
function stubDOM() {
  return {
    dataset: {}, attributes: {},
    setAttribute(name, value) { this.attributes[name] = value; if (name.startsWith('data-')) this.dataset[camel(name)] = value; },
    getAttribute(name) { return this.attributes[name] ?? null; },
    removeAttribute(name) { delete this.attributes[name]; if (name.startsWith('data-')) delete this.dataset[camel(name)]; },
  };
}
const wireBlock = (kind, attrs = {}) => ({ id: uuid(), kind, indentLevel: 0, ...attrs, runs: [{ text: '中文🙂', marks: [] }] });

test('block attrs survive a full DOM encode/decode round trip for every kind', () => {
  const wires = [
    wireBlock('paragraph', { align: 'justify', bodySize: '18', indentLevel: 3 }),
    ...[1, 2, 3, 4, 5, 6].map(level => wireBlock('heading', { level })),
    wireBlock('bullet', { indentLevel: 2 }),
    wireBlock('ordered', { listStart: 7 }),
    wireBlock('checklist', { checked: true, checklist: { completedAt: 8000, reminderAt: 9000, allDay: true, reminderTaskID: 'TASK' } }),
    wireBlock('checklist', { checked: false }),
    wireBlock('quote'), wireBlock('code'), wireBlock('divider'),
  ];
  const doc = fromNative(schema, { blocks: wires }); doc.check();
  for (const { node } of documentRows(doc)) {
    const dom = stubDOM();
    applyBlockDOMAttrs(dom, node.attrs);
    assert.deepEqual(blockAttrsFromDOM(dom), { ...node.attrs }, node.attrs.kind);
  }
});

test('list items before a formatted paragraph keep identity and markers through DOM reparse', () => {
  const doc = fromNative(schema, { blocks: [
    wireBlock('bullet'), wireBlock('checklist', { checked: true, checklist: { reminderAt: 9000 } }),
    { id: uuid(), kind: 'paragraph', indentLevel: 0, runs: [{ text: '带颜色', marks: [{ type: 'textColor', value: '#aa3311' }] }] },
  ] });
  const rows = documentRows(doc);
  for (const { node } of rows) {
    const dom = stubDOM();
    applyBlockDOMAttrs(dom, node.attrs);
    const reparsed = schema.nodes.wf_block.create(blockAttrsFromDOM(dom), node.content);
    assert.deepEqual(reparsed.attrs, node.attrs);
  }
});

test('bare DOM without data attributes decodes to paragraph defaults', () => {
  const attrs = blockAttrsFromDOM(stubDOM());
  assert.equal(attrs.kind, 'paragraph');
  assert.equal(attrs.id, null);
  assert.equal(attrs.checked, null);
  assert.equal(attrs.indentLevel, 0);
  assert.equal(attrs.level, null);
});

test('kind switch removes stale attributes instead of leaking them', () => {
  const dom = stubDOM();
  applyBlockDOMAttrs(dom, { ...wireBlock('heading', { level: 2 }), checklist: null });
  assert.equal(dom.attributes['data-level'], '2');
  applyBlockDOMAttrs(dom, { id: uuid(), kind: 'paragraph', indentLevel: 0, level: null, checked: null, listStart: null, align: null, bodySize: null, checklist: null });
  for (const name of ['data-level', 'data-checked', 'data-list-start', 'data-align', 'data-body-size', 'data-checklist']) {
    assert.equal(dom.attributes[name], undefined, name);
  }
  assert.equal(blockAttrsFromDOM(dom).kind, 'paragraph');
});

test('toDOM emits the full attribute contract', () => {
  const doc = fromNative(schema, { blocks: [wireBlock('checklist', { checked: true, checklist: { reminderAt: 1 } })] });
  const [{ node }] = documentRows(doc);
  const [, attrs] = nodeSpecs.wf_block.toDOM(node);
  assert.equal(attrs['data-wf-block'], '');
  assert.equal(attrs['data-block-id'], node.attrs.id);
  assert.equal(attrs['data-kind'], 'checklist');
  assert.equal(attrs['data-checked'], 'true');
  assert.deepEqual(JSON.parse(attrs['data-checklist']), { reminderAt: 1 });
  assert.deepEqual(Object.keys(attrs).filter(name => name !== 'data-wf-block').sort(),
    blockDOMAttrNames.filter(name => blockDOMAttrs(node.attrs)[name] != null).sort());
});

test('native DOM reparsing reads the values of links and colors', () => {
  for (const [type, value] of [['link', 'https://example.com/中文'], ['textColor', '#aa3311'], ['highlightColor', '#ffe98a']]) {
    const spec = markSpecs[type], mark = schema.marks[type].create({ value });
    const [, attributes] = spec.toDOM(mark), dom = stubDOM();
    for (const [name, attribute] of Object.entries(attributes)) dom.setAttribute(name, attribute);
    assert.deepEqual(spec.parseDOM[0].getAttrs(dom), { value });
  }
});
