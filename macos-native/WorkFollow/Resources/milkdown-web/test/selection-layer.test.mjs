import { test } from 'node:test';
import assert from 'node:assert/strict';
import { selectionPieces } from '../src/selection-layer.js';

const rect = (top, left, width = 400, height = 18) =>
  ({ top, left, right: left + width, bottom: top + height, width, height });

test('单行选区：左缘钳制到正文起点，把手沟槽不被涂色', () => {
  // 行盒矩形从 -20 开始（WebKit 行盒伸进把手沟槽）——钳回正文起点 0
  const pieces = selectionPieces([rect(0, -20)], { contentLeft: 0 });
  assert.equal(pieces.length, 1);
  assert.equal(pieces[0].left, 0);
  assert.equal(pieces[0].width, 380);
  assert.equal(pieces[0].height, 18);
});

test('跨块选区：相邻带之间的块间隙补条连成一片', () => {
  // 标题（28 高）与两个列表行（各 18 高）之间有 10px 段落间距——WebKit 不绘制 margin
  const rects = [rect(0, 0, 500, 28), rect(38, 0, 500, 18), rect(66, 0, 500, 18)];
  const pieces = selectionPieces(rects);
  assert.equal(pieces.length, 5, '行、补条、行、补条、行');
  assert.equal(pieces[0].height, 28);
  assert.equal(pieces[1].top, 28);
  assert.equal(pieces[1].height, 10, '间隙补条精确填满 10px');
  assert.equal(pieces[2].top, 38);
  assert.equal(pieces[2].height, 18);
  assert.equal(pieces[3].top, 56);
  assert.equal(pieces[3].height, 10);
  assert.equal(pieces[4].top, 66);
  assert.equal(pieces[4].height, 18);
});

test('间隙补条宽度取相邻两行的横向并集', () => {
  // 标题行窄、正文行宽：补条左缘取更小的那个（跟正文对齐）
  const rects = [rect(0, 0, 120, 28), rect(38, 0, 500, 18)];
  const pieces = selectionPieces(rects);
  assert.equal(pieces[1].left, 0);
  assert.equal(pieces[1].width, 500);
});

test('缩进行（正文起点右移）的左缘不被裁掉', () => {
  // 二级缩进行 rect.left=40 > contentLeft=0：保持原位
  const pieces = selectionPieces([rect(0, 40, 400, 18)], { contentLeft: 0 });
  assert.equal(pieces[0].left, 40);
});

test('完全选中的块高度对齐行盒（marker 选区盒不突出）', () => {
  // 上一轮 bug：marker 盒 19px vs 行盒 18px 差 1px 突出——统一以行盒为准
  const pieces = selectionPieces([rect(0, 0, 400, 18)]);
  assert.equal(pieces[0].height, 18);
});

test('零尺寸矩形被过滤，空输入返回空', () => {
  assert.deepEqual(selectionPieces([rect(0, 0, 0, 18)]), []);
  assert.deepEqual(selectionPieces([]), []);
});

test('同一行多个行盒片段归并为一条带（取横向并集）', () => {
  // 富文本行里粗体/普通片段会拆成多个 rect
  const pieces = selectionPieces([rect(0, 0, 100, 18), rect(0, 100, 80, 18)]);
  assert.equal(pieces.length, 1);
  assert.equal(pieces[0].left, 0);
  assert.equal(pieces[0].width, 180);
});
