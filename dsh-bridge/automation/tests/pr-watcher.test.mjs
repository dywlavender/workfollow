import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import { loadConfig, readJson, writeJson } from '../config.mjs'
import { parseLsRemote, parsePrReviewResponse, prStatePath, runPrWatchTick } from '../pr-watcher.mjs'

function git(cwd, ...args) {
  return execFileSync('git', args, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
}

function commitAs(cwd, name, email, msg, files) {
  for (const [file, content] of Object.entries(files)) writeFileSync(join(cwd, file), content)
  git(cwd, 'add', '.')
  execFileSync('git', ['commit', '-m', msg], {
    cwd,
    stdio: 'ignore',
    env: {
      ...process.env,
      GIT_AUTHOR_NAME: name,
      GIT_AUTHOR_EMAIL: email,
      GIT_COMMITTER_NAME: name,
      GIT_COMMITTER_EMAIL: email,
    },
  })
  return git(cwd, 'rev-parse', 'HEAD')
}

function createRepoPair(rootDir, workspaceDir, name) {
  const origin = join(rootDir, `${name}.git`)
  const upstream = join(rootDir, `upstream-${name}`)
  const mirror = join(workspaceDir, name)
  mkdirSync(upstream, { recursive: true })
  git(rootDir, 'init', '--bare', '--initial-branch=master', origin)
  git(upstream, 'init', '--initial-branch=master')
  git(upstream, 'remote', 'add', 'origin', origin)
  commitAs(upstream, 'Init', 'init@example.test', 'initial', { 'base.txt': 'v0\n' })
  git(upstream, 'push', 'origin', 'master')
  git(upstream, 'checkout', '-b', 'SITA')
  git(upstream, 'push', 'origin', 'SITA')
  git(rootDir, 'clone', origin, mirror)

  function createPrRef(prId, sourceBranch, targetBranch = 'SITA', { includeMerge = true } = {}) {
    const headSha = git(upstream, 'rev-parse', sourceBranch)
    git(origin, 'update-ref', `refs/pull/${prId}/head`, headSha)
    if (includeMerge) {
      git(upstream, 'checkout', targetBranch)
      const beforeTarget = git(upstream, 'rev-parse', targetBranch)
      git(upstream, 'checkout', '--detach', beforeTarget)
      execFileSync('git', ['merge', '--no-ff', sourceBranch, '-m', `Synthetic merge PR #${prId}`], {
        cwd: upstream,
        stdio: 'ignore',
        env: {
          ...process.env,
          GIT_AUTHOR_NAME: 'Git Server',
          GIT_AUTHOR_EMAIL: 'git@example.test',
          GIT_COMMITTER_NAME: 'Git Server',
          GIT_COMMITTER_EMAIL: 'git@example.test',
        },
      })
      const mergeSha = git(upstream, 'rev-parse', 'HEAD')
      git(upstream, 'push', 'origin', `${mergeSha}:refs/pull/${prId}/MERGE`, '--force')
      git(upstream, 'checkout', targetBranch)
      return { headSha, mergeSha }
    }
    return { headSha, mergeSha: null }
  }

  return { origin, upstream, mirror, createPrRef }
}

test('parseLsRemote handles lowercase head and uppercase MERGE refs and prioritizes DEV-* branches', () => {
  const sha1 = '1'.repeat(40)
  const sha2 = '2'.repeat(40)
  const raw = [
    `${sha1}\trefs/heads/feature-alias`,
    `${sha1}\trefs/heads/DEV-2026018`,
    `${sha1}\trefs/pull/123/head`,
    `${sha2}\trefs/pull/123/MERGE`,
    `${sha2}\trefs/tags/v1.0^{}`,
  ].join('\n')
  const parsed = parseLsRemote(raw)
  assert.deepEqual(parsed.shaToBranches.get(sha1), ['DEV-2026018', 'feature-alias'])
  assert.deepEqual(parsed.pulls.get(123), {
    id: 123,
    headRef: 'refs/pull/123/head',
    headSha: sha1,
    mergeRef: 'refs/pull/123/MERGE',
    mergeSha: sha2,
  })
})

test('parsePrReviewResponse extracts summary, verdict, structured JSON, and strips comments cleanly', () => {
  const text = [
    '<!-- REVIEW_SUMMARY: 发现 1 个 P0 幂等缺陷 -->',
    '<!-- HAS_ISSUES: true -->',
    '<!-- REVIEW_JSON: {"findings":[{"title":"重复扣款","location":"loan-core/pay.txt#pay:L1","severity":"P0","category":"可靠性","trigger":"重试","mechanism":"无幂等","impact":"双扣"}],"open_questions":[]} -->',
    '## 评审正文',
    '',
    '详情内容。',
  ].join('\n')
  const parsed = parsePrReviewResponse(text)
  assert.equal(parsed.summary, '发现 1 个 P0 幂等缺陷')
  assert.equal(parsed.hasIssues, true)
  assert.equal(parsed.findings.length, 1)
  assert.equal(parsed.findings[0].severity, 'P0')
  assert.match(parsed.markdown, /^## 评审正文/)
})

test('multi-repo PR watcher establishes baseline, groups same-story PRs, separates unrelated stories, ignores MERGE-only churn, retries 503, and handles conflict fallback', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'wf-pr-watcher-test-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const workspace = join(dir, 'MASTER')
  mkdirSync(workspace)

  const loan = createRepoPair(dir, workspace, 'loan-core')
  const pay = createRepoPair(dir, workspace, 'payment-gw')

  // Historical PR #10 before enabling watcher (must be baselined, never reviewed).
  git(loan.upstream, 'checkout', '-b', 'DEV-OLD', 'SITA')
  commitAs(loan.upstream, 'OldDev', 'old@example.test', 'old change', { 'old.txt': 'old\n' })
  git(loan.upstream, 'push', 'origin', 'DEV-OLD')
  loan.createPrRef(10, 'DEV-OLD', 'SITA')

  const bridgePath = join(dir, 'bridge.json')
  writeJson(bridgePath, { internal_token: 'synthetic-internal-token', environments: { MASTER: { path: workspace } } })
  const configPath = join(dir, 'automation.json')
  writeJson(configPath, {
    bridge_config_path: bridgePath,
    state_dir: './state',
    dsh_bridge_url: 'http://dsh.example.test',
    workfollow_api_url: 'http://workfollow.example.test',
    git: { auth_mode: 'credential_manager' },
    auto_discover: { enabled: true, review_envs: ['MASTER'] },
    pr_review: { enabled: true, interval_minutes: 10, max_units_per_tick: 5, notify_policy: 'issues_only' },
  })
  const config = loadConfig(configPath)

  const calls = { prompts: [], publications: [] }
  let publishStatus = 200
  let nextResponse = () => ''

  t.mock.method(globalThis, 'fetch', async (url, options) => {
    const request = JSON.parse(options.body)
    if (url === 'http://workfollow.example.test/api/dsh/reports/publish') {
      calls.publications.push(request)
      if (publishStatus !== 200) return Response.json({}, { status: publishStatus })
      return Response.json({
        ok: true,
        idempotency_key: request.idempotency_key,
        published: [{ team_id: 'team-a', note_id: 'note-1', notified: request.notify_members }],
      })
    }
    const { method, rpcId } = request
    const args = request.payload.args.request
    if (method === 'session/prompt') calls.prompts.push(args.content[0].text)
    const data = {
      'session/modelCatalog': {
        default: { provider: 'fixture', model: 'reviewer' },
        routableProviders: ['fixture'],
        groups: [{ id: 'fixture', models: [{ id: 'reviewer' }] }],
      },
      'session/create': { sessionId: 'pr-session' },
      'skills/list': { skills: [{ name: 'knowledge-code-review', modelInvocable: true }] },
      'session/selectModel': {},
      'session/prompt': { accepted: true },
      'session/page': method === 'session/page' ? {
        records: [
          { event: { type: 'assistant/message', data: { turn: 1, message: { content: [{ type: 'text', text: nextResponse() }] } } } },
          { event: { type: 'turn/end', data: { turn: 1, reason: { kind: 'completed' } } } },
        ],
      } : null,
      'session/cancel': { accepted: true },
    }
    return Response.json({ type: 'server-response', rpcId, result: { ok: true, value: data[method] } })
  })

  // 1. First tick establishes baseline without calling DSH or publishing.
  const tick1 = await runPrWatchTick(config, { log: () => {} })
  assert.equal(tick1.reviewed, 0)
  assert.equal(calls.prompts.length, 0)
  assert.equal(calls.publications.length, 0)
  assert.equal(readJson(prStatePath(config))['MASTER-loan-core'].high_water_id, 10)

  // 2. Open DEV-2026018 across TWO repos (PR #11 in loan-core, PR #12 in payment-gw)
  //    AND open unrelated DEV-2026021 in loan-core (PR #13).
  git(loan.upstream, 'checkout', '-b', 'DEV-2026018', 'SITA')
  commitAs(loan.upstream, 'Alice', 'alice@example.test', 'repay idempotency', { 'repay.txt': 'settle()\n' })
  git(loan.upstream, 'push', 'origin', 'DEV-2026018')
  loan.createPrRef(11, 'DEV-2026018', 'SITA')

  git(pay.upstream, 'checkout', '-b', 'DEV-2026018', 'SITA')
  commitAs(pay.upstream, 'Bob', 'bob@example.test', 'callback contract', { 'callback.txt': 'notify()\n' })
  git(pay.upstream, 'push', 'origin', 'DEV-2026018')
  pay.createPrRef(12, 'DEV-2026018', 'SITA')

  git(loan.upstream, 'checkout', '-b', 'DEV-2026021', 'SITA')
  commitAs(loan.upstream, 'Carol', 'carol@example.test', 'clean feature', { 'rate.txt': 'rate()\n' })
  git(loan.upstream, 'push', 'origin', 'DEV-2026021')
  loan.createPrRef(13, 'DEV-2026021', 'SITA')

  const replies = [
    [
      '<!-- REVIEW_SUMMARY: DEV-2026018 跨服务评审发现 2 个问题 -->',
      '<!-- HAS_ISSUES: true -->',
      '<!-- REVIEW_JSON: {"findings":[{"title":"缺幂等","location":"loan-core/repay.txt#settle:L1","severity":"P0","category":"可靠性","trigger":"重试","mechanism":"无幂等","impact":"双扣"},{"title":"回调字段不匹配","location":"payment-gw/callback.txt#notify:L1","severity":"P1","category":"契约","trigger":"回调","mechanism":"字段名错误","impact":"状态不同步"}],"open_questions":[]} -->',
      '## DEV-2026018 联合评审报告',
    ].join('\n'),
    [
      '<!-- REVIEW_SUMMARY: DEV-2026021 未发现问题 -->',
      '<!-- HAS_ISSUES: false -->',
      '<!-- REVIEW_JSON: {"findings":[],"open_questions":[]} -->',
      '## DEV-2026021 评审报告',
    ].join('\n'),
  ]
  let replyIdx = 0
  nextResponse = () => replies[replyIdx++]

  const logs = []
  const tick2 = await runPrWatchTick(config, { log: (m) => logs.push(m) })
  assert.equal(tick2.reviewed, 2, logs.join('\n'))
  assert.equal(calls.prompts.length, 2)
  assert.match(calls.prompts[0], /跨服务接口契约/)
  assert.match(calls.prompts[0], /loan-core/)
  assert.match(calls.prompts[0], /payment-gw/)
  assert.doesNotMatch(calls.prompts[0], /DEV-2026021/)
  assert.match(calls.prompts[1], /DEV-2026021/)

  const pub18 = calls.publications[0]
  assert.equal(pub18.branch, 'PR#11,12→SITA')
  assert.equal(pub18.notify_members, true)
  assert.equal(pub18.story_reviews.length, 1)
  assert.equal(pub18.story_reviews[0].story_id, 'DEV-2026018')
  assert.deepEqual(pub18.story_reviews[0].authors, ['Alice', 'Bob'])
  assert.deepEqual(
    pub18.story_reviews[0].findings.map((f) => [f.title, f.author_name, f.source_branch]),
    [
      ['缺幂等', 'Alice', 'DEV-2026018'],
      ['回调字段不匹配', 'Bob', 'DEV-2026018'],
    ],
  )

  const pub21 = calls.publications[1]
  assert.equal(pub21.branch, 'PR#13→SITA')
  assert.equal(pub21.notify_members, false)
  assert.equal(pub21.story_reviews[0].story_id, 'DEV-2026021')
  assert.deepEqual(pub21.story_reviews[0].findings, [])

  // 3. Target branch SITA advances and server recalculates MERGE for PR #11 (head unchanged!) -> must NOT re-trigger.
  git(loan.upstream, 'checkout', 'SITA')
  commitAs(loan.upstream, 'Other', 'other@example.test', 'unrelated sita commit', { 'other.txt': 'x\n' })
  git(loan.upstream, 'push', 'origin', 'SITA')
  loan.createPrRef(11, 'DEV-2026018', 'SITA')

  const tick3 = await runPrWatchTick(config, { log: () => {} })
  assert.equal(tick3.reviewed, 0)
  assert.equal(calls.prompts.length, 2)

  // 4. Alice pushes fix commit to DEV-2026018 (updating PR #11 head), WorkFollow returns 503 -> retry succeeds WITHOUT second model call.
  git(loan.upstream, 'checkout', 'DEV-2026018')
  commitAs(loan.upstream, 'Alice', 'alice@example.test', 'fix idempotency', { 'repay.txt': 'settleWithIdemp()\n' })
  git(loan.upstream, 'push', 'origin', 'DEV-2026018')
  loan.createPrRef(11, 'DEV-2026018', 'SITA')

  publishStatus = 503
  nextResponse = () => [
    '<!-- REVIEW_SUMMARY: DEV-2026018 修复后复查通过 -->',
    '<!-- HAS_ISSUES: false -->',
    '## 复查通过',
  ].join('\n')
  const tick4 = await runPrWatchTick(config, { log: () => {} })
  assert.equal(tick4.failed, true)
  assert.equal(calls.prompts.length, 3)

  publishStatus = 200
  const tick5 = await runPrWatchTick(config, { log: () => {} })
  assert.equal(tick5.retried, 1)
  assert.equal(tick5.reviewed, 0)
  assert.equal(calls.prompts.length, 3)
  assert.equal(calls.publications.at(-1).story_reviews[0].story_id, 'DEV-2026018')
  assert.deepEqual(calls.publications.at(-1).story_reviews[0].findings, [])

  // 5. Conflict PR #14 (only head ref, NO MERGE ref) falls back cleanly to merge-base.
  git(loan.upstream, 'checkout', '-b', 'DEV-2026099', 'master')
  commitAs(loan.upstream, 'Dave', 'dave@example.test', 'conflict pr', { 'conflict.txt': 'c()\n' })
  git(loan.upstream, 'push', 'origin', 'DEV-2026099')
  loan.createPrRef(14, 'DEV-2026099', 'SITA', { includeMerge: false })

  nextResponse = () => [
    '<!-- REVIEW_SUMMARY: 冲突 PR 正常 -->',
    '<!-- HAS_ISSUES: false -->',
    '## 冲突 PR 审查',
  ].join('\n')
  const tick6 = await runPrWatchTick(config, { log: () => {} })
  assert.equal(tick6.reviewed, 1)
  assert.match(calls.prompts.at(-1), /存在冲突/)
  assert.equal(calls.publications.at(-1).story_reviews[0].story_id, 'DEV-2026099')
})

test('reviewWithDsh tolerates transient session/page errors and cancels session after 3 consecutive poll failures', async (t) => {
  const { reviewWithDsh } = await import('../dsh-client.mjs')
  const dir = mkdtempSync(join(tmpdir(), 'wf-dsh-poll-test-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const repoDir = join(dir, 'repo')
  mkdirSync(repoDir)
  const bridgePath = join(dir, 'bridge.json')
  writeJson(bridgePath, { internal_token: 'synthetic-internal-token', environments: { MASTER: { path: repoDir } } })
  const config = {
    bridgePath,
    dshUrl: 'http://dsh.example.test',
    review: { reviewerId: 'system-code-review', preferredModel: '', timeoutMs: 30_000 },
  }
  const target = { envCode: 'MASTER', path: repoDir }
  const creds = { bridge: readJson(bridgePath), internalToken: 'synthetic-internal-token' }

  // 1. Two transient session/page failures recover on the 3rd attempt.
  let pageCalls = 0
  let failAllPages = false
  let cancelled = 0
  t.mock.method(globalThis, 'fetch', async (_url, options) => {
    const { method, rpcId } = JSON.parse(options.body)
    if (method === 'session/cancel') {
      cancelled++
      return Response.json({ type: 'server-response', rpcId, result: { ok: true, value: { accepted: true } } })
    }
    if (method === 'session/page') {
      pageCalls++
      if (failAllPages || pageCalls <= 2) throw new Error('transient socket error')
      return Response.json({
        type: 'server-response',
        rpcId,
        result: {
          ok: true,
          value: {
            records: [
              { event: { type: 'assistant/message', data: { turn: 1, message: { content: [{ type: 'text', text: 'recovered ok' }] } } } },
              { event: { type: 'turn/end', data: { turn: 1, reason: { kind: 'completed' } } } },
            ],
          },
        },
      })
    }
    const responses = {
      'session/modelCatalog': { default: { provider: 'p', model: 'm' }, routableProviders: ['p'], groups: [{ id: 'p', models: [{ id: 'm' }] }] },
      'session/create': { sessionId: 'sess-1' },
      'skills/list': { skills: [{ name: 'knowledge-code-review', modelInvocable: true }] },
      'session/selectModel': {},
      'session/prompt': { accepted: true },
    }
    return Response.json({ type: 'server-response', rpcId, result: { ok: true, value: responses[method] } })
  })

  const text = await reviewWithDsh(config, target, 'prompt', creds, 5)
  assert.equal(text, 'recovered ok')
  assert.equal(pageCalls, 3)
  assert.equal(cancelled, 0)

  // 2. Three consecutive failures abort and call session/cancel to release the concurrency slot.
  failAllPages = true
  pageCalls = 0
  await assert.rejects(() => reviewWithDsh(config, target, 'prompt', creds, 5), /无法连接 DSH session\/page/)
  assert.equal(pageCalls, 3)
  assert.equal(cancelled, 1)
})

test('reviewWithDsh falls back from workfollow-code-review to standard when preset is invalid or missing the review skill', async (t) => {
  const { reviewWithDsh } = await import('../dsh-client.mjs')
  const dir = mkdtempSync(join(tmpdir(), 'wf-dsh-fallback-test-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const repoDir = join(dir, 'repo')
  mkdirSync(repoDir)
  const bridgePath = join(dir, 'bridge.json')
  writeJson(bridgePath, { internal_token: 'synthetic-internal-token', environments: { MASTER: { path: repoDir } } })
  const config = {
    bridgePath,
    dshUrl: 'http://dsh.example.test',
    review: { reviewerId: 'system-code-review', preferredModel: '', timeoutMs: 30_000 },
  }
  const target = { envCode: 'MASTER', path: repoDir }
  const creds = { bridge: readJson(bridgePath), internalToken: 'synthetic-internal-token' }

  const createdPresets = []
  let mode = 'invalid-preset'
  t.mock.method(globalThis, 'fetch', async (_url, options) => {
    const { method, rpcId, payload } = JSON.parse(options.body)
    const req = payload?.args?.request
    if (method === 'session/create') {
      createdPresets.push(req.agentPreset)
      if (mode === 'invalid-preset' && req.agentPreset === 'workfollow-code-review') {
        return Response.json({
          type: 'server-response',
          rpcId,
          result: { ok: false, error: { code: 'agent-preset/invalid', message: 'missing required config' } },
        })
      }
      return Response.json({ type: 'server-response', rpcId, result: { ok: true, value: { sessionId: `sess-${req.agentPreset}` } } })
    }
    if (method === 'skills/list') {
      const okSkills = mode === 'missing-skill' && req.sessionId === 'sess-workfollow-code-review'
        ? []
        : [{ name: 'knowledge-code-review', modelInvocable: true }]
      return Response.json({ type: 'server-response', rpcId, result: { ok: true, value: { skills: okSkills } } })
    }
    const responses = {
      'session/modelCatalog': { default: { provider: 'p', model: 'm' }, routableProviders: ['p'], groups: [{ id: 'p', models: [{ id: 'm' }] }] },
      'session/selectModel': {},
      'session/prompt': { accepted: true },
      'session/page': {
        records: [
          { event: { type: 'assistant/message', data: { turn: 1, message: { content: [{ type: 'text', text: 'fallback ok' }] } } } },
          { event: { type: 'turn/end', data: { turn: 1, reason: { kind: 'completed' } } } },
        ],
      },
    }
    return Response.json({ type: 'server-response', rpcId, result: { ok: true, value: responses[method] } })
  })

  assert.equal(await reviewWithDsh(config, target, 'prompt', creds, 5), 'fallback ok')
  assert.deepEqual(createdPresets, ['workfollow-code-review', 'standard'])

  createdPresets.length = 0
  mode = 'missing-skill'
  assert.equal(await reviewWithDsh(config, target, 'prompt', creds, 5), 'fallback ok')
  assert.deepEqual(createdPresets, ['workfollow-code-review', 'standard'])
})

test('reviewWithDsh surfaces the real turn/end error reason when a model turn fails', async (t) => {
  const { reviewWithDsh } = await import('../dsh-client.mjs')
  const dir = mkdtempSync(join(tmpdir(), 'wf-dsh-turn-err-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const repoDir = join(dir, 'repo')
  mkdirSync(repoDir)
  const bridgePath = join(dir, 'bridge.json')
  writeJson(bridgePath, { internal_token: 'synthetic-internal-token', environments: { MASTER: { path: repoDir } } })
  const config = {
    bridgePath,
    dshUrl: 'http://dsh.example.test',
    review: { reviewerId: 'system-code-review', preferredModel: '', timeoutMs: 30_000 },
  }
  const target = { envCode: 'MASTER', path: repoDir }
  const creds = { bridge: readJson(bridgePath), internalToken: 'synthetic-internal-token' }

  t.mock.method(globalThis, 'fetch', async (_url, options) => {
    const { method, rpcId } = JSON.parse(options.body)
    const responses = {
      'session/modelCatalog': { default: { provider: 'p', model: 'm' }, routableProviders: ['p'], groups: [{ id: 'p', models: [{ id: 'm' }] }] },
      'session/create': { sessionId: 'sess-err' },
      'skills/list': { skills: [{ name: 'knowledge-code-review', modelInvocable: true }] },
      'session/selectModel': {},
      'session/prompt': { accepted: true },
      'session/cancel': { accepted: true },
      'session/page': {
        records: [
          {
            event: {
              type: 'turn/end',
              data: {
                turn: 1,
                reason: { kind: 'error', error: { message: '400: maximum context length is 128000 tokens' } },
              },
            },
          },
        ],
      },
    }
    return Response.json({ type: 'server-response', rpcId, result: { ok: true, value: responses[method] } })
  })

  await assert.rejects(
    () => reviewWithDsh(config, target, 'prompt', creds, 5),
    /DSH 评审没有正常完成（error：400: maximum context length is 128000 tokens）/,
  )
})

test('PR watcher detects companion DEV-* branch without PR and syncs untouched sibling repos to master', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'wf-pr-sibling-test-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const workspace = join(dir, 'MASTER')
  mkdirSync(workspace)

  const loan = createRepoPair(dir, workspace, 'loan-core')
  const pay = createRepoPair(dir, workspace, 'payment-gw')
  const acct = createRepoPair(dir, workspace, 'account-svc')

  const bridgePath = join(dir, 'bridge.json')
  writeJson(bridgePath, { internal_token: 'synthetic-internal-token', environments: { MASTER: { path: workspace } } })
  const configPath = join(dir, 'automation.json')
  writeJson(configPath, {
    bridge_config_path: bridgePath,
    state_dir: './state',
    dsh_bridge_url: 'http://dsh.example.test',
    workfollow_api_url: 'http://workfollow.example.test',
    git: { auth_mode: 'credential_manager' },
    auto_discover: { enabled: true, review_envs: ['MASTER'] },
    pr_review: { enabled: true, interval_minutes: 10, max_units_per_tick: 5, notify_policy: 'issues_only' },
  })
  const config = loadConfig(configPath)

  const prompts = []
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    const request = JSON.parse(options.body)
    if (url === 'http://workfollow.example.test/api/dsh/reports/publish') {
      return Response.json({
        ok: true,
        idempotency_key: request.idempotency_key,
        published: [{ team_id: 'team-a', note_id: 'note-1', notified: false }],
      })
    }
    const { method, rpcId } = request
    if (method === 'session/prompt') prompts.push(request.payload.args.request.content[0].text)
    const data = {
      'session/modelCatalog': { default: { provider: 'f', model: 'm' }, routableProviders: ['f'], groups: [{ id: 'f', models: [{ id: 'm' }] }] },
      'session/create': { sessionId: 'sib-session' },
      'skills/list': { skills: [{ name: 'knowledge-code-review', modelInvocable: true }] },
      'session/selectModel': {},
      'session/prompt': { accepted: true },
      'session/page': {
        records: [
          {
            event: {
              type: 'assistant/message',
              data: {
                turn: 1,
                message: { content: [{ type: 'text', text: '<!-- REVIEW_SUMMARY: 无问题 -->\n<!-- HAS_ISSUES: false -->\n<!-- REVIEW_JSON: {"findings":[],"open_questions":[]} -->\n## OK' }] },
              },
            },
          },
          { event: { type: 'turn/end', data: { turn: 1, reason: { kind: 'completed' } } } },
        ],
      },
      'session/cancel': { accepted: true },
    }
    return Response.json({ type: 'server-response', rpcId, result: { ok: true, value: data[method] } })
  })

  // Baseline tick
  await runPrWatchTick(config, { log: () => {} })

  // 1. loan-core opens PR #20 on DEV-2026099 -> SITA
  git(loan.upstream, 'checkout', '-b', 'DEV-2026099', 'SITA')
  commitAs(loan.upstream, 'Alice', 'alice@example.test', 'call pay', { 'loan.txt': 'callPay()\n' })
  git(loan.upstream, 'push', 'origin', 'DEV-2026099')
  loan.createPrRef(20, 'DEV-2026099', 'SITA')

  // 2. payment-gw has companion DEV-2026099 branch pushed (NO PR yet!)
  git(pay.upstream, 'checkout', '-b', 'DEV-2026099', 'SITA')
  const payCompanionSha = commitAs(pay.upstream, 'Bob', 'bob@example.test', 'companion pay handler', { 'pay.txt': 'handleNewField()\n' })
  git(pay.upstream, 'push', 'origin', 'DEV-2026099')

  // 3. account-svc has NO DEV-2026099 branch, only a newer commit on master
  git(acct.upstream, 'checkout', 'master')
  const acctMasterSha = commitAs(acct.upstream, 'Carol', 'carol@example.test', 'master guard', { 'acct.txt': 'guard()\n' })
  git(acct.upstream, 'push', 'origin', 'master')

  const tick = await runPrWatchTick(config, { log: () => {} })
  assert.equal(tick.reviewed, 1)
  assert.equal(prompts.length, 1)
  assert.match(prompts[0], /同系统其他关联应用/)
  assert.match(prompts[0], /payment-gw：存在同故事配套分支 DEV-2026099.*repo="payment-gw", ref="DEV-2026099"/)
  assert.match(prompts[0], /account-svc：无同故事开发分支（默认读取 master，核对上下游请传 repo="account-svc", ref="master"）/)

  // Verify both sibling mirrors were actually synced to the exact expected commits!
  assert.equal(git(pay.mirror, 'rev-parse', 'refs/remotes/origin/DEV-2026099'), payCompanionSha)
  assert.equal(git(acct.mirror, 'rev-parse', 'refs/remotes/origin/master'), acctMasterSha)
})

test('wf_git_read and wf_git_tree fall back to master for sibling repos without the bound dev branch', async (t) => {
  const { createGitBranchService, GIT_USE_BRANCH } = await import('../../workfollow-git-branch.mjs')
  const dir = mkdtempSync(join(tmpdir(), 'wf-git-fallback-test-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const workspace = join(dir, 'MASTER')
  mkdirSync(workspace)

  const loan = createRepoPair(dir, workspace, 'loan-core')
  const acct = createRepoPair(dir, workspace, 'account-svc')

  git(loan.upstream, 'checkout', '-b', 'DEV-888', 'master')
  commitAs(loan.upstream, 'Alice', 'alice@example.test', 'loan dev', { 'loan.txt': 'dev-code\n' })
  git(loan.upstream, 'push', 'origin', 'DEV-888')

  git(acct.upstream, 'checkout', 'master')
  commitAs(acct.upstream, 'Carol', 'carol@example.test', 'acct master', { 'acct.txt': 'master-guard\n' })
  git(acct.upstream, 'push', 'origin', 'master')

  const bridgePath = join(dir, 'bridge.json')
  writeJson(bridgePath, { environments: { MASTER: { path: workspace } } })
  const service = createGitBranchService({ configPath: bridgePath })
  const scope = { sessionId: 'sess-cross-app', root: workspace }

  const bound = await service[GIT_USE_BRANCH](scope, { branch: 'DEV-888', refresh: true })
  assert.equal(bound.bound, true)
  assert.deepEqual(bound.matchedRepos, ['loan-core'])
  assert.deepEqual(bound.fallbackRepos, ['account-svc'])

  const readLoan = await service.wf_git_read(scope, { repo: 'loan-core', file_path: 'loan.txt' })
  assert.equal(readLoan.ref, 'origin/DEV-888')
  assert.match(readLoan.text, /dev-code/)

  const readAcct = await service.wf_git_read(scope, { repo: 'account-svc', file_path: 'acct.txt' })
  assert.equal(readAcct.ref, 'origin/master')
  assert.equal(readAcct.fallback, true)
  assert.match(readAcct.text, /master-guard/)

  const treeAcct = await service.wf_git_tree(scope, { repo: 'account-svc' })
  assert.equal(treeAcct.ref, 'origin/master')
  assert.equal(treeAcct.fallback, true)
  assert.ok(treeAcct.entries.some((e) => e.path === 'acct.txt'))
})

test('readSnippet resolves exact commit or branch snapshot without switching working tree and blocks private paths', async (t) => {
  const { createGitBranchService } = await import('../../workfollow-git-branch.mjs')
  const dir = mkdtempSync(join(tmpdir(), 'wf-snippet-test-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const workspace = join(dir, 'MASTER')
  mkdirSync(workspace)

  const loan = createRepoPair(dir, workspace, 'loan-core')
  createRepoPair(dir, workspace, 'payment-gw')
  git(loan.upstream, 'checkout', '-b', 'DEV-777', 'master')
  mkdirSync(join(loan.upstream, 'src', 'main'), { recursive: true })
  const devSha = commitAs(loan.upstream, 'Alice', 'alice@example.test', 'add repay', {
    'Repay.java': 'line1\nline2\nsettle();\nline4\nline5\n',
    'src/main/PaySvc.java': 'a\nb\ncharge();\nd\n',
  })
  git(loan.upstream, 'push', 'origin', 'DEV-777')
  // Fetch DEV-777 into local mirror without checking it out (working tree stays on master!)
  git(loan.mirror, 'fetch', 'origin', 'DEV-777')

  const bridgePath = join(dir, 'bridge.json')
  writeJson(bridgePath, { environments: { MASTER: { path: workspace } } })
  const service = createGitBranchService({ configPath: bridgePath })

  const byCommit = await service.readSnippet(workspace, {
    location: 'loan-core/Repay.java#settle:L3',
    head_commits: [`MASTER-loan-core:${devSha.slice(0, 8)}`],
    refs: ['DEV-777', 'PR#11→SITA'],
    context: 1,
  })
  assert.equal(byCommit.repo, 'loan-core')
  assert.equal(byCommit.path, 'Repay.java')
  assert.equal(byCommit.highlight_start, 3)
  assert.equal(byCommit.highlight_end, 3)
  assert.deepEqual(byCommit.lines, [
    { num: 2, text: 'line2' },
    { num: 3, text: 'settle();' },
    { num: 4, text: 'line4' },
  ])

  const byRef = await service.readSnippet(workspace, {
    location: 'loan-core/Repay.java#settle:L3',
    head_commits: [],
    refs: ['DEV-777'],
    context: 1,
  })
  assert.equal(byRef.ref, 'origin/DEV-777')
  assert.equal(byRef.lines[1].text, 'settle();')

  // Multi-repo workspace where AI omitted the repo folder prefix (e.g. src/main/PaySvc.java)
  const noPrefix = await service.readSnippet(workspace, {
    location: 'src/main/PaySvc.java#charge:L3',
    head_commits: [`MASTER-loan-core:${devSha.slice(0, 8)}`],
    refs: ['DEV-777'],
    context: 1,
  })
  assert.equal(noPrefix.repo, 'loan-core')
  assert.equal(noPrefix.path, 'src/main/PaySvc.java')
  assert.equal(noPrefix.lines[1].text, 'charge();')

  // Multi-repo workspace where AI wrote bare filename or target.id prefix (MASTER-loan-core/...)
  const bareFile = await service.readSnippet(workspace, {
    location: 'PaySvc.java:3',
    head_commits: [`MASTER-loan-core:${devSha.slice(0, 8)}`],
    refs: ['DEV-777'],
    context: 1,
  })
  assert.equal(bareFile.repo, 'loan-core')
  assert.equal(bareFile.path, 'src/main/PaySvc.java')

  const targetIdPrefix = await service.readSnippet(workspace, {
    location: 'MASTER-loan-core/src/main/PaySvc.java:L3',
    head_commits: [],
    refs: ['DEV-777'],
    context: 1,
  })
  assert.equal(targetIdPrefix.repo, 'loan-core')
  assert.equal(targetIdPrefix.path, 'src/main/PaySvc.java')

  await assert.rejects(
    () => service.readSnippet(workspace, { location: 'loan-core/.env:L1', refs: ['DEV-777'] }),
    /不允许查询/,
  )
})

test('buildPrReviewPrompt delegates risk tiering to LLM, injects noise redline, and parsePrReviewResponse extracts risk_tier', async () => {
  const { buildPrReviewPrompt, parsePrReviewResponse } = await import('../pr-watcher.mjs')
  const item = {
    target: { id: 'web-portal' },
    pr: { id: 101 },
    relativePath: 'web-portal',
    sourceBranch: 'DEV-3001',
    targetBranch: 'SITA',
    commitCount: 1,
    authors: [{ name: 'Alice' }],
    changedFiles: ['web-portal/src/views/Home.vue'],
    material: {
      commits: { text: 'chore: update ui copy' },
      stats: { text: '' },
      files: { text: 'M\tweb-portal/src/views/Home.vue' },
      diff: { text: '+<span>欢迎使用</span>\n-<span>你好</span>\n', truncated: false },
    },
  }

  const prompt = buildPrReviewPrompt(
    'MASTER',
    { storyId: 'DEV-3001' },
    [item],
    20,
    [{ id: 'loan-core', repo: 'loan-core', mode: 'default_master', ref: 'master' }],
    {
      noisyCategories: [{ category: '隐性规格', decided: 8, false_positive: 3, fp_rate: 0.375 }],
    },
  )
  assert.match(prompt, /先自主判定风险档位/)
  assert.match(prompt, /轻量快审（LIGHT）/)
  assert.match(prompt, /高危深审（HIGH）/)
  assert.match(prompt, /同系统其他关联应用（仅当判定为 HIGH/)
  assert.match(prompt, /高频误报类别降级红线/)
  assert.match(prompt, /隐性规格（近期误报率 38%，已裁决 8 条）/)

  const parsedLight = parsePrReviewResponse([
    '<!-- REVIEW_SUMMARY: 轻量快审通过，无缺陷 -->',
    '<!-- HAS_ISSUES: false -->',
    '<!-- REVIEW_JSON: {"risk_tier":"LIGHT","risk_reason":"仅调整首页提示文案","findings":[],"open_questions":[]} -->',
    '## 结论\n\n未发现问题。',
  ].join('\n'))
  assert.equal(parsedLight.riskTier, 'LIGHT')
  assert.equal(parsedLight.riskReason, '仅调整首页提示文案')

  const parsedHigh = parsePrReviewResponse([
    '<!-- REVIEW_SUMMARY: 高危深审通过 -->',
    '<!-- HAS_ISSUES: false -->',
    '<!-- REVIEW_JSON: {"risk_tier":"high","risk_reason":"涉及还款状态机流转","findings":[],"open_questions":[]} -->',
    '## 结论\n\n核对通过。',
  ].join('\n'))
  assert.equal(parsedHigh.riskTier, 'HIGH')
  assert.equal(parsedHigh.riskReason, '涉及还款状态机流转')
})

test('resolveBranchDbEnvironment enforces DEV->UAT, SIT*->SIT*, UAT->UAT mapping and respects workspace whitelist', async () => {
  const { resolveBranchDbEnvironment, buildDbVerificationHint } = await import('../pr-watcher.mjs')

  assert.equal(resolveBranchDbEnvironment('DEV-2026018').dbEnv, 'uat')
  assert.equal(resolveBranchDbEnvironment('dev_hotfix', { fallbackBranch: 'SITA' }).dbEnv, 'uat')
  assert.equal(resolveBranchDbEnvironment('SITA').dbEnv, 'sita')
  assert.equal(resolveBranchDbEnvironment('release/SITB').dbEnv, 'sitb')
  assert.equal(resolveBranchDbEnvironment('SIT').dbEnv, 'sit')
  assert.equal(resolveBranchDbEnvironment('UAT').dbEnv, 'uat')
  assert.equal(resolveBranchDbEnvironment('', { fallbackBranch: 'SITB' }).dbEnv, 'sitb')
  assert.equal(resolveBranchDbEnvironment('master').dbEnv, 'uat')

  // Matches configured environment casing and blocks unauthorized environments
  const matched = resolveBranchDbEnvironment('DEV-1001', { allowedEnvs: ['SITA', 'UAT'] })
  assert.equal(matched.authorized, true)
  assert.equal(matched.dbEnv, 'UAT')

  const denied = resolveBranchDbEnvironment('SITC', { allowedEnvs: ['SITA', 'UAT'] })
  assert.equal(denied.authorized, false)
  assert.equal(denied.dbEnv, 'sitc')
  assert.match(buildDbVerificationHint('SITC', { allowedEnvs: ['SITA', 'UAT'] }), /请勿跨环境查库/)
  assert.match(buildDbVerificationHint('DEV-1001', { allowedEnvs: ['UAT'] }), /environment="UAT"/)
})
