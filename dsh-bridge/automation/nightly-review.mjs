import { randomUUID } from 'node:crypto'
import { isMain, loadConfig, localDay, logger, parseOptions, readJson, validateGitBranch } from './config.mjs'
import { loadBridge, resolveEnvironmentRoot, reviewWithDsh } from './dsh-client.mjs'
import { collectEnvironmentReviewMaterial, multiRepoReviewPrompt, prepareReviewRanges, reviewCursorKey } from './review-material.mjs'
import { selectTargets, syncRepos, withSyncLock } from './sync-repos.mjs'
import { deliverPendingReport, loadPendingReport, mergeTeamIds, noChangeReport, queueReport, reviewReportMetadata,
  reviewStatePath, saveReviewEntries } from './report-delivery.mjs'

function splitReport(text, policy) {
  const summary = /^<!--\s*REVIEW_SUMMARY:\s*([^\r\n]+?)\s*-->/i.exec(text)
    ?? /^(?:#{1,3} +)?评审摘要[：:]?[ \t]*\n?([^\r\n]+)(?:\r?\n|$)/.exec(text)
  if (!summary) throw new Error('DSH 缺少可用于通知的评审摘要')
  let markdown = text.slice(summary[0].length).trim()
  let notify = policy !== 'never'
  if (policy === 'issues_only') {
    const verdict = /^<!--\s*HAS_ISSUES:\s*(true|false)\s*-->/i.exec(markdown)
    if (!verdict) throw new Error('DSH 缺少是否发现问题的明确结论')
    notify = verdict[1].toLowerCase() === 'true'
    markdown = markdown.slice(verdict[0].length).trim()
  }
  if (!markdown) throw new Error('DSH 缺少报告正文')
  return {
    summary: [...summary[1].trim()].slice(0, 120).join(''),
    markdown, notify,
  }
}

function targetLabel(env, target) {
  return target.id === env ? target.branch : `${env} / ${target.id}`
}

export async function nightlyReview(config, options = {}) {
  const { dryRun = false, force = false } = options
  const log = options.log ?? logger(config, 'review', dryRun)
  const targets = selectTargets(config, options.env, true)
  const branches = options.branch ? [validateGitBranch(options.branch)] : config.review.branches ?? []
  const policy = config.review.cliNotifyPolicy
  const statePath = reviewStatePath(config)
  let credentials
  const getCredentials = () => (credentials ??= loadBridge(config))

  const run = async () => {
    const sync = syncRepos(config, targets, { dryRun, log: logger(config, 'sync', dryRun), branches })
    const skillsReady = targets.every((target) => target.envCode || sync.get(target.id).status === 'ok')
    const state = readJson(statePath, {})
    const results = []
    const envGroups = new Map()
    for (const target of targets.filter((item) => item.reviewEnabled)) {
      const list = envGroups.get(target.envCode) ?? []
      list.push(target)
      envGroups.set(target.envCode, list)
    }

    const groups = [...envGroups.entries()].flatMap(([env, envTargets]) =>
      (branches.length ? branches : [undefined]).map(branch => ({ env, envTargets, branch })))
    for (const { env, envTargets, branch } of groups) {
      const scope = branch ? { env, branch } : { env }
      const label = branch ? env + '/' + branch : env
      const teamIds = mergeTeamIds(envTargets)
      const deliver = async (pending) => {
        const teams = await deliverPendingReport(config, env, pending, teamIds, state, getCredentials().internalToken, undefined, branch)
        log(teams.length ? `${label} 已确认发布至 ${teams.length} 个团队` : `${label} 暂无接收团队，保留报告和原游标`)
        return teams.length > 0
      }

      try {
        const pending = loadPendingReport(config, env, envTargets, branch)
        if (pending) {
          if (dryRun) {
            log(`${label} 有一份待发报告`)
          } else if (!await deliver(pending)) {
            results.push({ ...scope, status: 'pending' })
            continue
          }
        }

        const failedSync = envTargets.filter((target) => sync.get(target.id)?.status !== 'ok')
        if (failedSync.length || !skillsReady) {
          throw new Error('代码或 Skill 同步未完成')
        }

        const { items: changedItems, initial, baselines, matched } = prepareReviewRanges(config, envTargets, sync, state, { force, log, branch })
        if (!dryRun) saveReviewEntries(config, state, initial)

        if (!changedItems.length && matched && !dryRun && policy === 'always') {
          const day = localDay()
          const report = noChangeReport(config, env, branch, day, randomUUID())
          const quiet = { report, team_ids: teamIds, cursors: {} }
          queueReport(config, env, day, quiet, branch)
          results.push({ ...scope, status: await deliver(quiet) ? 'published' : 'pending' })
          continue
        }
        if (!changedItems.length) {
          log(`${label} ${matched ? '没有新提交' : '没有微服务包含该分支'}`)
          results.push({ ...scope, status: 'skipped' })
          continue
        }

        let envRoot = null
        try {
          envRoot = resolveEnvironmentRoot(config, getCredentials().bridge, env)
        } catch {
          if (!dryRun) throw new Error('请先配置有效的 bridge.json')
        }

        const collected = await collectEnvironmentReviewMaterial(envRoot, changedItems, config)
        if (dryRun) {
          const totalCommits = collected.reduce((sum, item) => sum + item.range.count, 0)
          const services = collected.map((item) => item.target.id).join(', ')
          const truncated = collected.some((item) => item.material.diff.truncated) ? '，代码差异已按上限截断' : ''
          log(`${label} 待评审 ${collected.length} 个服务（${services}），共 ${totalCommits} 个提交${truncated}`)
          results.push({ ...scope, status: 'dry-run' })
          continue
        }

        // Keep comparison windows stable across model failures and restarts.
        saveReviewEntries(config, state, baselines)

        const prompt = multiRepoReviewPrompt(env, collected, config.review.commitLimit, branch)
          + (policy === 'issues_only' ? '\n在摘要和正文之间单独输出 <!-- HAS_ISSUES: true --> 或 <!-- HAS_ISSUES: false -->，仅有已确认问题填 true。' : '')
        const response = await reviewWithDsh(
          config,
          { envCode: env, targets: changedItems.map((item) => item.target) },
          prompt,
          getCredentials(),
        )
        const { summary, markdown, notify } = splitReport(response, policy)
        const day = localDay()
        const name = branch ?? (changedItems.length > 1 ? env : targetLabel(env, changedItems[0].target))
        const detail = changedItems.length > 1 ? ` · ${changedItems.length} 个服务变更` : ''
        const title = `【夜间代码评审】${name}（${day}${detail}）`
        const report = {
          ...reviewReportMetadata(config, env, changedItems, branch),
          env_code: env, summary, markdown, notify_members: notify, title: title.slice(0, 200),
          category_name: config.review.categoryName, tags: [...new Set(['代码评审', env, ...(branch ? [branch.slice(0, 120)] : [])])],
        }
        const cursors = Object.fromEntries(changedItems.map(({ target, range }) => [reviewCursorKey(target, branch), range.head]))
        const pendingItem = { report, team_ids: teamIds, cursors }
        queueReport(config, env, day, pendingItem, branch)
        const delivered = await deliver(pendingItem)
        results.push({ ...scope, status: delivered ? 'published' : 'pending' })
      } catch (error) {
        log(`${label} 评审未完成：${error.code ? '本地文件或服务操作失败' : error.message}`)
        results.push({ ...scope, status: 'failed' })
      }
    }
    return {
      results,
      failed: [...sync.values()].some((item) => item.status !== 'ok') || results.some((item) => item.status === 'failed'),
    }
  }

  return dryRun ? run() : withSyncLock(config, run)
}

if (isMain(import.meta.url)) {
  try {
    const options = parseOptions(process.argv.slice(2), true)
    if (options.help) console.log('用法：node nightly-review.mjs [--config 文件] [--env 环境] [--branch 分支] [--dry-run] [--force]')
    else if ((await nightlyReview(loadConfig(options.configPath), options)).failed) process.exitCode = 1
  } catch (error) {
    console.error(error.message)
    process.exitCode = 1
  }
}
