import { httpUrl, readJson, reportHeaders } from './automation/config.mjs'

export const TEAM_REPORT_TOOL = 'wf_send_team_report'

// Publishing a conversation needs no Git mirrors or automation configuration.
function backendUrl(configured) {
  const automation = process.env.WF_DSH_AUTOMATION_CONFIG || new URL('./automation/automation.json', import.meta.url)
  const base = configured || readJson(automation, {}).workfollow_api_url || 'http://127.0.0.1:8123'
  return httpUrl(base, 'workfollow_api_url')
}

export function publicationResult(published) {
  const external = published.reduce((sum, team) => sum + (team.external_count ?? 0), 0)
  const inApp = published.reduce((sum, team) => sum + (team.in_app_count ?? 0), 0)
  return {
    ok: true, published, in_app_count: inApp, external_count: external,
    notified: published.some((team) => team.notified === true),
    ...(external ? { message: '外部通知已加入发送队列，尚未确认送达。' }
      : inApp ? { message: '已发站内通知，外部通知未入队，请检查外部接口配置。' }
        : published.every(team => team.deduplicated) ? { message: '报告已发布，本次未重复通知。' } : {}),
  }
}

export function registerTeamReportTool(ctx, cfg, senderFor) {
  return ctx.tools.register({
    name: TEAM_REPORT_TOOL,
    description: '用户明确要求发送、推送或发布报告给团队时调用。按团队全名将 Markdown 发布到团队知识，并通过站内和外部接口通知全体有效成员。未指定团队请询问，不猜测。多团队一次提交。仅保存或生成下载链接时不要调用。回复中列出团队、报告链接和实际入队数，入队不代表送达。',
    parameters: {
      type: 'object', additionalProperties: false,
      properties: {
        team_names: { type: 'array', minItems: 1, maxItems: 100, items: { type: 'string', minLength: 1, maxLength: 200 }, description: '用户指定的 WorkFollow 团队全名列表' },
        title: { type: 'string', minLength: 1, maxLength: 200 },
        summary: { type: 'string', minLength: 1, maxLength: 120, description: '外部通知摘要，最多 120 字' },
        markdown: { type: 'string', minLength: 1, description: '报告完整正文' },
      },
      required: ['team_names', 'title', 'summary', 'markdown'],
    },
    output: {
      schema: { type: 'object', additionalProperties: true },
      render: (_args, result) => [{ type: 'text', text: JSON.stringify(result) }],
    },
    async execute({ team_names, title, summary, markdown }, exec) {
      const session = exec.agent?.session
      const sender = senderFor(session?.id)
      if (!sender || session.header?.parentSession) throw new Error('请在本人对话中发送团队报告。')
      const observation = await ctx.get('sessionQuery').observeSession(session.id, {
        signal: exec.signal, projectionMode: 'none',
      })
      let message
      try {
        const events = observation.events
        const turn = events.findLastIndex(event => event.type === 'turn/start')
        if (turn >= 0) message = events.slice(turn + 1).findLast(event =>
          event.type === 'user/message' && event.data?.source?.kind === 'user')
      } finally {
        observation[Symbol.dispose]()
      }
      if (!message?.data?.id || message.data.source.principal?.id !== sender) {
        throw new Error('请从当前对话直接发送团队报告。')
      }
      // A model can retry with a different call ID. Deduplicate by user message and receiving team.
      const key = ['chat', sender, session.id, message.data.id].join(':')
      const response = await fetch(backendUrl(cfg.workfollowUrl) + '/api/dsh/reports/send', {
        method: 'POST', redirect: 'error',
        headers: { 'content-type': 'application/json', ...reportHeaders(cfg.internalToken, cfg.reportPublicUrl) },
        body: JSON.stringify({ team_names, title, summary, markdown, sender_id: sender, idempotency_key: key }),
        signal: AbortSignal.any([exec.signal, AbortSignal.timeout(30_000)]),
      })
      const body = await response.json().catch(() => null)
      if (!response.ok || !body?.ok || body.idempotency_key !== key || !body.published?.length) {
        const detail = typeof body?.detail === 'string' ? body.detail : '请检查服务版本和报告内容'
        throw new Error('WorkFollow 未确认发送（HTTP ' + response.status + '）' + detail)
      }
      return publicationResult(body.published)
    },
  })
}
