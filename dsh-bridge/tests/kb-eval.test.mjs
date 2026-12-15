import test from 'node:test'
import assert from 'node:assert/strict'
import {mkdtemp,mkdir,readFile,writeFile,readdir,rm} from 'node:fs/promises'
import {join} from 'node:path'
import {tmpdir} from 'node:os'
import {AsyncLocalStorage} from 'node:async_hooks'
import {createUsageAudit,auditWorker} from '../workfollow-usage-audit.mjs'
import {kbEvalTools} from '../workfollow-kb-eval.mjs'
import {protectGateway} from '../workfollow-dsh-privacy.mjs'
import {isAdminToolAllowed,MEMBER_CHAT_TOOLS,PATROL_ALLOWED_TOOLS} from '../workfollow-authz.mjs'
import {apply,authorizePatrolTool} from '../workfollow-patrol-tools.mjs'

test('trace, feedback, health metrics, isolated paging and retries',async t=>{
  const home=await mkdtemp(join(tmpdir(),'kb-health-'))
  t.after(()=>rm(home,{recursive:true,force:true}))
  const path=join(home,'bridge.json'), skills=join(home,'fixtures')
  for(const [k,v] of Object.entries({DSH_HOME:home,WF_DSH_BRIDGE_CONFIG:path})){
    const old=process.env[k]
    process.env[k]=v
    t.after(()=>{if(old===undefined)delete process.env[k];else process.env[k]=old})
  }
  for(const name of ['loan-knowledge','review']){
    await mkdir(join(skills,name,'references'),{recursive:true})
    await writeFile(join(skills,name,'SKILL.md'),'')
  }
  for(const f of ['used','unused'])await writeFile(join(skills,'loan-knowledge/references/'+f+'.md'),'')
  await writeFile(path,JSON.stringify({custom_skill_dirs:[skills],internal_token:'synthetic',workfollow_api_url:'http://localhost:8123'}))
  const audit=createUsageAudit(home,{}, {skillDirs:['D:/skills'],environments:{MASTER:{path:'D:/work'}}})
  const actor={userId:'u',role:'NORMAL',envCode:'MASTER'}
  const emit=(type,data={})=>audit.event({id:'one'},{type,data},actor)
  emit('turn/start',{turn:1})
  emit('user/message',{content:[{type:'text',text:'业务需求 D:/person/private.txt'}]})
  function tool(name,args,error){
    emit('tool/call',{name,arguments:JSON.stringify(args),callId:'c'})
    emit('tool/result',{message:{toolCallId:'c'},error})
  }
  tool('skill',{name:'loan-knowledge'})
  tool('read',{file_path:'D:/skills/loan-knowledge/references/used.md'})
  tool('read',{file_path:'d:/work/service/src/main/java/Old.java'},{code:'FS_NOT_FOUND'})
  emit('assistant/message',{message:{id:'m',content:[]},usage:{inputTokens:42}})
  emit('turn/end')
  const request={sessionId:'one',messageId:'m',rating:'negative',note:'password=hidden'}
  const gateway={prepareInvocation(){},dispatchRpc:async()=>({ok:true,value:{ok:true}}),openWireStream(){},claimsEndpoint(){}}
  protectGateway(gateway,{actorForPeer:()=>actor,owners:new Map([['one',actor]]),requestContext:new AsyncLocalStorage(),onFeedback:audit.feedback})
  for(const action of ['put','delete','put']) await gateway.dispatchRpc('messageFeedback/'+action,{args:{request}})
  await audit.flush()
  const dir=join(home,'workfollow-audit-logs')
  const raw=await readFile(join(dir,(await readdir(dir))[0]),'utf8')
  assert.doesNotMatch(raw,/hidden|private.txt|[dD]:[\\/]/)
  const [row,...votes]=raw.trim().split('\n').map(s=>JSON.parse(s))
  assert.deepEqual(votes.map(v=>v.rating),['negative','delete','negative'])
  assert.deepEqual(row.tool_sequence,['skill:loan-knowledge','read:kb','read:code:ERR'])
  assert.deepEqual(row.assistant_msg_ids,['m'])
  const miss={user_id:'u',session_id:'two',prompt_text:'代码排查',tools_used:{grep:10,read:2},code_dirs_read:['service/src/main']}
  const date='2025-01-01'
  const log=join(dir,date+'.jsonl')
  await writeFile(log,raw+JSON.stringify(miss)+'\n{broken\n')
  const signal=new AbortController().signal
  const run=(args={})=>auditWorker('wf_collect_kb_health',{date,...args},signal)
  const {metrics,items}=await run()
  assert.equal(metrics.hit.steps,3)
  assert.equal(metrics.miss.steps,12)
  assert.equal(metrics.negative,1)
  assert.equal(metrics.corrupt_lines,1)
  assert.equal(metrics.skills.find(s=>s.name==='review').count,0)
  assert.equal(metrics.stale_doc_candidates[0].examples[0],'service/src/main/java/Old.java')
  assert.equal(metrics.blind_spot_dirs[0].dir,'service/src/main')
  assert.ok(metrics.unused_kb_docs.includes('loan-knowledge/references/unused.md'))
  assert.deepEqual(items.map(r=>r.type),['negative_feedback','stale_or_misleading','missed_skill_trigger','repeated_hotspots'])
  const owner={userId:'__schedule__',isScheduled:true}
  await writeFile(join(home,'workfollow-session-owners.json'),JSON.stringify({s:owner}))
  const data={source:{kind:'schedule'},content:[{type:'text',text:'【知识评估】周报'}]}
  audit.event({id:'s'},{type:'user/message',data},owner)
  assert.equal(audit.restricted.get('s'),kbEvalTools)
  const exec={agent:{session:{id:'s',header:{cwd:home}}},signal}
  const query={observeSession:async()=>({events:[{type:'turn/start'},{type:'user/message',data}],[Symbol.dispose](){}})}
  for(const n of ['read','wf_collect_usage_audit','wf_publish_patrol_report']) await assert.rejects(authorizePatrolTool(query,exec,n))
  for(const n of kbEvalTools) assert.ok(PATROL_ALLOWED_TOOLS.has(n)&&!isAdminToolAllowed(n)&&!MEMBER_CHAT_TOOLS.has(n))
  const tools={}
  apply({sessionQuery:query,tools:{register(tool){tools[tool.name]=tool.execute}}})
  await writeFile(log,raw+Array.from({length:8},(_,i)=>JSON.stringify({...miss,session_id:'s'+i,prompt_text:'代码'.repeat(900)})).join('\n'))
  const first=await tools.wf_collect_kb_health({date,max_chars:8192},exec)
  assert.ok(first.pages>1)
  await assert.rejects(tools.wf_collect_kb_health({page:3},exec))
  await assert.rejects(tools.wf_publish_kb_health_report({markdown:'x',has_findings:true},exec))
  let count=0
  t.mock.method(globalThis,'fetch',async(url,init)=>{
    assert.ok(url.endsWith('/admin-audit'))
    const body=JSON.parse(init.body)
    assert.equal(body.folder_name,'知识底座效果评估')
    assert.equal(body.idempotency_key,'kb-eval:2025-01-01:7')
    return ++count===1?new Response('',{status:503}):Response.json({ok:true,published:[{}]})
  })
  await assert.rejects(auditWorker('wf_publish_kb_health_report',{date,markdown:'test',has_findings:true},signal),/503/)
  await run()
  assert.equal(count,2)
})

test('missing source diagnostic never opens private paths or grants a read',async t=>{
  const {createFileFence}=await import('../workfollow-user-files.mjs')
  const root=await mkdtemp(join(tmpdir(),'kb-fence-'))
  t.after(()=>rm(root,{recursive:true,force:true}))
  const home=join(root,'private')
  await mkdir(home)
  const fence=createFileFence({home,configPath:join(home,'cfg'),environments:{MASTER:{code:'MASTER',path:root}}})
  const actor={envCode:'MASTER',userId:'test'}
  assert.ok(fence.missingCodeFile(actor,'src/Old.java'))
  assert.equal(fence.readTarget(actor,'src/Old.java'),undefined)
  for(const path of ['private/foo','../private/file','.env.local','.git/test']) assert.equal(fence.missingCodeFile(actor,path),false)
})

test('cleanText redacts host paths while preserving REST API routes', async () => {
  const { cleanText } = await import('../workfollow-kb-eval.mjs')
  const cleaned = cleanText('查一下 /api/v1/loan/apply 和 /order/cancel，排查 D:/secret/cfg.json 与 /Users/alice/private.txt')
  assert.ok(cleaned.includes('/api/v1/loan/apply'))
  assert.ok(cleaned.includes('/order/cancel'))
  assert.doesNotMatch(cleaned, /D:\/secret|\/Users\/alice/)
})
