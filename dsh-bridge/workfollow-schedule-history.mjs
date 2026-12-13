import { isSafeId } from './workfollow-user-files.mjs';

const path = '/workfollow-schedule-history';
const scheduleBundle = '@deepseek-ai/dsh-client-ui-schedule/client.js';
const bundleParameter = '&wf-schedule-history=4';
const nativeHistoryAction = 'disabled:!availableSessionIds.includes(record.targetSessionId),onClick:()=>{onOpenSession(record.targetSessionId)}';
const readOnlyHistoryAction = `onClick:()=>{window.open(new URL(${JSON.stringify(path.slice(1) + '/')}+encodeURIComponent(record.targetSessionId),location.href),"_blank","noopener")}`;

// This is the same pinned Alpha.3 editor used by the native manager and task tabs.
const targetRow = 'draft.target!==`session`&&(0,react_jsx_runtime.jsx)(RuleSelectRow,';
const permissionRow = '(0,react_jsx_runtime.jsx)("p",{className:TaskManagerPage_module_css_default.detailNotice,role:"status",children:draft.target==="session"?"执行权限 · 沿用目标对话，完全权限下可写入文件并执行脚本":"执行权限 · 独立只读会话，不能修改代码或执行脚本"}),';

// DSH's task schema has no extension fields. Keep the choice in the persisted
// reminder, separate from the editable instruction and from model arguments.
const reportChoices = {
  issues_only: '仅发现问题时通知',
  always: '每次通知全员',
  never: '仅保存报告',
};

export function wfReportDraft(prompt, choices = reportChoices) {
  for (const [policy, label] of Object.entries(choices)) {
    const prefix = '【报告通知】' + label + '\n';
    if (prompt.startsWith(prefix)) return { policy, text: prompt.slice(prefix.length) };
  }
  return { policy: 'issues_only', text: prompt };
}

export function wfReportPrompt(text, policy, choices = reportChoices) {
  return policy === 'issues_only' ? text : '【报告通知】' + choices[policy] + '\n' + text;
}

const promptInput = 'value:draft.prompt,onChange:event=>{change({prompt:event.target.value})}';
const targetChange = 'change({target:value,sessionId:';
const reportRow = `draft.target==="new"&&(0,react_jsx_runtime.jsx)(RuleSelectRow,{
  label:"报告通知（站内及外部）",disabled,
  value:wfReportDraft(draft.prompt).policy,
  current:reportChoices[wfReportDraft(draft.prompt).policy],
  items:Object.entries(reportChoices).map(([id,label])=>({id,label})),
  onChange:policy=>change({prompt:wfReportPrompt(wfReportDraft(draft.prompt).text,policy)})
}),`;

export function renderScheduleBundle(script) {
  if (![nativeHistoryAction, targetRow, promptInput, targetChange].every(part => script.includes(part))) {
    throw new Error('不支持当前 DSH 定时任务界面，请检查 DSH 版本。');
  }
  const helpers = `const reportChoices=${JSON.stringify(reportChoices)};
${wfReportDraft}
${wfReportPrompt}
`;
  return helpers + script
    .replace(promptInput, 'value:wfReportDraft(draft.prompt).text,onChange:event=>{change({prompt:wfReportPrompt(event.target.value,wfReportDraft(draft.prompt).policy)})}')
    .replace('draft.prompt.trim()===``', 'wfReportDraft(draft.prompt).text.trim()===``')
    .replace(targetChange, 'change({target:value,prompt:wfReportDraft(draft.prompt).text,sessionId:')
    .replace('previous=original?.target.kind===`session`?', 'previous=original?.target.kind!==draft.target?')
    .replace(nativeHistoryAction, readOnlyHistoryAction)
    .replace(targetRow, permissionRow + reportRow + targetRow)
    .replace('请根据需求创建一个自动化任务。', '请创建自动化任务，并说明执行权限。独立会话只读，复用当前会话时沿用当前权限。');
}

export function connectScheduleHistory(clientModules) {
  const { graphFor, fetchBundle } = clientModules;
  const rewrite = (row) => row.url?.includes(scheduleBundle) ? { ...row, url: row.url + bundleParameter } : row;

  clientModules.graphFor = function (principal) {
    const graph = graphFor.call(this, principal);
    if (principal?.kind !== 'owner') return graph;
    return { ...graph, entries: graph.entries.map(rewrite), batches: graph.batches.map(rewrite) };
  };
  clientModules.fetchBundle = async function (request) {
    if (!request.url.includes(scheduleBundle) || !request.url.endsWith(bundleParameter)) {
      return fetchBundle.call(this, request);
    }
    const url = request.url.slice(0, -bundleParameter.length);
    const response = await fetchBundle.call(this, new Request(url, request));
    if (!response.ok || request.method !== 'GET') return response;
    const script = await response.text();
    // Alpha.3 enables the history button only for IDs in the ordinary chat list.
    return new Response(renderScheduleBundle(script), {
      headers: { 'content-type': 'text/javascript; charset=utf-8', 'cache-control': 'private, no-store' },
    });
  };
  return () => Object.assign(clientModules, { graphFor, fetchBundle });
}

function escapeHtml(value) {
  return String(value).replace(/[&<>"']/gu, (char) => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
  })[char]);
}

export function reminderPrompt(text) {
  const serialized = /^reminder_prompt_json: (.+)$/mu.exec(text)?.[1];
  if (!serialized) return text;
  try {
    const prompt = JSON.parse(serialized);
    return typeof prompt === 'string' ? prompt : text;
  } catch {
    return text;
  }
}

function renderMessages(records) {
  return records.flatMap(({ event }) => {
    const scheduledPrompt = event.type === 'user/message' && event.data?.source?.kind === 'schedule';
    const answer = event.type === 'assistant/message';
    if (!scheduledPrompt && !answer) return [];
    const blocks = (answer ? event.data?.message : event.data)?.content;
    if (!Array.isArray(blocks)) return [];
    const raw = blocks.filter((part) => part.type === 'text').map((part) => part.text).join('\n');
    const text = scheduledPrompt ? reminderPrompt(raw) : raw;
    if (!text) return [];
    return `<section><h2>${answer ? '助手' : '定时任务'}</h2><p>${escapeHtml(text).replace(/\r?\n/gu, '<br>')}</p></section>`;
  }).join('');
}

export function registerScheduleHistory(webServer, { authenticateRequest, owners, readPage }) {
  return webServer.register({
    kind: 'prefix', path, auth: 'anonymous',
    async handler(req, res) {
      const actor = authenticateRequest(req);
      if ('rejection' in actor) { res.writeHead(actor.rejection).end(); return; }
      if (req.method !== 'GET') { res.writeHead(405, { allow: 'GET' }).end(); return; }
      const url = new URL(req.url, 'http://localhost');
      const sessionId = url.pathname.slice(path.length + 1);
      const record = owners.get(sessionId);
      if (!actor.isOwner || !isSafeId(sessionId) || !record?.isScheduled) {
        res.writeHead(403, { 'cache-control': 'no-store' }).end('无法查看该巡检会话');
        return;
      }
      const before = url.searchParams.get('before');
      if (before !== null && (!/^\d{1,12}$/u.test(before) || Number(before) < 1)) {
        res.writeHead(400).end('历史页码无效');
        return;
      }
      const control = new AbortController();
      res.once('close', () => control.abort());
      const page = await readPage(actor, sessionId, before === null ? undefined : Number(before), control.signal);
      const oldest = page.records[0]?.event.seq;
      const previous = page.hasMore && oldest ? `<p><a href="?before=${oldest}">更早的记录</a></p>` : '';
      const content = renderMessages(page.records) || '<p>此页暂无消息。</p>';
      res.writeHead(200, {
        'content-type': 'text/html; charset=utf-8', 'cache-control': 'private, no-store',
        'content-security-policy': "default-src 'none'; base-uri 'none'; frame-ancestors 'self'",
        'x-content-type-options': 'nosniff',
      });
      res.end(`<!doctype html><html lang="zh-CN"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>巡检会话 · 只读</title><main><h1>巡检会话 · 只读</h1>${previous}${content}</main></html>`);
    },
  });
}
