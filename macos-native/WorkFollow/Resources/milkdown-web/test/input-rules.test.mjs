import { test } from 'node:test';
import assert from 'node:assert/strict';
import { inputRuleSpecs, suppressed } from '../src/input-rules.js';

// 输入规则矩阵：每条 markdown 前缀在扁平块模型上触发正确的 kind/mark，
// 抑制谓词（代码块、divider 行尾、italic/underline 连字保护）逐条锁死。

const find = name => assert.ok(inputRuleSpecs.find(spec => spec.name === name), `缺少规则 ${name}`);

function matchRule(name, text) {
  const spec = inputRuleSpecs.find(rule => rule.name === name);
  return spec.pattern.exec(text);
}

test('标题：1-6 级捕获，7 级不触发', () => {
  find('heading');
  for (const level of [1, 2, 3, 4, 5, 6]) {
    const match = matchRule('heading', '#'.repeat(level) + ' ');
    assert.ok(match, `H${level} 应触发`);
    assert.deepEqual(inputRuleSpecs.find(s => s.name === 'heading').attrs(match),
      { kind: 'heading', level });
  }
  assert.equal(matchRule('heading', '####### '), null);
  assert.equal(matchRule('heading', '#没有空格'), null);
});

test('列表三兄弟：bullet 通配、ordered 捕获起始编号、checklist 大小写', () => {
  find('bullet');
  for (const prefix of ['- ', '* ', '+ ']) assert.ok(matchRule('bullet', prefix), prefix);
  const ordered = matchRule('ordered', '3. ');
  assert.deepEqual(inputRuleSpecs.find(s => s.name === 'ordered').attrs(ordered),
    { kind: 'ordered', listStart: 3 });
  const unchecked = matchRule('checklist', '[ ] ');
  const checked = matchRule('checklist', '[X] ');
  assert.deepEqual(inputRuleSpecs.find(s => s.name === 'checklist').attrs(unchecked),
    { kind: 'checklist', checked: false });
  assert.deepEqual(inputRuleSpecs.find(s => s.name === 'checklist').attrs(checked),
    { kind: 'checklist', checked: true });
});

test('引用与代码围栏', () => {
  find('quote'); find('code');
  assert.ok(matchRule('quote', '> '));
  assert.ok(matchRule('code', '```'));
  assert.ok(matchRule('code', '```'));
});

test('divider：三种横线，但必须独占一行', () => {
  find('divider');
  const spec = inputRuleSpecs.find(s => s.name === 'divider');
  assert.ok(spec.pattern.exec('---'));
  assert.ok(spec.pattern.exec('***'));
  assert.ok(spec.pattern.exec('___'));
  assert.equal(spec.pattern.exec('-- -'), null);
  assert.equal(suppressed(spec, { parentKind: 'paragraph', atLineEnd: false }), true,
    'divider 只在行尾触发');
  assert.equal(suppressed(spec, { parentKind: 'paragraph', atLineEnd: true }), false);
});

test('行内标记：加粗先于斜体的顺序锁定', () => {
  // ** 必须先于 *：顺序错了 **x** 会先命中 italic
  const names = inputRuleSpecs.map(spec => spec.name);
  const boldIndex = names.indexOf('bold');
  const italicIndex = names.indexOf('italic');
  assert.ok(boldIndex < italicIndex, 'bold 必须排在 italic 前');
  const boldMatch = matchRule('bold', '**知识树**');
  assert.equal(boldMatch[1], '知识树');
  assert.equal(inputRuleSpecs.find(s => s.name === 'bold').mark, 'bold');
});

test('行内标记矩阵：删除线/行内代码/高亮双别名/下划线', () => {
  assert.equal(matchRule('strikethrough', '~~删除~~')[1], '删除');
  assert.equal(matchRule('inline-code', '`片段`')[1], '片段');
  assert.equal(matchRule('highlight', '==重点==')[1], '重点');
  assert.equal(matchRule('highlight-colon', '::重点::')[1], '重点');
  assert.equal(matchRule('underline', '~下划线~')[1], '下划线');
});

test('链接：捕获文本与地址', () => {
  find('link');
  const match = matchRule('link', '[笔记](https://example.com/a)');
  assert.equal(match[1], '笔记');
  assert.equal(match[2], 'https://example.com/a');
});

test('抑制：代码块内一切触发失效', () => {
  const context = { parentKind: 'code', atLineEnd: true, precedingChar: null };
  for (const spec of inputRuleSpecs) {
    assert.equal(suppressed(spec, context), true, `${spec.name} 应被代码块抑制`);
  }
});

test('抑制：italic/underline 的连字保护（snake_case、a*b*c）', () => {
  const italic = inputRuleSpecs.find(s => s.name === 'italic-underscore');
  const underline = inputRuleSpecs.find(s => s.name === 'underline');
  // 连字保护针对「打完 x 紧接着补 _」的路径：触发字符 = match[0][0]。
  const underscoreMatch = italic.pattern.exec('词_注_');
  assert.equal(underscoreMatch[0][0], '_');
  assert.equal(suppressed(italic, { parentKind: 'paragraph', precedingChar: '_', match: underscoreMatch }), true);
  assert.equal(suppressed(italic, { parentKind: 'paragraph', precedingChar: 'a', match: underscoreMatch }), false);
  const tildeMatch = underline.pattern.exec('草~稿~');
  assert.equal(suppressed(underline, { parentKind: 'paragraph', precedingChar: '~', match: tildeMatch }), true);
  // bold/highlight 没有连字保护（历史行为保持）
  const bold = inputRuleSpecs.find(s => s.name === 'bold');
  assert.equal(bold.repeatGuard, undefined);
});

test('抑制外的默认路径：普通段落上下文全部放行', () => {
  for (const spec of inputRuleSpecs.filter(s => s.type !== 'divider')) {
    assert.equal(suppressed(spec, { parentKind: 'paragraph', atLineEnd: true, precedingChar: null }), false);
  }
});
