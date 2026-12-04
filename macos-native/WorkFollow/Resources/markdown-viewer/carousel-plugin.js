// Supports Antigravity-style ````carousel blocks separated by <!-- slide --> comments.

function carouselRule(state, startLine, endLine, silent) {
  const pos = state.bMarks[startLine] + state.tShift[startLine];
  const max = state.eMarks[startLine];
  if (state.sCount[startLine] - state.blkIndent >= 4) return false;

  const line = state.src.slice(pos, max);
  const openMatch = line.match(/^(`{3,})\s*carousel\s*$/i);
  if (!openMatch) return false;

  const fenceLen = openMatch[1].length;
  let nextLine = startLine + 1;
  let foundClose = false;

  while (nextLine < endLine) {
    const lPos = state.bMarks[nextLine] + state.tShift[nextLine];
    const lMax = state.eMarks[nextLine];
    if (lPos < lMax && state.sCount[nextLine] < state.blkIndent) break;
    const text = state.src.slice(lPos, lMax).trim();
    const closeMatch = text.match(/^(`{3,})\s*$/);
    if (closeMatch && closeMatch[1].length >= fenceLen) {
      foundClose = true;
      break;
    }
    nextLine += 1;
  }

  if (!foundClose) return false;
  if (silent) return true;

  const content = state.getLines(startLine + 1, nextLine, state.blkIndent, true);
  const slides = content
    .split(/^\s*<!--\s*slide\s*-->\s*$/gim)
    .map(part => part.trim())
    .filter(Boolean);

  if (!slides.length) return false;

  const token = state.push('carousel_block', 'div', 0);
  token.block = true;
  token.map = [startLine, nextLine + 1];
  token.meta = { slides };
  state.line = nextLine + 1;
  return true;
}

export function carouselPlugin(md) {
  md.block.ruler.before('fence', 'carousel_block', carouselRule, {
    alt: ['paragraph', 'reference', 'blockquote', 'list'],
  });

  md.renderer.rules.carousel_block = (tokens, idx, _options, env) => {
    const slides = tokens[idx].meta?.slides ?? [];
    const total = slides.length;
    const slidesHtml = slides.map((slideMd, index) => {
      const rendered = md.render(slideMd, env);
      const activeAttr = index === 0 ? ' data-active="true"' : ' hidden';
      return `<div class="md-carousel-slide" data-slide-index="${index}"${activeAttr}>${rendered}</div>`;
    }).join('');

    const dotsHtml = slides.map((_, index) =>
      `<button type="button" class="md-carousel-dot${index === 0 ? ' is-active' : ''}" data-carousel-dot="${index}" aria-label="第 ${index + 1} 页"></button>`
    ).join('');

    return `
<div class="md-carousel" data-carousel-total="${total}" data-carousel-index="0" tabindex="0">
  <div class="md-carousel-header">
    <span class="md-carousel-badge">幻灯片</span>
    <span class="md-carousel-counter">1 / ${total}</span>
    <div class="md-carousel-controls">
      <button type="button" class="md-carousel-btn" data-carousel-action="prev" aria-label="上一页" disabled>‹</button>
      <button type="button" class="md-carousel-btn" data-carousel-action="next" aria-label="下一页"${total <= 1 ? ' disabled' : ''}>›</button>
    </div>
  </div>
  <div class="md-carousel-track">${slidesHtml}</div>
  ${total > 1 ? `<div class="md-carousel-dots">${dotsHtml}</div>` : ''}
</div>\n`;
  };
}
