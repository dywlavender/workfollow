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

test('review tool binds sender, verifies fields and retries with the same key',async t=>{
  const {registerReviewTool}=await import('../workfollow-team-reports.mjs')
  const {MEMBER_CHAT_TOOLS,ADMIN_CHAT_TOOLS,PATROL_ALLOWED_TOOLS}=await import('../workfollow-authz.mjs')
  const events=[{type:'turn/start'},{type:'user/message',data:{id:'msg',source:{kind:'user',principal:{id:'alice'}}}}]
  const ctx={tools:{register:t=>t},get:()=>({observeSession:async()=>({events,[Symbol.dispose](){}})})}
  const tool=registerReviewTool(ctx,{workfollowUrl:'http://localhost:8123',internalToken:'test'},()=> 'alice')
  assert(MEMBER_CHAT_TOOLS.has(tool.name)&&ADMIN_CHAT_TOOLS.has(tool.name)&&!PATROL_ALLOWED_TOOLS.has(tool.name))
  const exec={agent:{session:{id:'s'}},signal:new AbortController().signal}
  const args={title:'评审',team_name:'A',summary:'ok',review_type:'DESIGN',findings:[]}
  await assert.rejects(tool.execute(args,exec),/参数/)
  args.doc_slug='abc'
  t.mock.method(globalThis,'fetch',async(url,opts)=>{
    assert(url.endsWith('/api/dsh/reviews/ingest'))
    const body=JSON.parse(opts.body)
    assert.equal(body.sender_id,'alice')
    return Response.json({ok:true,idempotency_key:body.idempotency_key,url:'/reviews?run=r'})
  })
  assert.deepEqual(await tool.execute(args,exec),await tool.execute(args,exec))
  events[1].data.source.principal.id='other'
  await assert.rejects(tool.execute(args,exec),/当前对话/)
})
