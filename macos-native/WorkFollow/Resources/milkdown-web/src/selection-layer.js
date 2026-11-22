// 选区高亮层的几何计算（纯函数，可单测）。
//
// 为什么自绘：WebKit 的 ::selection 绘制在块边界/自绘元素/contenteditable=false
// 按钮上的行为各不相同——失焦时用「隐藏选区」样式重绘成黑块、容器与行内双层
// 叠加半透明色出现两种深浅、user-select:none 内容留下白缺口、绝对定位 marker
// 的选区盒与行盒差 1px 突出。CSS 规则逐条堵不住，原生选区整体透明 + 自绘图层
// 是 ProseMirror 社区的标准模式（CodeMirror 的 drawSelection 同款思路）。
//
// 输入：range.getClientRects() 的行盒矩形（视口坐标，随元素类型不规则）。
// 输出：涂色矩形序列——行盒按纵向归并成带（同带取横向并集），相邻带之间
// 的块间隙（margin 区域，WebKit 永不绘制）补一条与相邻两行等宽的矩形，
// 左缘钳制到正文起点（把手沟槽 ⋮⋮/H2 不参与选区底色）。
export function selectionPieces(clientRects, { contentLeft = 0, tolerance = 2 } = {}) {
  const rects = Array.from(clientRects)
    .filter(rect => rect.width > 0 && rect.height > 0)
    .map(rect => ({ top: rect.top, bottom: rect.bottom, left: Math.max(rect.left, contentLeft),
      right: Math.max(rect.right, contentLeft) }))
    .sort((a, b) => a.top - b.top || a.left - b.left);
  const bands = [];
  for (const rect of rects) {
    const last = bands[bands.length - 1];
    if (last && rect.top - last.bottom < tolerance) {
      last.top = Math.min(last.top, rect.top); last.bottom = Math.max(last.bottom, rect.bottom);
      last.left = Math.min(last.left, rect.left); last.right = Math.max(last.right, rect.right);
    } else bands.push(rect);
  }
  const pieces = [];
  for (let index = 0; index < bands.length; index++) {
    const band = bands[index];
    pieces.push(band);
    const next = bands[index + 1];
    if (next && next.top - band.bottom > tolerance) {
      pieces.push({ top: band.bottom, bottom: next.top,
        left: Math.min(band.left, next.left), right: Math.max(band.right, next.right) });
    }
  }
  // 归一成 left/top/width/height 的绘制矩形（调用方直接进 style）
  return pieces.map(piece => ({ left: piece.left, top: piece.top,
    width: piece.right - piece.left, height: piece.bottom - piece.top }));
}
