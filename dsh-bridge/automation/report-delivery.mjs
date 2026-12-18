import { randomUUID } from 'node:crypto'
import { rmSync } from 'node:fs'
import { join } from 'node:path'
import { readJson, reportHeaders, validateGitBranch, writeJson, writePrivate } from './config.mjs'
import { postJson } from './dsh-client.mjs'

const REVIEW_RUN_ID = /^[0-9a-f-]{36}$/

export function mergeTeamIds(targets) {
  return [...new Set(targets.flatMap((target) => target.teamIds ?? []).map((id) => id.trim()).filter(Boolean))]
}

export function reviewRunPath(config, id) {
  if (typeof id !== 'string' || !REVIEW_RUN_ID.test(id)) throw new Error('评审批次 ID 无效')
  return join(config.stateDir, 'runs', id + '.json')
}

export function reviewStatePath(config) {
  return join(config.stateDir, 'review-state.json')
}

export function saveReviewEntries(config, state, updates) {
  if (!Object.keys(updates).length) return
  Object.assign(state, updates)
  writeJson(reviewStatePath(config), state)
}

export function scopeKey(env, branch) {
  if (!branch) return env
  const alphabet = 'abcdefghijklmnopqrstuvwxyz234567'
  let encoded = ''
  let pending = 0
  let bits = 0
  // Reversible, case-stable filename for branch names on Windows.
  for (const byte of Buffer.from(validateGitBranch(branch))) {
    pending = (pending << 8) | byte
    bits += 8
    while (bits >= 5) {
      bits -= 5
      encoded += alphabet[(pending >>> bits) & 31]
    }
  }
  if (bits) encoded += alphabet[(pending << (5 - bits)) & 31]
  return env + '__.' + encoded
}

function pendingPath(config, env, branch) {
  return join(config.stateDir, 'pending', scopeKey(env, branch) + '.json')
}

export function loadPendingReport(config, env, targets, branch) {
  const stored = readJson(pendingPath(config, env, branch), null)
  if (!stored) return null
  if (stored.report) return stored
  // v1 queued only the report, with one Git mirror per environment.
  const targetId = targets.length === 1 ? targets[0].id : env
  return {
    report: stored,
    team_ids: mergeTeamIds(targets),
    cursors: stored.head_commit ? { [targetId]: stored.head_commit } : {},
  }
}

export function queueReport(config, env, day, pending, branch) {
  const { summary, markdown } = pending.report
  writePrivate(join(config.stateDir, 'reports', day, scopeKey(env, branch) + '.md'), `${summary}\n\n${markdown}\n`)
  writeJson(pendingPath(config, env, branch), pending)
}

export async function deliverPendingReport(config, env, pending, fallbackTeams, state, token, signal, branch) {
  const publicUrl = process.env.WF_DSH_PUBLIC_URL || (config.bridgePath && readJson(config.bridgePath, {}).public_url)
  const requestTimeout = AbortSignal.timeout(30_000)
  const { status, body } = await postJson(`${config.workfollowUrl}/api/dsh/reports/publish`, {
    ...pending.report,
    team_ids: pending.team_ids?.length ? pending.team_ids : fallbackTeams,
  }, reportHeaders(token, publicUrl), signal ? AbortSignal.any([signal, requestTimeout]) : requestTimeout, 'WorkFollow 发布')
  if (status !== 200 || body?.ok !== true || body.idempotency_key !== pending.report.idempotency_key
      || !Array.isArray(body.published)) {
    throw new Error('WorkFollow 未确认发布')
  }
  if (!body.published.length) {
    if (body.skipped_reason === 'no_target_teams') return []
    throw new Error('WorkFollow 没有返回发布结果')
  }
  const updates = Object.fromEntries(Object.entries(pending.cursors ?? {}).map(
    ([id, head]) => [id, { last_reviewed_commit: head }],
  ))
  saveReviewEntries(config, state, updates)
  if (pending.run_id) rmSync(reviewRunPath(config, pending.run_id), { force: true })
  rmSync(pendingPath(config, env, branch), { force: true })
  return body.published
}

function stableReportKey(config, env, identity, branch) {
  const ledger = join(config.stateDir, 'report-keys', scopeKey(env, branch) + '.json')
  const keys = readJson(ledger, {})
  if (!Object.hasOwn(keys, identity)) {
    keys[identity] = `code-review:${env}:${randomUUID()}`
    writeJson(ledger, keys)
  }
  return keys[identity]
}

export function standaloneReportMetadata(config, env, day, title, branch, occurrence) {
  const identity = occurrence ? ['occurrence', occurrence] : [branch ?? 'patrol', day, title]
  const idempotency_key = stableReportKey(config, env, JSON.stringify(identity), branch)
  return { branch: branch ?? 'patrol', base_commit: '', head_commit: day, idempotency_key }
}

export function noChangeReport(config, env, branch, day, occurrence) {
  const title = `【每日质量巡检】${branch ?? env}（${day} · 无新增提交）`
  const summary = '本次同步完成，未发现需要评审的新增提交。'
  return {
    ...standaloneReportMetadata(config, env, day, title, branch, occurrence),
    env_code: env, title: [...title].slice(0, 200).join(''), summary, markdown: summary,
    category_name: config.review.categoryName, tags: ['质量巡检', env], notify_members: true,
  }
}

export function reviewReportMetadata(config, env, items, branch) {
  if (items.length === 1 && !branch) {
    const { target, range } = items[0]
    const prefix = target.id === env ? `code-review:${env}` : `code-review:${env}:${target.id}`
    return {
      branch: target.branch.slice(0, 255),
      base_commit: (range.base ?? '').slice(0, 128),
      head_commit: range.head.slice(0, 128),
      idempotency_key: `${prefix}:${range.head}`.slice(0, 160),
    }
  }
  const ordered = [...items].sort((a, b) => a.target.id.localeCompare(b.target.id))
  return {
    branch: branch ?? [...new Set(ordered.map(({ target }) => target.branch))].join(', ').slice(0, 255),
    base_commit: ordered.map(({ target, range }) => `${target.id}:${(range.base || 'init').slice(0, 8)}`).join(',').slice(0, 128),
    head_commit: ordered.map(({ target, range }) => `${target.id}:${range.head.slice(0, 8)}`).join(',').slice(0, 128),
    idempotency_key: stableReportKey(config, env, JSON.stringify(ordered.map(({ target, range }) => [target.id, range.head])), branch),
  }
}
