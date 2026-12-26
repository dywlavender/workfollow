import { randomUUID } from 'node:crypto'
import { join } from 'node:path'
import { readJson, writeJson, validateGitBranch } from './automation/config.mjs'
import { wfReportDraft, reminderPrompt } from './workfollow-schedule-history.mjs'
import { auditPrompt, auditTools } from './workfollow-usage-audit.mjs'
import { kbEvalPrompt, kbEvalTools } from './workfollow-kb-eval.mjs'
import { kbSyncPrompt, kbSyncTools } from './workfollow-notes-tools.mjs'

// Preset plugins and the bridge can be loaded from distinct module instances.
export const runKey = Symbol.for('workfollow.scheduled-run')
const batchKey = Symbol('review batch')
const sync = 'wf_sync_and_diff'
const publish = 'wf_publish_patrol_report'
const now = () => new Date().toISOString()

function selection(value) {
  if (!value) return undefined
  const parts = /^([^\s/]{1,100})\/(\S{1,200})$/u.exec(value)
  if (!parts) throw new Error('模型格式应为 provider/model')
  return { provider: parts[1], model: parts[2] }
}

export function planFor(prompt, config = {}) {
  const text = wfReportDraft(reminderPrompt(prompt)).text
  if (auditPrompt(prompt)) return { kind: 'audit', tools: auditTools }
  if (kbEvalPrompt(prompt)) return { kind: 'kb', tools: kbEvalTools }
  if (kbSyncPrompt(prompt)) return { kind: 'kb_sync', tools: kbSyncTools }
  const review = /wf_sync_and_diff|代码评审|分支评审|增量评审|代码审查/u.test(text)
  if (review && /sync_only["']?\s*[:=]\s*true|仅同步|只同步/u.test(text) && !text.includes(publish)) return { kind: 'sync' }
  if (review || config.branches?.length) {
    const known = [...new Set(text.match(/\b(?:SITA|SITB|SITC|UAT)\b/g) ?? [])]
    const branches = config.branches?.length ? config.branches :
      known.length > 1 && (text.includes('分支') || known.length === 4) ? known : []
    return { kind: 'review', branches }
  }
  return { kind: text.includes(publish) || /发布.*(?:报告|知识库)/u.test(text) ? 'report' : 'other' }
}

function attempt(plan, item, env, retry, cancel) {
  let stopped = false, errors = 0
  let text = false, failed = false, busy = false, aborted = false
  let reason = '模型空回复', done = '', pending = false
  let runId = item[batchKey]
  const branch = item.branch
  return {
    interrupt() { this.stop('执行超过时限') },
    event({type, data = {}}) {
      if (type === 'assistant/message') {
        for (const part of data.message?.content ?? []) {
          if (part.type !== 'text' || !part.text?.trim()) continue
          text = true
          if (/<[｜|]?(?:DSML|tool_calls?)[｜|>\s]/iu.test(part.text)) this.fail('工具调用格式异常')
        }
      }
      if (type === 'tool/result' && (data.message?.isError || data.error) && ++errors >= 3) this.stop('工具连续执行失败')
      if (type === 'tool/result' && !(data.message?.isError || data.error)) errors = 0
      if (!failed && type === 'tool/result' && (data.message?.isError || data.error)) this.fail('工具调用失败')
      if (!stopped && type === 'turn/end' && data.reason?.kind === 'error') this.fail('模型请求或执行失败')
      if (!stopped && type === 'turn/end' && data.reason?.kind === 'aborted') aborted = true
    },
    fail(message) { if (!stopped) { failed = true; reason = message } },
    stop(message) {
      if (stopped) return
      this.fail(message)
      stopped = true
      cancel()
    },
    async invoke(name, args, execute) {
      if (done || pending) {
        this.stop('已完成本轮工具调用')
        throw new Error('本轮已结束')
      }
      if (busy || stopped) throw new Error('当前步骤正在执行或已结束')
      if (plan.tools ? !plan.tools.has(name) : auditTools.has(name) || kbEvalTools.has(name) || kbSyncTools.has(name)) throw new Error('任务类型不匹配')
      if (branch && (args.branch !== branch || args.env_code !== env)) throw new Error('仅处理本轮指定工作区和分支')
      if (plan.kind === 'sync' && (name !== sync || !args.sync_only)) throw new Error('此任务仅允许同步')
      if (name === sync && args.sync_only && ['review','report'].includes(plan.kind)) throw new Error('报告任务需要提取差异')
      if (name === sync && runId) throw new Error('本轮已提取差异，请使用已有 run_id')
      if (name === publish && (plan.kind === 'review' || runId) && (!runId || args.run_id !== runId)) {
        throw new Error('请使用本分支本次同步返回的 run_id')
      }
      busy = true
      try {
        const result = await execute()
        if (!result?.ok || result.pending_failed) {
          pending = !!(result?.pending || result?.pending_failed)
          this.fail(pending ? '有报告待补发' : name === sync ? '同步或提取差异失败' : '工具执行未成功')
        } else if (name === sync) {
          if (args.sync_only) done = '同步成功'
          else if (result.has_changes === false) {
            if (result.message?.includes('没有微服务包含分支')) this.fail('未找到目标分支')
            else if (result.published?.length) done = '无变更简报已发布'
            else if (plan.kind === 'report') reason = '无新增提交，未确认报告发布'
            else done = '无新增提交'
          } else if (result.run_id) {
            item[batchKey] = runId = result.run_id
            reason = '已提取差异，未确认发布'
          }
        } else if (name === publish && result.published?.length) done = '团队报告已保存并发布'
        else if (plan.tools && name.startsWith('wf_collect_') && result.sessions === 0) done = '无样本'
        else if (plan.tools && name.startsWith('wf_publish_') && result.recipients > 0) done = '管理员报告已发布'
        else reason = '未确认报告发布'
        return result
      } catch (error) {
        this.fail('工具执行异常')
        throw error
      } finally { busy = false }
    },
    finish() {
      if (done) return { state: 'success', reason: done }
      if (pending) return { state: 'pending', reason: '报告已保存，待补发' }
      if (aborted) return { state: 'failed', reason: '已取消' }
      if (plan.kind === 'other' && text && !failed) return { state: 'answered', reason: '已回复，未核验业务产出' }
      if (text && reason === '模型空回复') reason = '缺少必要工具结果'
      return { state: retry ? 'failed' : 'retry', reason }
    }
  }
}

export function createTaskControl(dir, onTeamsChanged) {
  const path = join(dir, 'workfollow-task-control.json')
  const saved = readJson(path, {})
  const tasks = new Map(Object.entries(saved.tasks ?? {}))
  let members = saved.members === true
  const active = new Map()
  const hooks = new Map()
  const save = () => writeJson(path, { members, tasks: Object.fromEntries(tasks) })
  for (const task of tasks.values()) {
    if (task.last?.state === 'running') {
      Object.assign(task.last, { state: 'failed', reason: '服务重启，执行结果未确认', ended: now() })
      for (const item of task.last.items) {
        if (['waiting','running'].includes(item.state)) item.state = 'failed'
      }
      save()
    }
  }

  // Preserve the native first receipt. Further turns are independent, bounded continuations.
  function attach(agent, env) {
    if (hooks.has(agent)) return
    const original = agent.followup
    const sessionId = String(agent.session.id)
    let interrupt, timeout
    function followup(message) {
      const raw = message?.content?.find(p => p.type === 'text')?.text
      const encoded = message?.source?.kind === 'schedule' && /^schedule_id_json: (.+)$/mu.exec(raw)?.[1]
      if (!encoded) return original.call(agent, message)
      const id = JSON.parse(encoded)
      if (active.has(id) || agent[runKey]) throw new Error('任务正在执行')
      const task = tasks.get(id) ?? {}
      const config = task.config ?? {}
      const plan = planFor(raw, config)
      const items = (plan.branches?.length ? plan.branches : ['']).map(branch => ({ branch, state: 'waiting' }))
      const last = { state:'running', started:now(), items }
      tasks.set(id, { ...task, last })
      active.set(id, sessionId)
      let index = 0, retry = false
      const primary = selection(config.primary) ?? agent.model?.current()
      function finish(state, reason) {
        clearTimeout(timeout)
        interrupt = undefined
        active.delete(id)
        delete agent[runKey]
        Object.assign(last, { state, reason, ended:now() })
        for (const item of items) {
          delete item[batchKey]
          if (['waiting','running'].includes(item.state)) Object.assign(item,{state:'failed',reason:'未完成'})
        }
        save()
      }
      interrupt = () => finish('failed','会话已关闭，执行结果未确认')
      function start() {
        const item = items[index]
        item.state = 'running'
        item.attempts = retry ? 2 : 1
        const model = (retry && selection(config.fallback)) || primary
        item.model = model ? model.provider + '/' + model.model : ''
        save()
        const current = agent[runKey] = attempt(plan, item, env, retry, () => agent.cancel({kind:'user'}))
        const extra = []
        if (item.branch) extra.push('本轮只处理 env_code='+JSON.stringify(env)+'、branch='+JSON.stringify(item.branch)+'，其他分支由系统独立调度。')
        if (plan.kind === 'review') extra.push(item[batchKey] ? '继续本次评审，使用 run_id='+item[batchKey]+'，勿重复同步。' :
          '先调用 wf_sync_and_diff 提取差异。有变更必须使用返回的 run_id 调用 wf_publish_patrol_report。完整评审后提交 findings 和 open_questions 数组，无缺陷传空数组，location 使用工作区相对路径#符号:L行号；未完成评审不得用空数组代替。')
        if (retry) extra.push('上次未完成。只使用已提供的结构化工具，禁止拼接工具名或输出工具标记。审计或评估从第一页重新采集。')
        const text = [raw,...extra].join('\n')
        try {
          if (model) agent.model.select(model)
          original.call(agent, { ...message, id: index || retry ? randomUUID() : message.id, content:[{type:'text',text}] })
        } catch { current.fail('模型选择或投递失败') }
        timeout = setTimeout(() => current.interrupt(), 15 * 60 * 1000)
        timeout.unref()
        Promise.resolve().then(() => agent.whenIdle()).finally(() => clearTimeout(timeout)).then(() => {
          if (agent[runKey] !== current) return
          Object.assign(item, current.finish())
          if (item.state === 'retry') {
            item.firstFailure = item.reason
            delete item.reason
            retry = true
            return start()
          }
          retry = false
          if (++index < items.length && item.reason !== '已取消') return start()
          const bad = items.filter(i => !['success','answered'].includes(i.state))
          const state = !bad.length ? items[0].state : bad.length < items.length ? 'partial' : bad[0].state
          const summary = items.length > 1 ? (items.length - bad.length) + '/' + items.length + ' 个分支完成' : item.reason
          finish(state, summary)
        }).catch(() => finish('failed','任务执行中断'))
      }
      try { start() } catch (error) { finish('failed','无法启动任务'); throw error }
    }
    agent.followup = followup
    hooks.set(agent, () => {
      if (agent.followup === followup) agent.followup = original
      interrupt?.()
    })
  }
  return {
    attach,
    detach(agent) { hooks.get(agent)?.(); hooks.delete(agent) },
    close() { for (const restore of hooks.values()) restore(); hooks.clear() },
    get members() { return members },
    async manage(service, body = {}) {
      if (body.action === 'teams') {
        if (typeof body.enabled !== 'boolean') throw new Error('请选择是否开放')
        const previous = members
        members = body.enabled
        try { save() } catch (err) { members = previous; throw err }
        await onTeamsChanged()
      }
      const entries = []
      if (service) {
        let page
        do {
          page = await service.list({offset:entries.length, limit:50})
          entries.push(...page.items)
        } while (page.items.length && entries.length < page.total)
      }
      if (body.action && !['teams', 'list'].includes(body.action)) {
        const entry = entries.find(e => e.id === body.id)
        if (!entry || entry.target.kind !== 'new') throw new Error('仅支持独立新会话任务')
        if (active.has(body.id) || entry.executionActive) throw new Error('任务执行中，请稍后重试')
        if (body.action === 'run') {
          const res = await service.run({id:entry.id},new AbortController().signal)
          if (res.code) throw new Error('任务正在执行或仍处于投递间隔内')
        } else if (body.action === 'save') {
          const {primary='',fallback='',branches=[]} = body
          selection(primary); selection(fallback)
          if (!Array.isArray(branches) || branches.length>16) throw new Error('最多 16 个分支')
          const config = {primary,fallback,branches:[...new Set(branches.map(b=>validateGitBranch(b)))]}
          const previous = tasks.get(entry.id)
          tasks.set(entry.id,{...previous,config})
          try { save() } catch (error) {
            if (previous) tasks.set(entry.id, previous)
            else tasks.delete(entry.id)
            throw error
          }
        } else throw new Error('不支持的操作')
      }
      return {members, tasks:entries.map(e => ({
        id:e.id,title:e.title,managed:e.target.kind==='new', ...tasks.get(e.id),
        delivered:e.lastDelivery?.deliveredAt, running:!!e.executionActive || active.has(e.id)
      }))}
    }
  }
}
