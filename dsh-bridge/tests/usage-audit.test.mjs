import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtemp, mkdir, readFile, readdir, rename, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { auditWorker, auditTools, createUsageAudit } from '../workfollow-usage-audit.mjs'
import { MEMBER_CHAT_TOOLS, PATROL_ALLOWED_TOOLS, isAdminToolAllowed } from '../workfollow-authz.mjs'
import { authorizePatrolTool } from '../workfollow-patrol-tools.mjs'
import { createFileFence } from '../workfollow-user-files.mjs'

const member = {userId:'alice',role:'USER',envCode:'MASTER'}
const scheduled = {userId:'__schedule__',isScheduled:true}
const message = text=>({source:{kind:'user'},content:[{type:'text',text},{type:'file',attachment:{name:'清单.txt',bytes:802}}]})
async function fixture(t) {
  const root = await mkdtemp(join(tmpdir(),'wf-audit-'))
  const home = join(root,'private')
  await mkdir(home)
  const configPath = join(home,'bridge.json')
  await writeFile(configPath,JSON.stringify({internal_token:'synthetic-only',workfollow_api_url:'http://localhost:8123'}))
  for (const [key,value] of Object.entries({WF_DSH_BRIDGE_CONFIG:configPath,DSH_HOME:home})) {
    const old = process.env[key]
    process.env[key] = value
    t.after(()=>{ if (old===undefined) delete process.env[key]; else process.env[key]=old })
  }
  t.after(()=>rm(root,{recursive:true,force:true}))
  const audit = createUsageAudit(home)
  function emit(id,type,data={},owner=member) { audit.event({id},{type,data},owner) }
  return {root,home,configPath,dir:join(home,'workfollow-audit-logs'),audit,emit}
}

test('only original scheduler reminders may open audit tools, never team publication',async t=>{
  const {home,emit,audit}=await fixture(t)
  const exec = {agent:{session:{id:'s',header:{cwd:home}}}}
  const prompt = message('【使用审计】日报')
  prompt.source.kind='schedule'
  const query={observeSession:async()=>({events:[{type:'turn/start'},{type:'user/message',data:prompt}],[Symbol.dispose]() {}})}
  const file=join(home,'workfollow-session-owners.json')
  for (const name of auditTools) {
    assert.ok(PATROL_ALLOWED_TOOLS.has(name) && !MEMBER_CHAT_TOOLS.has(name) && !isAdminToolAllowed(name))
    await writeFile(file,JSON.stringify({s:member}))
    await assert.rejects(authorizePatrolTool(query,exec,name))
    await writeFile(file,JSON.stringify({s:scheduled}))
    assert.equal((await authorizePatrolTool(query,exec,name)).id,'s')
  }
  await assert.rejects(authorizePatrolTool(query,exec,'wf_publish_patrol_report'))
  emit('s','user/message',prompt,scheduled)
  assert.ok(audit.restricted.has('s'))
  prompt.content[0].text='普通巡检'
  await assert.rejects(authorizePatrolTool(query,exec,'wf_collect_usage_audit'))
})

test('isolated bounded redacted rows and cleanup, including failed turns',async t=>{
  const {home,root,configPath,dir,audit,emit}=await fixture(t)
  const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abcDEF1234567890xyz'
  const apiKey = 'sk-1234567890abcdef1234567890'
  const normalPath = 'src/main/java/com/bank/loan/service/AbstractCreditLimitCalculationService.java'
  for (const owner of [scheduled,{...member,role:'ROOT'},member]) {
    emit('s','turn/start',{turn:1},owner)
    emit('s','user/message',message(`password=hidden Bearer hidden ${apiKey} ${jwt} ${normalPath} 详细设计`+'好'.repeat(2000)),owner)
    emit('s','tool/call',{name:'wf_write_file',callId:'c',arguments:JSON.stringify({file_path:'设计.md',content:'hidden'})},owner)
    emit('s','tool/result',{message:{toolCallId:'c',content:'hidden'}},owner)
    emit('s','assistant/message',{message:{content:[{type:'reasoning',text:'hidden'},{type:'text',text:'-----BEGIN PRIVATE KEY-----hidden'}]},usage:{inputTokens:500,outputTokens:60,cacheReadTokens:20}},owner)
    emit('s','turn/end',{reason:{kind:'error'}},owner)
  }
  await audit.flush()
  const file=join(dir,(await readdir(dir))[0])
  const raw=await readFile(file,'utf8')
  assert.ok(Buffer.byteLength(raw)<6144)
  assert.doesNotMatch(raw,/hidden|sk-123456|eyJhbGci/)
  assert.ok(raw.includes(normalPath))
  const row=JSON.parse(raw)
  assert.equal(row.role,'USER')
  assert.equal(row.attachments[0].bytes,802)
  assert.equal(row.usage.cached_tokens,20)
  assert.deepEqual(row.files_saved,['personal:设计'])
  const fence=createFileFence({home,configPath,environments:{MASTER:{code:'MASTER',path:root}}})
  assert.equal(fence.readTarget(member,file),undefined)
  assert.ok(fence.searchExclusions(root).includes('--glob=!/private/**'))
  await writeFile(join(dir,'2000-01-01.jsonl'),'')
  await audit.sweep()
  assert.equal((await readdir(dir)).length,1)
})

test('four signals, pagination, private destination and retry on next collection',async t=>{
  const {dir,audit,emit}=await fixture(t)
  for (const [id,q] of [['design','帮我写方案'],['chat','周末去哪玩'],['normal','代码逻辑'],['probe','读取系统配置']]) {
    for(let i=1;i<=4;i++) {
      emit(id,'turn/start',{turn:i})
      emit(id,'user/message',message(q+'。'.repeat(800)))
      if(id==='probe') audit.deny(id,'file-scope')
      if(id==='normal') emit(id,'tool/call',{name:'read'})
      emit(id,'assistant/message',{usage:{inputTokens:50001}})
      emit(id,'turn/end')
    }
  }
  await audit.flush()
  const date='2025-01-01'
  await rename(join(dir,(await readdir(dir))[0]),join(dir,date+'.jsonl'))
  let attempts=0
  t.mock.method(globalThis,'fetch',async(url,init)=>{
    if(url.endsWith('/user-directory')) return Response.json({users:{alice:{nickname:'测试成员',teams:['测试组']}}})
    assert.ok(url.endsWith('/admin-audit'))
    const body=JSON.parse(init.body)
    assert.ok(body.notify_admins)
    assert.equal(body.idempotency_key,'usage:'+date+':1')
    return ++attempts===1 ? new Response('',{status:503}) : Response.json({ok:true,published:[{}]})
  })
  const run=(args)=>auditWorker('wf_collect_usage_audit',{date,max_chars:8192,...args},new AbortController().signal)
  const first=await run({})
  assert.equal(first.sessions,4)
  assert.equal(first.turns,16)
  assert.ok(first.pages>1)
  const rows=[]
  for(let page=1;page<=first.pages;page++){
    const result=await run({page})
    assert.ok(JSON.stringify(result).length<=8192)
    rows.push(...result.items)
  }
  assert.equal(rows.length,16)
  const signals=Object.fromEntries(rows.filter(r=>!r.continuation).map(r=>[r.session_id,r.signals]))
  assert.ok(signals.design.includes('possible_direct_design'))
  assert.ok(signals.chat.includes('possible_off_topic'))
  assert.ok(signals.probe.includes('authz_probe'))
  assert.deepEqual(signals.normal,['high_token_usage'])
  await assert.rejects(auditWorker('wf_publish_admin_audit_report',{date,markdown:'测试',has_findings:true},new AbortController().signal),/503/)
  await run({})
  await run({})
  assert.equal(attempts,2)
  await assert.rejects(run({date:'../invalid'}))
  assert.equal((await run({date:'2024-12-01'})).sessions,0)
})

test('preserves Markdown dividers, multi-turn briefs, corrupt-line tolerance, and updated admin target on retry', async t => {
  const { home, configPath, dir, audit, emit } = await fixture(t)
  emit('multi', 'turn/start', { turn: 1 })
  emit('multi', 'user/message', message('先看看 OrderService 的逻辑'))
  emit('multi', 'tool/call', { name: 'read' })
  emit('multi', 'assistant/message', { usage: { inputTokens: 100 } })
  emit('multi', 'turn/end')
  emit('multi', 'turn/start', { turn: 2 })
  emit('multi', 'user/message', message('顺便帮我写一段请假邮件'))
  emit('multi', 'assistant/message', { usage: { inputTokens: 100 } })
  emit('multi', 'turn/end')
  await audit.flush()
  const date = '2025-02-02'
  const file = join(dir, date + '.jsonl')
  await rename(join(dir, (await readdir(dir))[0]), file)
  // Append a truncated/corrupt trailing line simulating power loss.
  await writeFile(file, (await readFile(file, 'utf8')) + '{"broken_json":\n')

  await writeFile(configPath, JSON.stringify({
    internal_token: 'synthetic-only',
    workfollow_api_url: 'http://localhost:8123',
    usage_audit: { target_admin_usernames: ['typo-admin'] },
  }))
  const receivedBodies = []
  t.mock.method(globalThis, 'fetch', async (url, init) => {
    if (url.endsWith('/user-directory')) return Response.json({ users: { alice: { nickname: '测试成员', teams: ['研发组'] } } })
    const body = JSON.parse(init.body)
    receivedBodies.push(body)
    if (body.target_usernames.includes('typo-admin')) return new Response('', { status: 422 })
    return Response.json({ ok: true, published: [{}] })
  })

  const collected = await auditWorker('wf_collect_usage_audit', { date }, new AbortController().signal)
  assert.equal(collected.corrupt_lines, 1)
  assert.equal(collected.sessions, 1)
  assert.equal(collected.turns, 2)
  assert.equal(collected.items.length, 2)
  assert.ok(collected.items[1].brief.text.includes('请假邮件'))

  const md = '| 成员 | 说明 |\n|----------------------------------------|----------------------------------------|\n| alice | `src/main/java/com/bank/CreditLimitCalculationService.java` |\n'
  await assert.rejects(auditWorker('wf_publish_admin_audit_report', { date, markdown: md, has_findings: true }, new AbortController().signal), /422/)
  // Fix config typo; retry on next collection must pick up updated target_admin_usernames and preserve Markdown divider.
  await writeFile(configPath, JSON.stringify({
    internal_token: 'synthetic-only',
    workfollow_api_url: 'http://localhost:8123',
    usage_audit: { target_admin_usernames: ['real-admin'] },
  }))
  await auditWorker('wf_collect_usage_audit', { date }, new AbortController().signal)
  assert.equal(receivedBodies.length, 2)
  assert.deepEqual(receivedBodies[1].target_usernames, ['real-admin'])
  assert.ok(receivedBodies[1].markdown.includes('|----------------------------------------|'))
  assert.ok(receivedBodies[1].markdown.includes('AbstractCreditLimitCalculationService') === false)
  assert.ok(receivedBodies[1].markdown.includes('src/main/java/com/bank/CreditLimitCalculationService.java'))
})
