import { randomUUID } from 'node:crypto'
import { rmSync } from 'node:fs'
import { join } from 'node:path'
import { readJson, writeJson, writePrivate } from './config.mjs'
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

function pendingPath(config, env) {
  return join(config.stateDir, 'pending', env + '.json')
}

export function loadPendingReport(config, env, targets) {
  const stored = readJson(pendingPath(config, env), null)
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

export function queueReport(config, env, day, pending) {
  const { summary, markdown } = pending.report
  writePrivate(join(config.stateDir, 'reports', day, env + '.md'), `${summary}\n\n${markdown}\n`)
  writeJson(pendingPath(config, env), pending)
}

export async function deliverPendingReport(config, env, pending, fallbackTeams, state, token, signal) {
  const requestTimeout = AbortSignal.timeout(30_000)
  const { status, body } = await postJson(`${config.workfollowUrl}/api/dsh/reports/publish`, {
    ...pending.report,
    team_ids: pending.team_ids?.length ? pending.team_ids : fallbackTeams,
  }, { 'x-wf-internal-token': token }, signal ? AbortSignal.any([signal, requestTimeout]) : requestTimeout, 'WorkFollow 发布')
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
  rmSync(pendingPath(config, env), { force: true })
  return body.published
}

function stableReportKey(config, env, identity) {
  const ledger = join(config.stateDir, 'report-keys', env + '.json')
  const keys = readJson(ledger, {})
  if (!Object.hasOwn(keys, identity)) {
    keys[identity] = `code-review:${env}:${randomUUID()}`
    writeJson(ledger, keys)
  }
  return keys[identity]
}

export function standaloneReportMetadata(config, env, day, title) {
  const idempotency_key = stableReportKey(config, env, JSON.stringify(['patrol', day, title]))
  return { branch: 'patrol', base_commit: '', head_commit: day, idempotency_key }
}

export function reviewReportMetadata(config, env, items) {
  if (items.length === 1) {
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
    branch: [...new Set(ordered.map(({ target }) => target.branch))].join(', ').slice(0, 255),
    base_commit: ordered.map(({ target, range }) => `${target.id}:${(range.base || 'init').slice(0, 8)}`).join(',').slice(0, 128),
    head_commit: ordered.map(({ target, range }) => `${target.id}:${range.head.slice(0, 8)}`).join(',').slice(0, 128),
    idempotency_key: stableReportKey(config, env, JSON.stringify(ordered.map(({ target, range }) => [target.id, range.head]))),
  }
}
