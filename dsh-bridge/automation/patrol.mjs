import { kbEvalTools } from '../workfollow-kb-eval.mjs'
import { auditTools, auditWorker } from '../workfollow-usage-audit.mjs'
import {
  evaluateFollowupFixes,
  extractReviewFindings,
  loadKbAnchorCheck,
  pruneAutomationState,
  recordReviewFindings,
  recordSemanticDriftOnSync,
  runKbAnchorCheck,
} from '../workfollow-kb-signals.mjs'
import { randomUUID } from 'node:crypto'
import { dirname } from 'node:path'
import { setImmediate as yieldToEvents } from 'node:timers/promises'
import { isMain, isSameOrInsideReal, loadPatrolConfig, logger, readJson, sameDirectory, validateGitBranch, writeJson } from './config.mjs'
import { publicationResult } from '../workfollow-team-reports.mjs'
import { loadBridge, resolveEnvironmentRoot } from './dsh-client.mjs'
import { collectEnvironmentReviewMaterial, environmentReviewEvidence, prepareReviewRanges, reviewCursorKey, reviewEntry } from './review-material.mjs'
import { deliverPendingReport, loadPendingReport, mergeTeamIds, noChangeReport, queueReport, reviewReportMetadata,
  reviewRunPath, reviewStatePath, saveReviewEntries, standaloneReportMetadata } from './report-delivery.mjs'
import { syncRepos, withSyncLock } from './sync-repos.mjs'

const ENVIRONMENT_ID = /^[a-zA-Z0-9_-]{1,32}$/
const SHANGHAI_DAY = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Asia/Shanghai', dateStyle: 'short' })

function environment(config, credentials, env, session) {
  if (typeof env !== 'string' || !ENVIRONMENT_ID.test(env) || env === 'ALL') throw new Error('代码环境无效')
  const root = resolveEnvironmentRoot(config, credentials.bridge, env)
  if (!root || (session.cwd && !sameDirectory(root, session.cwd))) {
    throw new Error('巡检环境必须与定时任务选中的代码工作区一致')
  }
  const targets = config.targets.filter((target) => target.envCode === env)
  if (targets.some((target) => !isSameOrInsideReal(target.path, root))) {
    throw new Error('代码镜像必须位于所选环境工作区内')
  }
  return { root, targets, reviewTargets: targets.filter((target) => target.reviewEnabled), teams: mergeTeamIds(targets) }
}

async function tryDelivery(config, env, pending, teams, state, credentials, signal, log, branch) {
  try {
    const published = await deliverPendingReport(config, env, pending, teams, state, credentials.internalToken, signal, branch)
    if (published.length) {
      log(`${env} 已确认发布至 ${published.length} 个团队`)
      return publicationResult(published)
    }
    log(`${env} 暂无接收团队，已保留待发报告`)
    return { ok: false, pending: true, message: '暂无接收团队，已保留报告和原游标' }
  } catch (error) {
    const message = error.code ? '报告投递或保存失败' : error.message
    log(`${env} 保留待发报告：${message}`)
    return { ok: false, pending: true, message }
  }
}

async function syncTargets(config, targets, signal, branch) {
  const log = logger(config, 'sync', false)
  const results = new Map()
  // Yield between mirrors so an abort can be received while the worker holds the lock.
  for (const target of targets) {
    await yieldToEvents()
    signal?.throwIfAborted()
    results.set(target.id, syncRepos(config, [target], { log, branches: branch ? [branch] : [] }).get(target.id))
  }
  return results
}

export async function syncAndDiff(config, args, session, signal) {
  const { env_code: env, sync_only: syncOnly = false, force = false } = args
  const branch = args.branch === undefined ? undefined : validateGitBranch(args.branch)
  if (typeof syncOnly !== 'boolean' || typeof force !== 'boolean' || (env === 'ALL' && !syncOnly)) {
    throw new Error('ALL 只能用于单纯同步')
  }
  const credentials = loadBridge(config)
  const selected = env === 'ALL' ? null : environment(config, credentials, env, session)
  const targets = selected
    ? config.targets.filter((target) => !target.envCode || target.envCode === env)
    : config.targets
  if (selected && !selected.targets.length) throw new Error('该环境没有配置代码镜像')
  if (!syncOnly && !selected.reviewTargets.length) throw new Error('该环境没有启用代码评审')

  return withSyncLock(config, async () => {
    const synced = await syncTargets(config, targets, signal, branch)
    const failed = [...synced].filter(([, item]) => item.status !== 'ok')
      .map(([id, item]) => ({ id, error: item.error }))
    const changedRepos = [...synced].filter(([, item]) => item.changed).map(([id]) => id)
    let reviewFollowup = { checked: 0, resolved: 0, expired: 0 }
    try {
      pruneAutomationState(config.stateDir, {
        dshHome: process.env.DSH_HOME || null,
        sessionRetentionDays: Number(credentials.bridge.session_retention_days ?? 0),
      })
      reviewFollowup = evaluateFollowupFixes(config.stateDir, targets)
    } catch { /* Never block sync on passive maintenance */ }
    let kbAnchorCheck = null
    let semanticDrift = { checked_files: 0, affected_docs: 0 }
    const checkEnv = selected ? env : Object.keys(credentials.bridge.environments ?? {})[0]
    const checkRoot = selected?.root ?? (checkEnv ? resolveEnvironmentRoot(config, credentials.bridge, checkEnv) : null)
    if (checkRoot) {
      if (changedRepos.length > 0) {
        try {
          semanticDrift = recordSemanticDriftOnSync({
            stateDir: config.stateDir,
            appsRoot: checkRoot,
            targets,
            synced,
            bridge: credentials.bridge,
            configDir: dirname(config.bridgePath),
          })
        } catch { /* Never block sync on optional affected lookup */ }
      }
      if (changedRepos.length > 0 || !loadKbAnchorCheck(config.stateDir)) {
        try {
          kbAnchorCheck = runKbAnchorCheck({
            stateDir: config.stateDir,
            envCode: checkEnv,
            appsRoot: checkRoot,
            bridge: credentials.bridge,
            configDir: dirname(config.bridgePath),
          })
        } catch { /* Never block sync on optional kb_check */ }
      }
    }
    if (syncOnly) {
      return {
        ok: failed.length === 0, synced_count: synced.size - failed.length,
        changed_repos: changedRepos,
        failed_repos: failed,
        ...(kbAnchorCheck && kbAnchorCheck.status !== 'skipped' ? { kb_anchor_check: { status: kbAnchorCheck.status, total_issues: kbAnchorCheck.total_issues } } : {}),
        ...(semanticDrift.affected_docs ? { kb_semantic_drift: semanticDrift } : {}),
        ...(reviewFollowup.resolved || reviewFollowup.expired ? { review_followup: reviewFollowup } : {}),
      }
    }

    const state = readJson(reviewStatePath(config), {})
    const log = logger(config, 'review', false)
    const pending = loadPendingReport(config, env, selected.reviewTargets, branch)
    if (pending) {
      const retry = await tryDelivery(config, env, pending, selected.teams, state, credentials, signal, log, branch)
      if (!retry.ok) return retry
    }
    const required = new Set(targets.filter((target) => !target.envCode || target.reviewEnabled).map((target) => target.id))
    if (failed.some(({ id }) => required.has(id))) {
      return { ok: false, message: '代码或 Skill 同步未完成', failed_repos: failed }
    }

    const { items, initial, baselines, matched } = prepareReviewRanges(config, selected.reviewTargets, synced, state, { force, log, branch })
    saveReviewEntries(config, state, initial)
    if (!items.length && matched && session.notifyPolicy === 'always') {
      const day = SHANGHAI_DAY.format()
      const report = noChangeReport(config, env, branch, day, session.id)
      const quiet = { report, team_ids: selected.teams, cursors: {} }
      queueReport(config, env, day, quiet, branch)
      const result = await tryDelivery(config, env, quiet, selected.teams, state, credentials, signal, log, branch)
      return { has_changes: false, ...result }
    }
    if (!items.length) return { ok: true, has_changes: false, message: matched ? '无新增提交，无需评审' :
      '当前工作区没有微服务包含分支 ' + branch }

    saveReviewEntries(config, state, baselines)
    signal?.throwIfAborted()
    const collected = await collectEnvironmentReviewMaterial(selected.root, items, config, signal)
    signal?.throwIfAborted()
    const runId = randomUUID()
    const changedServices = items.map(({ target }) => target.id)
    writeJson(reviewRunPath(config, runId), {
      session_id: session.id, env_code: env, branch,
      metadata: reviewReportMetadata(config, env, items, branch),
      team_ids: selected.teams,
      cursors: Object.fromEntries(items.map(({ target, range }) => [reviewCursorKey(target, branch), range.head])),
      previous: Object.fromEntries(items.map(({ target, previous }) => [target.id, previous])),
      changed_services: changedServices,
      changed_files: [...new Set(collected.flatMap(({relativePath, material}) => {
        if (material.diff.truncated) return []
        const prefix = relativePath === '.' ? '' : relativePath + '/'
        return material.files.text.split('\n').flatMap(line => {
          const match = /^[A-Z]\t([^"\t]+)$/u.exec(line)
          return match ? [prefix + match[1]] : []
        })
      }))],
    })
    return {
      ok: true, has_changes: true, run_id: runId, env_code: env, branch,
      changed_services: changedServices,
      total_commits: collected.reduce((total, item) => total + item.range.count, 0),
      material_text: environmentReviewEvidence(collected, config.review.commitLimit),
    }
  }, { signal })
}

function reportText(value, label, maxLength) {
  const text = typeof value === 'string' ? value.trim() : ''
  if (!text || [...text].length > maxLength) throw new Error(`${label}必填，最多 ${maxLength} 字`)
  return text
}

function resolveTeams(requested, configured, run) {
  if (requested === undefined) return run?.team_ids ?? configured
  if (!Array.isArray(requested) || requested.some((id) => typeof id !== 'string' || !configured.includes(id))) {
    throw new Error('指定团队必须在该环境的自动化接收团队中配置')
  }
  return requested.length ? [...new Set(requested)] : (run?.team_ids ?? configured)
}

export async function publishPatrolReport(config, args, session, signal) {
  const { env_code: env, run_id: runId, has_issues: hasIssues } = args
  const branch = args.branch === undefined ? undefined : validateGitBranch(args.branch)
  if (typeof hasIssues !== 'boolean') throw new Error('请明确本次巡检是否有问题')
  const summary = reportText(args.summary, '摘要', 120)
  const markdown = typeof args.markdown === 'string' ? args.markdown.trim() : ''
  if (!markdown || Buffer.byteLength(markdown, 'utf8') > 2 * 1024 * 1024) throw new Error('报告正文必填，最大 2 MiB')
  const credentials = loadBridge(config)
  const selected = environment(config, credentials, env, session)
  const day = SHANGHAI_DAY.format()
  const title = reportText(args.title ?? `【每日质量巡检】${branch ?? env}（${day} · ${hasIssues ? '发现问题' : '正常'}）`, '标题', 200)
  const category = reportText(args.category_name ?? config.review.categoryName, '分类', 120)

  return withSyncLock(config, async () => {
    const state = readJson(reviewStatePath(config), {})
    const log = logger(config, 'review', false)
    const existing = loadPendingReport(config, env, selected.reviewTargets, branch)
    const run = runId === undefined ? null : readJson(reviewRunPath(config, runId), null)
    if (runId !== undefined && (!run || run.session_id !== session.id || run.env_code !== env || run.branch !== branch)) {
      throw new Error('找不到当前定时任务和分支的评审批次，请重新获取增量变更')
    }
    if (existing) {
      const retry = await tryDelivery(config, env, existing, selected.teams, state, credentials, signal, log, branch)
      if (!retry.ok || (runId && runId === existing.run_id)) return retry
    }
    if (run) {
      const current = new Map(selected.reviewTargets.map((target) => [target.id, target]))
      if (Object.entries(run.previous).some(([id, previous]) => !current.has(id) ||
          (reviewEntry(state, selected.reviewTargets, current.get(id), branch).last_reviewed_commit ?? null) !== previous)) {
        throw new Error('另一任务已更新评审进度，请重新获取增量变更')
      }
    }
    const teams = resolveTeams(args.team_ids, selected.teams, run)
    const always = session.notifyPolicy === 'always'
    const report = {
      ...(args.findings !== undefined || args.open_questions !== undefined ? {
        findings: args.findings, open_questions: args.open_questions,
        changed_files: run ? run.changed_files ?? [] : args.changed_files ?? [],
      } : {}),
      ...(run?.metadata ?? standaloneReportMetadata(config, env, day, title, branch, session.id)),
      env_code: env, title, summary, markdown, category_name: category,
      tags: [...new Set(['质量巡检', env, ...(branch ? [branch.slice(0, 120)] : [])])],
      notify_members: always || (session.notifyPolicy !== 'never' && hasIssues),
    }
    const pending = { report, team_ids: teams, cursors: run?.cursors ?? {}, ...(runId ? { run_id: runId } : {}) }
    queueReport(config, env, day, pending, branch)
    const delivery = await tryDelivery(config, env, pending, selected.teams, state, credentials, signal, log, branch)
    if (hasIssues) {
      try {
        const repoCommits = {}
        for (const target of selected.reviewTargets) {
          const cursorKey = reviewCursorKey(target, branch)
          const head = run?.cursors?.[cursorKey] ?? reviewEntry(state, selected.reviewTargets, target, branch).last_reviewed_commit
          if (head) repoCommits[target.id] = head
        }
        const extracted = extractReviewFindings(markdown, { envCode: env, branch, repoCommits })
        if (extracted.length) recordReviewFindings(config.stateDir, extracted)
      } catch { /* Never block report publication on outcome extraction */ }
    }
    return delivery
  }, { signal })
}

if (isMain(import.meta.url) && process.send) {
  const controller = new AbortController()
  process.on('disconnect', () => controller.abort())
  process.on('message', async (request) => {
    if (request.abort) {
      controller.abort()
      return
    }
    const { name, args, session } = request
    let result
    try {
      if (auditTools.has(name) || kbEvalTools.has(name)) {
        result = await auditWorker(name, args, controller.signal)
      } else {
        const config = loadPatrolConfig(name === 'wf_publish_patrol_report' && !args.run_id)
        const operation = name === 'wf_sync_and_diff' ? syncAndDiff : publishPatrolReport
        result = await operation(config, args, session, controller.signal)
      }
    } catch (error) {
      result = { ok: false, ...(error.pendingReport && {pending: true}), message: controller.signal.aborted ? '任务已取消' : error.message }
    }
    if (process.connected) process.send(result, () => process.disconnect())
  })
}
