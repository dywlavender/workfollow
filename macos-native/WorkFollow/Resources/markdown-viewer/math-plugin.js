import katex from 'katex';

function isValidDollarDelim(state, pos) {
  const max = state.posMax;
  const prevChar = pos > 0 ? state.src.charCodeAt(pos - 1) : -1;
  const nextChar = pos + 1 <= max ? state.src.charCodeAt(pos + 1) : -1;

  let canOpen = true;
  let canClose = true;

  // Reject opening when followed by whitespace, and reject closing when preceded by whitespace
  // or followed by ASCII alphanumeric (e.g. currency "$100 ... $200" or next formula "$E").
  const isAsciiAlphaNum =
    (nextChar >= 0x30 && nextChar <= 0x39) ||
    (nextChar >= 0x41 && nextChar <= 0x5a) ||
    (nextChar >= 0x61 && nextChar <= 0x7a);
  if (prevChar === 0x20 /* space */ || prevChar === 0x09 /* tab */ || isAsciiAlphaNum) {
    canClose = false;
  }
  if (nextChar === 0x20 || nextChar === 0x09 || nextChar === 0x0a) {
    canOpen = false;
  }
  // Escaped opening dollar is handled by markdown-it escape rule, but guard anyway.
  if (prevChar === 0x5c /* \ */) {
    canOpen = false;
  }
  return { canOpen, canClose };
}

function inlineDollarMath(state, silent) {
  if (state.src.charCodeAt(state.pos) !== 0x24 /* $ */) return false;
  // Let block/double-dollar inline handle $$...$$
  if (state.src.charCodeAt(state.pos + 1) === 0x24) {
    return inlineDoubleDollarMath(state, silent);
  }

  const start = state.pos;
  const openDelim = isValidDollarDelim(state, start);
  if (!openDelim.canOpen) {
    if (!silent) state.pending += '$';
    state.pos += 1;
    return true;
  }

  let match = start + 1;
  while ((match = state.src.indexOf('$', match)) !== -1) {
    let pos = match - 1;
    while (pos >= start && state.src.charCodeAt(pos) === 0x5c) pos -= 1;
    // Odd number of backslashes means escaped \$
    if ((match - pos) % 2 === 0) {
      match += 1;
      continue;
    }
    break;
  }

  if (match === -1) {
    if (!silent) state.pending += '$';
    state.pos = start + 1;
    return true;
  }

  if (match - start === 1) {
    if (!silent) state.pending += '$$';
    state.pos = start + 2;
    return true;
  }

  const closeDelim = isValidDollarDelim(state, match);
  if (!closeDelim.canClose) {
    if (!silent) state.pending += '$';
    state.pos = start + 1;
    return true;
  }

  const content = state.src.slice(start + 1, match);
  if (content.includes('\n')) return false;

  if (!silent) {
    const token = state.push('math_inline', 'math', 0);
    token.markup = '$';
    token.content = content;
  }
  state.pos = match + 1;
  return true;
}

function inlineDoubleDollarMath(state, silent) {
  const start = state.pos;
  if (state.src.slice(start, start + 2) !== '$$') return false;
  let match = start + 2;
  while ((match = state.src.indexOf('$$', match)) !== -1) {
    let pos = match - 1;
    while (pos >= start && state.src.charCodeAt(pos) === 0x5c) pos -= 1;
    if ((match - pos) % 2 === 0) {
      match += 2;
      continue;
    }
    break;
  }
  if (match === -1) return false;
  const content = state.src.slice(start + 2, match).trim();
  if (!content) return false;
  if (!silent) {
    const token = state.push('math_inline_display', 'math', 0);
    token.markup = '$$';
    token.content = content;
  }
  state.pos = match + 2;
  return true;
}

function inlineParenMath(state, silent) {
  const start = state.pos;
  if (state.src.charCodeAt(start) !== 0x5c /* \ */) return false;
  const next = state.src.charCodeAt(start + 1);
  let closeSeq;
  let tokenType;
  if (next === 0x28 /* ( */) {
    closeSeq = '\\)';
    tokenType = 'math_inline';
  } else if (next === 0x5b /* [ */) {
    closeSeq = '\\]';
    tokenType = 'math_inline_display';
  } else {
    return false;
  }

  const end = state.src.indexOf(closeSeq, start + 2);
  if (end === -1) return false;
  const content = state.src.slice(start + 2, end).trim();
  if (!content) return false;

  if (!silent) {
    const token = state.push(tokenType, 'math', 0);
    token.markup = next === 0x28 ? '\\(' : '\\[';
    token.content = content;
  }
  state.pos = end + 2;
  return true;
}

function blockMath(state, startLine, endLine, silent) {
  let pos = state.bMarks[startLine] + state.tShift[startLine];
  let max = state.eMarks[startLine];

  if (pos + 2 > max) return false;
  const head = state.src.slice(pos, pos + 2);
  let closeMarker;
  if (head === '$$') {
    closeMarker = '$$';
  } else if (head === '\\[') {
    closeMarker = '\\]';
  } else {
    return false;
  }

  pos += 2;
  let firstLine = state.src.slice(pos, max);
  let found = false;
  let lastLine = '';
  let nextLine = startLine;

  if (firstLine.trim().endsWith(closeMarker)) {
    firstLine = firstLine.trim().slice(0, -closeMarker.length);
    found = true;
  }

  while (!found) {
    nextLine += 1;
    if (nextLine >= endLine) break;
    pos = state.bMarks[nextLine] + state.tShift[nextLine];
    max = state.eMarks[nextLine];
    if (pos < max && state.tShift[nextLine] < state.blkIndent) break;
    const lineText = state.src.slice(pos, max);
    if (lineText.trim().endsWith(closeMarker)) {
      const idx = lineText.lastIndexOf(closeMarker);
      lastLine = lineText.slice(0, idx);
      found = true;
    }
  }

  if (!found) return false;
  if (silent) return true;

  state.line = nextLine + 1;
  const token = state.push('math_block', 'math', 0);
  token.block = true;
  const middle = nextLine > startLine + 1
    ? state.getLines(startLine + 1, nextLine, state.tShift[startLine], true)
    : '';
  token.content = (
    (firstLine.trim() ? firstLine + '\n' : '') +
    middle +
    (lastLine.trim() ? lastLine : '')
  ).trim();
  token.map = [startLine, state.line];
  token.markup = head;
  return true;
}

function renderKatex(tex, displayMode) {
  try {
    return katex.renderToString(tex, {
      displayMode,
      throwOnError: false,
      strict: 'ignore',
      trust: false,
    });
  } catch {
    const escaped = tex
      .replace(/&/g, '&amp;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;');
    return `<code class="md-math-error">${escaped}</code>`;
  }
}

export function mathPlugin(md) {
  md.inline.ruler.after('escape', 'math_inline_dollar', inlineDollarMath);
  md.inline.ruler.before('escape', 'math_inline_paren', inlineParenMath);
  md.block.ruler.after('blockquote', 'math_block', blockMath, {
    alt: ['paragraph', 'reference', 'blockquote', 'list'],
  });

  md.renderer.rules.math_inline = (tokens, idx) =>
    `<span class="md-math-inline">${renderKatex(tokens[idx].content, false)}</span>`;
  md.renderer.rules.math_inline_display = (tokens, idx) =>
    `<span class="md-math-display">${renderKatex(tokens[idx].content, true)}</span>`;
  md.renderer.rules.math_block = (tokens, idx) =>
    `<div class="md-math-block">${renderKatex(tokens[idx].content, true)}</div>\n`;
}
