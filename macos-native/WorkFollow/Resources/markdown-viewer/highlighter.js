import { createHighlighterCoreSync } from 'shiki/core';
import { createJavaScriptRegexEngine } from 'shiki/engine/javascript';
import githubLight from '@shikijs/themes/github-light';
import githubDark from '@shikijs/themes/github-dark';

import langBash from '@shikijs/langs/bash';
import langC from '@shikijs/langs/c';
import langCpp from '@shikijs/langs/cpp';
import langCss from '@shikijs/langs/css';
import langDart from '@shikijs/langs/dart';
import langDiff from '@shikijs/langs/diff';
import langDockerfile from '@shikijs/langs/dockerfile';
import langGo from '@shikijs/langs/go';
import langGraphql from '@shikijs/langs/graphql';
import langHtml from '@shikijs/langs/html';
import langIni from '@shikijs/langs/ini';
import langJava from '@shikijs/langs/java';
import langJavascript from '@shikijs/langs/javascript';
import langJson from '@shikijs/langs/json';
import langJsonc from '@shikijs/langs/jsonc';
import langJsx from '@shikijs/langs/jsx';
import langKotlin from '@shikijs/langs/kotlin';
import langLua from '@shikijs/langs/lua';
import langMakefile from '@shikijs/langs/makefile';
import langMarkdown from '@shikijs/langs/markdown';
import langObjectiveC from '@shikijs/langs/objective-c';
import langPhp from '@shikijs/langs/php';
import langPython from '@shikijs/langs/python';
import langRuby from '@shikijs/langs/ruby';
import langRust from '@shikijs/langs/rust';
import langScss from '@shikijs/langs/scss';
import langSql from '@shikijs/langs/sql';
import langSvelte from '@shikijs/langs/svelte';
import langSwift from '@shikijs/langs/swift';
import langToml from '@shikijs/langs/toml';
import langTsx from '@shikijs/langs/tsx';
import langTypescript from '@shikijs/langs/typescript';
import langVue from '@shikijs/langs/vue';
import langXml from '@shikijs/langs/xml';
import langYaml from '@shikijs/langs/yaml';

const LANG_ALIASES = {
  sh: 'bash',
  shell: 'bash',
  zsh: 'bash',
  shellscript: 'bash',
  js: 'javascript',
  mjs: 'javascript',
  cjs: 'javascript',
  ts: 'typescript',
  mts: 'typescript',
  cts: 'typescript',
  py: 'python',
  rb: 'ruby',
  rs: 'rust',
  kt: 'kotlin',
  yml: 'yaml',
  md: 'markdown',
  objc: 'objective-c',
  'obj-c': 'objective-c',
  'c++': 'cpp',
  cc: 'cpp',
  cxx: 'cpp',
  h: 'c',
  hpp: 'cpp',
  docker: 'dockerfile',
  make: 'makefile',
  gql: 'graphql',
  svg: 'xml',
  plist: 'xml',
};

const DISPLAY_LABELS = {
  javascript: 'JavaScript',
  typescript: 'TypeScript',
  tsx: 'TSX',
  jsx: 'JSX',
  swift: 'Swift',
  python: 'Python',
  bash: 'Shell',
  json: 'JSON',
  jsonc: 'JSONC',
  yaml: 'YAML',
  toml: 'TOML',
  html: 'HTML',
  css: 'CSS',
  scss: 'SCSS',
  sql: 'SQL',
  go: 'Go',
  rust: 'Rust',
  c: 'C',
  cpp: 'C++',
  java: 'Java',
  kotlin: 'Kotlin',
  ruby: 'Ruby',
  php: 'PHP',
  markdown: 'Markdown',
  diff: 'Diff',
  dockerfile: 'Dockerfile',
  xml: 'XML',
  graphql: 'GraphQL',
  'objective-c': 'Objective-C',
  makefile: 'Makefile',
  ini: 'INI',
  lua: 'Lua',
  dart: 'Dart',
  vue: 'Vue',
  svelte: 'Svelte',
  text: '纯文本',
  plaintext: '纯文本',
};

let highlighter;
let loadedLangs;

function ensureHighlighter() {
  if (highlighter) return highlighter;
  highlighter = createHighlighterCoreSync({
    themes: [githubLight, githubDark],
    langs: [
      langBash, langC, langCpp, langCss, langDart, langDiff, langDockerfile,
      langGo, langGraphql, langHtml, langIni, langJava, langJavascript,
      langJson, langJsonc, langJsx, langKotlin, langLua, langMakefile,
      langMarkdown, langObjectiveC, langPhp, langPython, langRuby, langRust,
      langScss, langSql, langSvelte, langSwift, langToml, langTsx,
      langTypescript, langVue, langXml, langYaml,
    ],
    engine: createJavaScriptRegexEngine({ forgiving: true }),
  });
  loadedLangs = new Set(highlighter.getLoadedLanguages());
  return highlighter;
}

export function normalizeLang(raw) {
  const token = String(raw || '').trim().split(/\s+/)[0].toLowerCase();
  if (!token) return '';
  return LANG_ALIASES[token] || token;
}

export function formatLangLabel(raw) {
  const normalized = normalizeLang(raw);
  if (!normalized) return '代码';
  return DISPLAY_LABELS[normalized] || raw.trim().split(/\s+/)[0];
}

export function escapeHtml(str) {
  return String(str)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}

export function highlightCode(code, rawLang) {
  const lang = normalizeLang(rawLang);
  const trimmed = code.endsWith('\n') ? code.slice(0, -1) : code;
  try {
    const shiki = ensureHighlighter();
    if (lang && loadedLangs.has(lang)) {
      return shiki.codeToHtml(trimmed, {
        lang,
        themes: { light: 'github-light', dark: 'github-dark' },
        defaultColor: 'light',
      });
    }
  } catch {
    // Fall back to plain escaped code block below.
  }
  return `<pre class="shiki md-plain-code"><code>${escapeHtml(trimmed)}</code></pre>`;
}
