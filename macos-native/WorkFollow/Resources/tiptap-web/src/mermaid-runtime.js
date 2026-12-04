import DOMPurify from 'dompurify';
import mermaid from 'mermaid';

let renderQueue = Promise.resolve();
let theme;
const cachedDiagrams = new Map();
let graphID = 0;

window.renderNoteMermaid = function renderMermaid(source, dark) {
  const key = (dark ? 'dark\n' : 'light\n') + source;
  const task = renderQueue.then(async () => {
    if (cachedDiagrams.has(key)) return cachedDiagrams.get(key);
    if (theme !== dark) {
      mermaid.initialize({
        startOnLoad: false, theme: 'base', securityLevel: 'strict', htmlLabels: false,
        fontFamily: '-apple-system, BlinkMacSystemFont, sans-serif',
        flowchart: { htmlLabels: false, useMaxWidth: true, curve: 'basis' },
        sequence: { useMaxWidth: true, actorMargin: 42, messageMargin: 34 },
        themeVariables: {
          darkMode: dark, background: dark ? '#202226' : '#ffffff',
          mainBkg: dark ? '#2d343f' : '#eff3f7', primaryColor: dark ? '#2d343f' : '#eff3f7',
          primaryTextColor: dark ? '#edf1f5' : '#243244',
          primaryBorderColor: dark ? '#798595' : '#aebaca',
          lineColor: dark ? '#b0becd' : '#637488',
          secondaryColor: dark ? '#353942' : '#f5f7fa', tertiaryColor: dark ? '#323943' : '#e6edf4',
          actorBkg: dark ? '#2d343f' : '#eff3f7', actorBorder: dark ? '#798595' : '#aebaca',
          actorTextColor: dark ? '#edf1f5' : '#243244', signalColor: dark ? '#d2dbe5' : '#4d6176',
          signalTextColor: dark ? '#edf1f5' : '#243244',
          noteBkgColor: dark ? '#35373b' : '#f7f4e9', noteTextColor: dark ? '#e6e0cd' : '#494136',
        },
      });
      theme = dark;
    }
    const id = 'note-mermaid-' + ++graphID;
    try {
      const { svg } = await mermaid.render(id, source);
      const clean = DOMPurify.sanitize(svg, { USE_PROFILES: { svg: true, svgFilters: true }, ADD_TAGS: ['style'] });
      if (cachedDiagrams.size >= 48) cachedDiagrams.delete(cachedDiagrams.keys().next().value);
      cachedDiagrams.set(key, clean);
      return clean;
    } finally {
      document.getElementById('d' + id)?.remove();
      document.getElementById('i' + id)?.remove();
    }
  });
  renderQueue = task.catch(() => undefined);
  return task;
};
