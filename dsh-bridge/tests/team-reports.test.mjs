import assert from 'node:assert/strict'
import test from 'node:test'
import { registerTeamReportTool } from '../workfollow-team-reports.mjs'
import { reminderPrompt, wfReportDraft, wfReportPrompt } from '../workfollow-schedule-history.mjs'

test('chat reports use the WorkFollow principal and keep one key through DSH system reminders', async (t) => {
  const events = [
    { type: 'turn/start' },
    { type: 'user/message', data: { id: 'first', source: { kind: 'user', principal: { id: 'member' } } } },
  ]
  const ctx = {
    tools: { register: entry => entry },
    get: () => ({ observeSession: async () => ({ events, [Symbol.dispose]() {} }) }),
  }
  const tool = registerTeamReportTool(ctx, { workfollowUrl: 'http://localhost:8123', internalToken: 'fixture', reportPublicUrl: 'https://browser.test:8443/dsh/' }, () => 'member')
  const exec = { agent: { session: { id: 'chat' } }, signal: new AbortController().signal }
  const calls = []
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(url, 'http://localhost:8123/api/dsh/reports/send')
    assert.equal(options.headers['x-wf-report-origin'], 'https://browser.test:8443')
    const body = JSON.parse(options.body)
    assert.equal(body.sender_id, 'member')
    assert.equal(body.team_ids, undefined)
    assert.deepEqual(body.team_names, ['研发组'])
    calls.push(body.idempotency_key)
    return Response.json({ ok: true, idempotency_key: body.idempotency_key, published: [
      { team_name: '研发组', in_app_count: 2, external_count: 2, notified: true },
    ] })
  })
  const args = { team_names: ['研发组'], title: '测试', markdown: '正文', summary: '摘要', sender_id: 'other', team_ids: ['other'] }
  assert.equal((await tool.execute(args, exec)).external_count, 2)
  events.push({ type: 'user/message', data: { id: 'auto', source: { kind: 'system' } } })
  await tool.execute(args, exec)
  assert.equal(calls[0], calls[1])
  events.push({ type: 'turn/start' }, { type: 'user/message', data: { id: 'second', source: { kind: 'user', principal: { id: 'member' } } } })
  await tool.execute(args, exec)
  assert.notEqual(calls[1], calls[2])
  events.push({ type: 'turn/start' }, { type: 'user/message', data: { source: { kind: 'schedule' } } })
  await assert.rejects(tool.execute(args, exec), /当前对话/)
  assert.equal(calls.length, 3)
})

test('notification choices round trip through the native schedule reminder without changing the editable text', () => {
  for (const policy of ['always', 'issues_only', 'never']) {
    const text = '检查 SITA\n发布报告。'
    const stored = wfReportPrompt(text, policy)
    const reminder = '[SCHEDULE REMINDER]\nreminder_prompt_json: ' + JSON.stringify(stored)
    assert.deepEqual(wfReportDraft(reminderPrompt(reminder)), { policy, text })
    assert.equal(wfReportPrompt(text, 'issues_only'), text)
  }
})

test('report links ignore invalid URLs and local bridge defaults', async () => {
  const { reportHeaders } = await import('../automation/config.mjs')
  for (const url of ['', 'http://127.0.0.1:8123/dsh/', 'http://localhost/dsh/', 'file:///dsh/', 'https://user@example.test/dsh/']) {
    assert.deepEqual(reportHeaders('fixture', url), { 'x-wf-internal-token': 'fixture' })
  }
})
