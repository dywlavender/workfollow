import { isMain, loadConfig, localDay, logger, parseOptions, readJson } from './config.mjs'
import { loadBridge, resolveEnvironmentRoot, reviewWithDsh } from './dsh-client.mjs'
import { collectEnvironmentReviewMaterial, multiRepoReviewPrompt, prepareReviewRanges } from './review-material.mjs'
import { selectTargets, syncRepos, withSyncLock } from './sync-repos.mjs'
import { deliverPendingReport, loadPendingReport, mergeTeamIds, queueReport, reviewReportMetadata,
  reviewStatePath, saveReviewEntries } from './report-delivery.mjs'

function splitReport(text) {
  const summary = /^<!--\s*REVIEW_SUMMARY:\s*([^\r\n]+?)\s*-->/i.exec(text)
    ?? /^(?:#{1,3} +)?评审摘要[：:]?[ \t]*\n?([^\r\n]+)(?:\r?\n|$)/.exec(text)
  if (!summary) throw new Error('DSH 缺少可用于通知的评审摘要')
  const markdown = text.slice(summary[0].length).trim()
  if (!markdown) throw new Error('DSH 缺少报告正文')
  return {
    summary: [...summary[1].trim()].slice(0, 120).join(''),
    markdown,
  }
}

function targetLabel(env, target) {
  return target.id === env ? target.branch : `${env} / ${target.id}`
}

export async function nightlyReview(config, options = {}) {
  const { dryRun = false, force = false } = options
  const log = options.log ?? logger(config, 'review', dryRun)
  const targets = selectTargets(config, options.env, true)
  const statePath = reviewStatePath(config)
  let credentials
  const getCredentials = () => (credentials ??= loadBridge(config))

  const run = async () => {
    const sync = syncRepos(config, targets, { dryRun, log: logger(config, 'sync', dryRun) })
    const skillsReady = targets.every((target) => target.envCode || sync.get(target.id).status === 'ok')
    const state = readJson(statePath, {})
    const results = []
    const envGroups = new Map()
    for (const target of targets.filter((item) => item.reviewEnabled)) {
      const list = envGroups.get(target.envCode) ?? []
      list.push(target)
      envGroups.set(target.envCode, list)
    }

    for (const [env, envTargets] of envGroups.entries()) {
      const teamIds = mergeTeamIds(envTargets)
      const deliver = async (pending) => {
        const teams = await deliverPendingReport(config, env, pending, teamIds, state, getCredentials().internalToken)
        log(teams.length ? `${env} 已确认发布至 ${teams.length} 个团队` : `${env} 暂无接收团队，保留报告和原游标`)
        return teams.length > 0
      }

      try {
        const pending = loadPendingReport(config, env, envTargets)
        if (pending) {
          if (dryRun) {
            log(`${env} 有一份待发报告`)
          } else if (!await deliver(pending)) {
            results.push({ env, status: 'pending' })
            continue
          }
        }

        const failedSync = envTargets.filter((target) => sync.get(target.id)?.status !== 'ok')
        if (failedSync.length || !skillsReady) {
          throw new Error('代码或 Skill 同步未完成')
        }

        const { items: changedItems, initial, baselines } = prepareReviewRanges(config, envTargets, sync, state, { force, log })
        if (!dryRun) saveReviewEntries(config, state, initial)

        if (!changedItems.length) {
          log(`${env} 没有新提交`)
          results.push({ env, status: 'skipped' })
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
          log(`${env} 待评审 ${collected.length} 个服务（${services}），共 ${totalCommits} 个提交${truncated}`)
          results.push({ env, status: 'dry-run' })
          continue
        }

        // Keep comparison windows stable across model failures and restarts.
        saveReviewEntries(config, state, baselines)

        const prompt = multiRepoReviewPrompt(env, collected, config.review.commitLimit)
        const response = await reviewWithDsh(
          config,
          { envCode: env, targets: changedItems.map((item) => item.target) },
          prompt,
          getCredentials(),
        )
        const { summary, markdown } = splitReport(response)
        const day = localDay()
        const title = changedItems.length > 1
          ? `【夜间代码评审】${env}（${day} · ${changedItems.length} 个服务变更）`
          : `【夜间代码评审】${targetLabel(env, changedItems[0].target)}（${day}）`
        const report = {
          ...reviewReportMetadata(config, env, changedItems),
          env_code: env, summary, markdown, title: title.slice(0, 200),
          category_name: config.review.categoryName, tags: ['代码评审', env],
        }
        const cursors = Object.fromEntries(changedItems.map(({ target, range }) => [target.id, range.head]))
        const pendingItem = { report, team_ids: teamIds, cursors }
        queueReport(config, env, day, pendingItem)
        const delivered = await deliver(pendingItem)
        results.push({ env, status: delivered ? 'published' : 'pending' })
      } catch (error) {
        log(`${env} 评审未完成：${error.code ? '本地文件或服务操作失败' : error.message}`)
        results.push({ env, status: 'failed' })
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
    if (options.help) console.log('用法：node nightly-review.mjs [--config 文件] [--env 环境] [--dry-run] [--force]')
    else if ((await nightlyReview(loadConfig(options.configPath), options)).failed) process.exitCode = 1
  } catch (error) {
    console.error(error.message)
    process.exitCode = 1
  }
}
