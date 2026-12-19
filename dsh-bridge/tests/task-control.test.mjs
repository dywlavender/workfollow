import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { createTaskControl, runKey } from '../workfollow-task-control.mjs'

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), 'wf-tasks-'))
  t.after(() => rmSync(dir, {recursive:true,force:true}))
  const control = createTaskControl(dir, async () => {})
  const service = {
    list: () => ({items:[{id:'task', title:'测试', target:{kind:'new'}}], total:1}),
    run: () => ({id:'task'}),
  }
  const manage = (action, config) => control.manage(service,{id:'task',action,...config})
  async function deliver(prompt, step) {
    let idle, model
    const agent = {
      session:{id:'test'}, model:{current:()=>undefined,select:m=>{model=m.model}},
      followup(message) { idle=Promise.resolve().then(()=>step(agent[runKey],message.content[0].text,model)) },
      whenIdle:()=>idle,
    }
    control.attach(agent,'MASTER')
    const text='schedule_id_json: "task"\nreminder_prompt_json: '+JSON.stringify(prompt)
    agent.followup({id:'delivery',source:{kind:'schedule'},content:[{type:'text',text}]})
    await new Promise(resolve=>setImmediate(resolve))
    const result=(await manage('list')).tasks[0].last
    control.detach(agent)
    return result
  }
  return {dir,service,manage,deliver}
}

test('independent reviews, bounded retry, model selection, branch binding and durable partial result',async t=>{
  const {dir,service,manage,deliver}=fixture(t)
  await manage('save',{primary:'local/main',fallback:'local/retry'})
  const calls=[]
  const last=await deliver('SITA/SITB/SITC/UAT 四分支代码评审',async (run,text,model)=>{
    const branch=/branch="(\w+)"/.exec(text)[1]
    calls.push(branch+'/'+model)
    const args={env_code:'MASTER',branch}
    if(branch==='SITA') return run.fail('工具调用格式异常')
    if(branch==='SITB' && model==='main') return
    await assert.rejects(run.invoke('wf_sync_and_diff',{...args,branch:'OTHER'},()=>{}),/指定/)
    await run.invoke('wf_sync_and_diff',args,()=>({ok:true,has_changes:true,run_id:branch}))
    await assert.rejects(run.invoke('wf_publish_patrol_report',args,()=>{}),/run_id/)
    await run.invoke('wf_publish_patrol_report',{...args,run_id:branch},()=>({ok:true,published:[{}]}))
  })
  assert.deepEqual(calls,['SITA/main','SITA/retry','SITB/main','SITB/retry','SITC/main','UAT/main'])
  assert.equal(last.state,'partial')
  assert.deepEqual(last.items.map(i=>i.state),['failed','success','success','success'])
  const restored=await createTaskControl(dir).manage(service,{action:'list'})
  assert.deepEqual(restored.tasks[0].last,last)
})

test('private tasks cannot publish to teams, no samples is explicit and pending publication is not replayed',async t=>{
  const {deliver}=fixture(t)
  for(const [prefix,tool] of [['使用审计','wf_collect_usage_audit'],['知识评估','wf_collect_kb_health']]){
    const last=await deliver('【'+prefix+'】',async run=>{
      await assert.rejects(run.invoke('wf_publish_patrol_report',{},()=>{}),/不匹配/)
      await run.invoke(tool,{},()=>({ok:true,sessions:0}))
    })
    assert.equal(last.reason,'无样本')
  }
  const result=await deliver('发布团队报告',run=>run.invoke('wf_publish_patrol_report',{},()=>({ok:false,pending:true})))
  assert.equal(result.state,'pending')
  assert.equal(result.items[0].attempts,1)
})

test('no false publication on text alone and no retry after cancellation',async t=>{
  const {deliver}=fixture(t)
  const last=await deliver('代码评审',run=>run.event({type:'assistant/message',data:{message:{content:[{type:'text',text:'发布成功'}]}}}))
  assert.equal(last.state,'failed')
  assert.equal(last.items[0].attempts,2)
  const cancelled=await deliver('代码评审',run=>run.event({type:'turn/end',data:{reason:{kind:'aborted'}}}))
  assert.equal(cancelled.items[0].attempts,1)
})

test('do not repeat sync on retry and never accept plain sync as publication',async t=>{
  const {manage,deliver}=fixture(t)
  await manage('save',{branches:['SITA'],primary:'local/a',fallback:'local/b'})
  const args={branch:'SITA',env_code:'MASTER'}
  const last=await deliver('代码评审',async(run,text,model)=>{
    if(model==='a') return run.invoke('wf_sync_and_diff',args,()=>({ok:true,run_id:'batch1',has_changes:true}))
    assert.match(text,/run_id=batch1/)
    await assert.rejects(run.invoke('wf_sync_and_diff',args,()=>{}),/已提取/)
    await run.invoke('wf_publish_patrol_report',{...args,run_id:'batch1'},()=>({ok:true,published:[{}]}))
  })
  assert.equal(last.state,'success')
  assert.equal(last.items[0].firstFailure,'已提取差异，未确认发布')
  assert(!JSON.stringify(last).includes('batch1'))
  await manage('save',{branches:[]})
  const incomplete=await deliver('发布团队报告',run=>assert.rejects(
    run.invoke('wf_sync_and_diff',{sync_only:true},()=>({ok:true})),/提取差异/))
  assert.equal(incomplete.state,'failed')
})
