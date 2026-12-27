import { readdir } from 'node:fs/promises'
import { createReadStream, existsSync } from 'node:fs'
import { createInterface } from 'node:readline'
import { basename, join, resolve, win32, posix } from 'node:path'
import { reminderPrompt, wfReportDraft } from './workfollow-schedule-history.mjs'
import {
  collectInfraHealth,
  loadKbAnchorCheck,
  pruneAutomationState,
  runKbAnchorCheck,
  summarizeReviewOutcomes,
  summarizeSemanticDrift,
} from './workfollow-kb-signals.mjs'

export const kbEvalTools = new Set(['wf_collect_kb_health','wf_publish_kb_health_report'])
export const kbEvalPrompt = text => wfReportDraft(reminderPrompt(text)).text.trimStart().startsWith('【知识评估】')
export const cleanText = value => String(value ?? '')
  .replace(/(?<![a-z0-9_.-])(?:[a-z]:[\\/]|\\\\|\/(?:Users|home|etc|var|opt|tmp|root|usr|private|Volumes|mnt|proc|sys)\/)[^\s，。；、"'<>]+/gi,'[路径]')
  .replace(/\x60{3}[\s\S]*?(?:\x60{3}|$)/g,'[代码省略]')

// Match kb_check.py::iter_doc_files, including optional root topics and nested business domains.
const visible = name => !!name && !name.startsWith('.') && !name.startsWith('_')
function documentPath(path) {
  if (typeof path !== 'string') return
  const rel = path.replaceAll('\\','/').normalize('NFC')
  if (/\.md$/i.test(rel) && !rel.includes(':') && rel.split('/').every(visible)) return rel
}

// Both a parent containing several Skills and a single Skill are valid configured roots.
// Resolve this once per bridge startup, outside the session event handler.
export function knowledgeRoots(dirs = []) {
  return dirs.map(dir => ({dir, prefix: existsSync(join(dir,'SKILL.md')) ? basename(dir)+'/' : ''}))
}

function classify(path, cfg, env) {
  if (!path || typeof path !== 'string') return {kind:'personal'}
  const root = cfg.environments?.[env]?.path
  const api = /^[a-z]:/i.test(root || path) ? win32 : posix
  const target = api.resolve(root || '.', path)
  function relative(dir) {
    if (!dir) return
    const rel = api.relative(dir,target).replaceAll('\\','/')
    if (rel && !rel.startsWith('..') && !api.isAbsolute(rel)) return rel
  }
  if (relative(api.join(cfg.home,'attachments'))) return {kind:'attachment'}
  if ([cfg.home,cfg.userDataDir,cfg.stateDir,cfg.configDir].some(relative)) return {kind:'personal'}
  for (const {dir,prefix} of cfg.knowledgeRoots) {
    const rel = relative(dir)
    if (!rel) continue
    const doc = documentPath(prefix+rel)
    return doc ? {kind:'kb',target:doc} : {kind:'resource'}
  }
  const rel = relative(root)
  if (rel && /(^|\/)(?:\.env|\.git|\.secrets|user-workspaces|attachments)(?:\/|$)/i.test(rel)) return {kind:'blocked'}
  return rel ? {kind:'code',target:rel} : {kind:'personal'}
}

export function createTrace(row, cfg) {
  if (!cfg.knowledgeRoots) cfg = {...cfg,knowledgeRoots:knowledgeRoots(cfg.skillDirs)}
  const calls = new Map()
  const secrets = new Set()
  const seq = [], docs = [], dirs = [], errors = [], ids = []
  Object.assign(row,{record_type:'turn',tool_sequence:seq,kb_docs_read:docs,code_dirs_read:dirs,
    tool_errors:errors,assistant_msg_ids:ids, error_count:0, missing_count:0})
  const unique = (arr,s,max=12) => { if (s && !arr.includes(s) && arr.length<max) arr.push(s) }
  let lastDoc
  return {
    call(data,a) {
      const path = a?.file_path ?? a?.path ?? a?.filename
      const loc = data.name==='read' ? classify(path,cfg,row.env_code) : {}
      const label = data.name==='skill' ? 'skill:'+String(a?.name ?? a?.skill ?? '').replace(/[^a-z0-9_-]/gi,'').slice(0,80)
        : data.name==='read' ? 'read:'+loc.kind : data.name
      const index=seq.length<24 ? seq.push(label)-1 : -1
      calls.set(data.callId,{...loc,index,name:data.name,path,previous:lastDoc,skill:label.slice(6)})
    },
    read(path,resolved) {
      for(const c of calls.values()) if(c.name==='read' && c.path===path) {
        if(resolved===null) c.missing=true
        else {
          Object.assign(c,classify(resolved,cfg,row.env_code))
          if(c.index>=0) seq[c.index]='read:'+c.kind
        }
      }
    },
    deny(path) {
      for(const c of calls.values()) if(c.name==='read' && (!path || path===c.path)) c.denied=true
    },
    result(data) {
      const id=data.message?.toolCallId ?? data.message?.callId ?? data.callId
      const c=calls.get(id)
      if (!c) return
      calls.delete(id)
      const failed=c.missing || c.denied || data.message?.isError || data.error?.code
      const blocked=failed && (c.denied || /DENIED|FORBIDDEN|BLOCKED/.test(data.error?.code))
      const kind=blocked?'blocked':c.kind
      if (c.path && (blocked || !['code','kb'].includes(kind))) secrets.add(String(c.path).split(/[\\/]/).pop())
      if (failed) {
        row.error_count++
        const code=String(c.missing?'FS_NOT_FOUND':data.error?.code || 'ERROR').replace(/[^A-Z0-9_]/g,'').slice(0,60)
        if(code==='FS_NOT_FOUND') row.missing_count++
        if(c.index>=0) seq[c.index]=(blocked?'read:blocked':seq[c.index])+':ERR'
        if(errors.length<8) errors.push({tool:c.name,code,kind,
          ...(kind==='code' && code==='FS_NOT_FOUND' ? {target:c.target.slice(0,300),after_doc:c.previous ?? null}: {})})
      } else if(c.name==='skill') unique(row.skills_used,c.skill)
      else if (kind==='kb') {
        lastDoc=c.target.slice(0,300)
        unique(docs,lastDoc)
      } else if (kind==='code') unique(dirs,c.target.split('/').slice(0,-1).slice(0,3).join('/'))
    },
    assistant(id) { unique(ids,id,24) },
    finish() {
      for(const c of calls.values()) if(c.path && (c.denied||!['code','kb'].includes(c.kind))) secrets.add(String(c.path).split(/[\\/]/).pop())
      for (const item of row.attachments) { secrets.add(item.name); item.name='attachment' }
      for (const key of ['prompt_text','reply_excerpt']) {
        row[key]=cleanText(row[key])
        for (const name of secrets) if(name) row[key]=row[key].replaceAll(name,'[个人文件]')
      }
    }
  }
}

async function inventory(roots) {
  const skills = new Set(), docs = new Set(), legacy = new Map()
  const entries = dir => readdir(dir,{withFileTypes:true})
  const hasSkill = files => files.some(f=>f.isFile() && f.name==='SKILL.md')
  async function scan(dir,files,prefix,direct) {
    for (const item of files) {
      if (!visible(item.name) || item.isSymbolicLink()) continue
      const path = prefix + '/' + item.name
      if (item.isDirectory()) {
        const child = join(dir,item.name)
        await scan(child,await entries(child),path,direct)
      } else if (item.isFile()) {
        const doc = documentPath(path)
        if (!doc) continue
        docs.add(doc)
        // Older direct-root traces omitted the Skill name. Never guess between two systems.
        if (direct) {
          const alias = doc.slice(doc.indexOf('/')+1)
          if (!legacy.has(alias)) legacy.set(alias,doc)
          else if (legacy.get(alias)!==doc) legacy.set(alias,null)
        }
      }
    }
  }
  for (const root of roots) {
    const files = await entries(root)
    if (hasSkill(files)) {
      const name = basename(root)
      skills.add(name)
      await scan(root,files,name,true)
      continue
    }
    for (const item of files) {
      if (!item.isDirectory() || !visible(item.name)) continue
      const dir = join(root,item.name)
      const children = await entries(dir)
      if (!hasSkill(children)) continue
      skills.add(item.name)
      await scan(dir,children,item.name,false)
    }
  }
  const canonical = new Map()
  for (const doc of docs) {
    canonical.set(doc,doc)
    if (process.platform==='win32') canonical.set(doc.toLowerCase(),doc)
  }
  function resolveDoc(path) {
    const doc = documentPath(path)
    if (!doc) return
    const key = process.platform==='win32' ? doc.toLowerCase() : doc
    return canonical.get(key) ?? (legacy.has(doc) ? legacy.get(doc) : doc)
  }
  return {skills,docs,resolveDoc}
}

const development=/业务|代码|系统|日志|需求|测试|研发|接口|评审|排查|故障|分支|数据库|SQL|bug/i
const correction=/不对|错了|不是这个|漏了|没看全|看错分支|实际上是|应该是/
const sum = a=>a.reduce((n,x)=>n+x,0)
function averages(list) {
  const avg=key=>list.length ? +(sum(list.map(s=>s[key]))/list.length).toFixed(2) : null
  return {sessions:list.length,...Object.fromEntries(['steps','search','read','errors','missing','duration_ms','input_tokens'].map(k=>[k,avg(k)]))}
}

export async function collectKbHealth(dir,range,cfg,_post,args) {
  const {skills,docs,resolveDoc}=await inventory(cfg.skillDirs ?? [])
  const groups=new Map(), votes=new Map(), stale=new Map(), blind=new Map(), samples=[]
  let corrupt=0, turns=0, tokens=0, corrected=0, truncated=0
  for (const day of range) {
    try {
      for await(const line of createInterface({input:createReadStream(join(dir,day+'.jsonl')),crlfDelay:Infinity})) {
        if(!line.trim()) continue
        let r
        try { r=JSON.parse(line) } catch { corrupt++; continue }
        if(!r?.session_id || !r.user_id || !Array.isArray(r.tool_errors??[]) || !Array.isArray(r.skills_used??[]) ||
           !Array.isArray(r.kb_docs_read??[]) || !Array.isArray(r.code_dirs_read??[]) || !Array.isArray(r.tool_sequence??[])) {corrupt++; continue}
        if(!cfg.include_admins && r.role==='ROOT') continue
        if(!Array.isArray(r.assistant_msg_ids??[]) || (r.tool_errors??[]).some(e=>!e||typeof e!=='object') ||
          Object.values(r.tools_used??{}).some(n=>!Number.isFinite(n))) {corrupt++;continue}
        const key=r.user_id+':'+r.session_id
        if(r.record_type==='feedback') {
          const k=key+':'+r.message_id
          if(r.rating==='delete') votes.delete(k)
          else votes.set(k,{key,...r})
          continue
        }
        r.kb_docs_read=(r.kb_docs_read??[]).map(resolveDoc).filter(Boolean)
        if(!groups.has(key)) groups.set(key,[])
        groups.get(key).push(r)
      }
    } catch(e) {if(e.code!=='ENOENT') throw e}
  }
  const sessions=[], members=new Set()
  function sample(type,r,extra={}) {
    samples.push({type,question:cleanText(r?.prompt_text).slice(0,2000),reply:cleanText(r?.reply_excerpt).slice(0,400),
      docs:r?.kb_docs_read,sequence:r?.tool_sequence,...extra})
  }
  for(const v of votes.values()) if(v.rating==='negative') {
    const rows=groups.get(v.key)
    const match=rows?.find(r=>r.assistant_msg_ids?.includes(v.message_id))
    sample('negative_feedback',match ?? (rows?.length===1&&!rows[0].assistant_msg_ids?.length?rows[0]:null),{category:v.category,note:cleanText(v.note),matched:!!match})
  }
  for(const rows of groups.values()) {
    const s={steps:0,read:0,search:0,grep:0,errors:0,missing:0,input_tokens:0,duration_ms:0,skills:new Set(),dirs:new Set(),first:rows[0],hit:false}
    for(const r of rows) {
      const t=r.tools_used??{}
      s.steps+=sum(Object.values(t))
      s.read+=t.read??0
      s.grep+=t.grep??0
      s.search+=(t.grep??0)+(t.glob??0)
      s.input_tokens+=r.usage?.input_tokens??0
      s.duration_ms+=r.duration_ms??0
      s.errors+=r.error_count??r.tool_errors?.length??0
      s.missing+=r.missing_count??r.tool_errors?.filter(e=>e.code==='FS_NOT_FOUND').length??0
      for(const name of r.skills_used??[]) {
        s.skills.add(name)
        if(/-knowledge$/i.test(name)) s.hit=true
        docs.delete(resolveDoc(name+'/SKILL.md'))
      }
      for(const doc of r.kb_docs_read??[]) {docs.delete(doc);s.hit=true}
      for(const d of r.code_dirs_read??[]) s.dirs.add(d)
    }
    if(!s.steps && !s.skills.size && !s.hit && !rows.some(r=>development.test(r.prompt_text))) continue
    sessions.push(s)
    members.add(s.first.user_id)
    if(!s.skills.size && s.steps>=cfg.missed_trigger_min_steps && rows.some(r=>development.test(r.prompt_text))) sample('missed_skill_trigger',s.first)
    if(!s.hit && s.read+s.grep>=cfg.blind_spot_min_steps) for(const d of s.dirs) blind.set(d,(blind.get(d)??0)+1)
    let searches=0, docRow
    for(const [i,r] of rows.entries()) {
      turns++
      tokens+=(r.usage?.input_tokens??0)+(r.usage?.output_tokens??0)
      if(r.truncated) truncated++
      if((i && correction.test(r.prompt_text)) || /abort|cancel/.test(r.status)) {corrected++;sample('implicit_correction',r)}
      const seq=r.tool_sequence??[]
      for(const step of seq) {
        if(step==='read:kb') docRow=r
        else if(docRow && /^(grep|glob)/.test(step) && ++searches===12) sample('stale_or_misleading',docRow,{reason:'search_after_doc'})
      }
      for(const e of r.tool_errors??[]) {
        if(e.kind!=='code' || e.code!=='FS_NOT_FOUND') continue
        const doc=e.after_doc===undefined && seq.indexOf('read:kb')>=0 && seq.indexOf('read:code:ERR')>seq.indexOf('read:kb')
          ? r.kb_docs_read?.at(-1) : resolveDoc(e.after_doc)
        if(!doc) continue
        const entry=stale.get(doc)??{doc,count:0,examples:[]}
        entry.count++
        if(e.target && entry.examples.length<3) entry.examples.push(e.target)
        stale.set(doc,entry)
        sample('stale_or_misleading',r,{doc,missing:e.target})
      }
    }
  }
  const dirs=[...blind].sort((a,b)=>b[1]-a[1]).slice(0,15).map(([dir,count])=>({dir,count}))
  for(const {dir} of dirs.slice(0,10)) {
    const example=sessions.find(s=>!s.hit && s.read+s.grep>=cfg.blind_spot_min_steps && s.dirs.has(dir))
    sample('repeated_hotspots',example.first,{dir})
  }
  const order=['negative_feedback','stale_or_misleading','implicit_correction','missed_skill_trigger','repeated_hotspots']
  samples.sort((a,b)=>order.indexOf(a.type)-order.indexOf(b.type))
  const triggered=sessions.filter(s=>s.skills.size).length
  if (cfg.stateDir) {
    try {
      pruneAutomationState(cfg.stateDir, {
        dshHome: cfg.home || null,
        sessionRetentionDays: Number(cfg.bridge?.session_retention_days ?? 0),
      })
    } catch { /* ignore passive cleanup failure */ }
  }
  let anchorCheck = loadKbAnchorCheck(cfg.stateDir)
  if (!anchorCheck && cfg.bridge && cfg.configDir) {
    const firstEnv = Object.entries(cfg.bridge.environments ?? {})[0]
    if (firstEnv?.[1]?.path) {
      try {
        const computed = runKbAnchorCheck({
          stateDir: cfg.stateDir,
          envCode: firstEnv[0],
          appsRoot: resolve(cfg.configDir, firstEnv[1].path),
          bridge: cfg.bridge,
          configDir: cfg.configDir,
        })
        if (computed.status !== 'skipped') anchorCheck = computed
      } catch { /* Ignore optional anchor check failure */ }
    }
  }
  const reviewFixThrough = summarizeReviewOutcomes(cfg.stateDir, { days: Math.max(range.length, 30) })
  const semanticDrift = summarizeSemanticDrift(cfg.stateDir, cfg.skillDirs ?? [])
  const infraHealth = collectInfraHealth(cfg.stateDir)
  const unusedList = [...docs].sort()
  const brokenSet = new Set()
  const unanchoredSet = new Set()
  const bloatWarnings = []
  for (const s of anchorCheck?.skills ?? []) {
    for (const issue of s.issues ?? []) if (issue.doc) brokenSet.add(`${s.skill}/${issue.doc}`)
    for (const d of s.unanchored_business_docs ?? []) if (d) unanchoredSet.add(`${s.skill}/${d}`)
    for (const w of s.bloat_warnings ?? []) {
      bloatWarnings.push({ skill: s.skill, doc: `${s.skill}/${w.doc}`, line: w.line, kind: w.kind, detail: w.detail })
    }
  }
  const cleanupCandidates = unusedList
    .filter((d) => brokenSet.has(d) || unanchoredSet.has(d))
    .map((doc) => ({ doc, reason: brokenSet.has(doc) ? 'unused_and_broken_anchor' : 'unused_and_unanchored' }))

  // Best-effort fetch of Review Ledger noise redline & recurring mechanical findings (never blocks KB health)
  let ledgerNoise = null
  if (cfg.workfollowUrl && cfg.internalToken && !cfg.skipLedgerNoiseFetch) {
    try {
      const resp = await fetch(`${cfg.workfollowUrl}/api/dsh/reviews/noisy-categories?days=${Math.max(range.length, 30)}`, {
        method: 'GET',
        headers: { 'x-wf-internal-token': cfg.internalToken },
        redirect: 'error',
        signal: AbortSignal.timeout(5000),
      })
      if (resp.ok) ledgerNoise = await resp.json()
    } catch { /* ignore when offline or endpoint unavailable */ }
  }

  const subtractionCandidates = []
  const seenSub = new Set()
  const addSub = (doc, reason, detail) => {
    const key = `${doc}|${reason}`
    if (!doc || seenSub.has(key)) return
    seenSub.add(key)
    subtractionCandidates.push({ doc, reason, detail })
  }
  for (const w of bloatWarnings) addSub(w.doc, w.kind, w.detail)
  for (const c of cleanupCandidates) addSub(c.doc, c.reason, '长期零命中且存在断链或零锚点，建议归档删减')
  for (const s of samples) {
    if (s.type === 'stale_or_misleading' && s.reason === 'search_after_doc') {
      for (const d of s.docs ?? []) addSub(d, 'misleading_triggers_heavy_search', '读完该文档后仍触发 ≥12 次检索，疑似内容过时或过于笼统')
    }
  }

  const staticRuleCandidates = []
  const seenStatic = new Set()
  for (const item of ledgerNoise?.recurring_mechanical ?? []) {
    const key = `${item.category}|${item.severity}`
    seenStatic.add(key)
    staticRuleCandidates.push({
      source: 'review_ledger',
      category: item.category,
      severity: item.severity,
      count: item.count,
      sample_titles: item.sample_titles ?? [],
      recommendation: '该类机械/规范问题在近 30 天反复出现，建议下沉为 Lint / Checkstyle / CI 脚本或单测，减少重复大模型评审成本',
    })
  }
  const MECHANICAL_CAT_RE = /规范|日志|注释|风格|隐性规格|命名|格式/
  for (const entry of reviewFixThrough.by_category ?? []) {
    if (entry.total >= 3 && MECHANICAL_CAT_RE.test(entry.category) && ![...seenStatic].some((k) => k.startsWith(`${entry.category}|`))) {
      staticRuleCandidates.push({
        source: 'patrol_outcomes',
        category: entry.category,
        count: entry.total,
        recommendation: '该类问题多次出现，建议评估能否下沉为静态检查或模板单测',
      })
    }
  }

  const metrics={skill_trigger_rate:sessions.length?triggered/sessions.length:null,users:members.size,sessions:sessions.length,turns,tokens,corrupt_lines:corrupt,truncated,implicit_corrections:corrected,
    positive:[...votes.values()].filter(v=>v.rating==='positive').length,negative:samples.filter(s=>s.type==='negative_feedback').length,
    skills:[...skills].sort().map(name=>{
      const count=sessions.filter(s=>s.skills.has(name)).length
      return {name,count,rate:sessions.length?count/sessions.length:null}
    }),
    hit:averages(sessions.filter(s=>s.hit)),miss:averages(sessions.filter(s=>!s.hit)),
    stale_doc_candidates:[...stale.values()],semantic_drift_candidates:semanticDrift,blind_spot_dirs:dirs,unused_kb_docs:unusedList,
    cleanup_candidates:cleanupCandidates,
    ...(bloatWarnings.length ? { kb_bloat_warnings: bloatWarnings } : {}),
    ...(subtractionCandidates.length ? { subtraction_candidates: subtractionCandidates } : {}),
    ...(staticRuleCandidates.length ? { static_rule_candidates: staticRuleCandidates } : {}),
    ...(ledgerNoise?.noisy_categories?.length ? { ledger_noisy_categories: ledgerNoise.noisy_categories } : {}),
    ...(anchorCheck && anchorCheck.status !== 'skipped' ? { anchor_check: anchorCheck } : {}),
    review_fix_through: reviewFixThrough,
    infra_health: infraHealth}
  const page=args.page??1, limit=args.max_chars??120000
  if(!Number.isInteger(page)||page<1||!Number.isInteger(limit)||limit<8192||limit>120000) throw new Error('分页参数无效')
  const hasSignalFindings = (anchorCheck?.total_issues ?? 0) > 0
    || semanticDrift.length > 0
    || (reviewFixThrough.noisy_categories?.length ?? 0) > 0
    || (ledgerNoise?.noisy_categories?.length ?? 0) > 0
    || subtractionCandidates.length > 0
    || staticRuleCandidates.length > 0
    || infraHealth.sync_failures.length > 0
    || infraHealth.diagnostics_alerts.length > 0
  const result={ok:true,date:range.at(-1),days:range.length,sessions:sessions.length,page,has_findings:samples.some(s=>s.type!=='repeated_hotspots') || hasSignalFindings,items:[]}
  const overflow=[]
  for(const key of ['unused_kb_docs','stale_doc_candidates','skills','blind_spot_dirs']) {
    if(JSON.stringify(metrics).length>limit-500) {
      overflow.push(...metrics[key].map(value=>({metric:key,value})))
      metrics[key]=[]
    }
  }
  let current=1,used=500+JSON.stringify(metrics).length
  for(const item of [...samples,...overflow]) {
    const size=JSON.stringify(item).length+1
    if(size>limit-500) throw new Error('请增大 max_chars')
    if(used+size>limit){current++;used=500}
    if(page===current) result.items.push(item)
    used+=size
  }
  if(page>current) throw new Error('页码超出范围')
  if(page===1) result.metrics=metrics
  return {...result,pages:current}
}
