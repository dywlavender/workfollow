import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { delimiter, join } from 'node:path'
import test from 'node:test'
import { loadConfig, pathComparisonKey, readJson, writeJson } from '../config.mjs'
import { loadBridge, reviewWithDsh } from '../dsh-client.mjs'
import { withGitCredentials, withGitCredentialsAsync } from '../git-auth-helper.mjs'
import { nightlyReview } from '../nightly-review.mjs'
import { publishPatrolReport, syncAndDiff } from '../patrol.mjs'
import { syncRepos, withSyncLock } from '../sync-repos.mjs'
import { authorizePatrolTool } from '../../workfollow-patrol-tools.mjs'
import { createGitBranchService } from '../../workfollow-git-branch.mjs'
import { scopeKey } from '../report-delivery.mjs'

function git(cwd, ...args) {
  return execFileSync('git', args, { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim()
}

function fixture(t, { initialAgeHours = 48, diffLimit = 120_000, trunk = 'main' } = {}) {
  const directory = mkdtempSync(join(tmpdir(), 'workfollow-automation-test-'))
  t.after(() => rmSync(directory, { recursive: true, force: true }))
  const upstream = join(directory, 'upstream')
  const origin = join(directory, 'origin.git')
  const mirror = join(directory, 'mirror')
  mkdirSync(upstream)
  git(directory, 'init', '--bare', '--initial-branch=' + trunk, origin)
  git(upstream, 'init', '--initial-branch=' + trunk)
  git(upstream, 'config', 'user.name', 'Synthetic review')
  git(upstream, 'config', 'user.email', 'review@example.test')
  git(upstream, 'remote', 'add', 'origin', origin)
  function update(content, extra = {}, ageHours = 0) {
    writeFileSync(join(upstream, 'project.txt'), content)
    for (const [key, value] of Object.entries(extra)) writeFileSync(join(upstream, key), value)
    git(upstream, 'add', '.')
    const date = new Date(Date.now() - ageHours * 3_600_000).toISOString()
    execFileSync('git', ['commit', '-m', 'Synthetic change'], {
      cwd: upstream, stdio: 'ignore', env: { ...process.env, GIT_AUTHOR_DATE: date, GIT_COMMITTER_DATE: date },
    })
    git(upstream, 'push', 'origin', trunk)
    return git(upstream, 'rev-parse', 'HEAD')
  }
  const initial = update('original line\n', {}, initialAgeHours)
  git(directory, 'clone', origin, mirror)
  const bridgePath = join(directory, 'bridge.json')
  writeJson(bridgePath, { internal_token: 'synthetic-internal-token', environments: { SITA: { path: mirror } } })
  const settingsPath = join(directory, 'automation.json')
  writeJson(settingsPath, {
    bridge_config_path: bridgePath,
    state_dir: './state',
    dsh_bridge_url: 'http://dsh.example.test',
    workfollow_api_url: 'http://workfollow.example.test',
    git: { auth_mode: 'credential_manager' },
    sync_targets: [{ id: 'SITA', path: mirror, env_code: 'SITA', branch: trunk, review_enabled: true }],
    review: { ignore_globs: ['*.lock'], max_diff_bytes: diffLimit },
  })
  const config = loadConfig(settingsPath)
  const target = config.targets[0]
  const review = (options = {}) => nightlyReview(config, { log: () => {}, ...options })
  const cursor = () => readJson(join(config.stateDir, 'review-state.json'), {}).SITA?.last_reviewed_commit
  return { config, target, mirror, directory, update, initial, review, cursor }
}

function mockServices(t, { env = 'SITA', verdict = '' } = {}) {
  const calls = { methods: [], prompts: [], publications: [], origins: [] }
  let publication = 200
  let hold = false
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(options.headers['x-wf-internal-token'], 'synthetic-internal-token')
    assert.equal(options.redirect, 'error')
    const request = JSON.parse(options.body)
    if (url === 'http://workfollow.example.test/api/dsh/reports/publish') {
      calls.origins.push(options.headers['x-wf-report-origin'])
      calls.publications.push(request)
      if (publication !== 200) return Response.json({}, { status: publication })
      return Response.json({
        ok: true, idempotency_key: request.idempotency_key,
        published: hold ? [] : [{
          team_id: 'synthetic-team', note_id: 'synthetic-note', notified: request.notify_members !== false,
          in_app_count: request.notify_members === false ? 0 : 2,
          external_count: request.notify_members === false ? 0 : 2,
        }],
        ...(hold ? { skipped_reason: 'no_target_teams' } : {}),
      })
    }
    const { method, rpcId } = request
    assert.equal(url, 'http://dsh.example.test/api/' + method)
    assert.equal(request.type, 'client-request')
    assert.equal(options.headers['x-wf-user-id'], 'system-code-review')
    assert.equal(options.headers['x-wf-allowed-envs'], env)
    assert.equal(options.headers['x-wf-user-role'], 'USER')
    assert.equal(options.headers['x-wf-automation'], 'code-review')
    calls.methods.push(method)
    const args = request.payload.args.request
    const data = {
      'session/modelCatalog': {
        default: { provider: 'fixture', model: 'reviewer' },
        routableProviders: ['fixture'],
        groups: [{ id: 'fixture', models: [{ id: 'reviewer' }] }],
      },
      'session/create': { sessionId: 'session-fixture' },
      'skills/list': { skills: [{ name: 'knowledge-code-review', modelInvocable: true }] },
      'session/selectModel': {},
      'session/prompt': { accepted: true },
      'session/page': { records: [
        { event: { type: 'assistant/message', data: { turn: 1, message: { content: [
          { type: 'text', text: '<!-- REVIEW_SUMMARY: 合成评审摘要 -->\n' + verdict + '## 合成评审报告\n\n正文。' },
        ] } } } },
        { event: { type: 'turn/end', data: { turn: 1, reason: { kind: 'completed' } } } },
      ] },
      'session/cancel': { accepted: true },
    }
    if (method === 'session/prompt') {
      calls.prompts.push(args.content[0].text)
      assert.equal(args.sessionId, 'session-fixture')
    }
    if (method === 'session/create') assert.equal(args.agentPreset, 'workfollow-code-review')
    if (method === 'session/page') assert.deepEqual(args.address, { kind: 'session', sessionId: 'session-fixture' })
    return Response.json({ type: 'server-response', rpcId, result: { ok: true, value: data[method] } })
  })
  return {
    ...calls,
    set status(value) { publication = value },
    set noTeams(value) { hold = value },
  }
}

test('hourly sync and nightly review share an incremental cursor', async (t) => {
  const { config, target, mirror, review, cursor, update, initial } = fixture(t)
  writeJson(config.bridgePath, { ...readJson(config.bridgePath), public_url: 'https://members.test:8443/dsh/' })
  const service = mockServices(t)
  assert.equal((await review({ dryRun: true })).results[0].status, 'skipped')
  assert.equal(existsSync(config.stateDir), false)
  assert.equal((await review()).results[0].status, 'skipped')
  assert.equal(cursor(), initial)
  assert.equal(service.methods.length, 0)
  assert.equal(service.publications.length, 0)

  const next = update('new line\n', { 'sample.lock': 'IGNORE-LOCK', '.env': 'IGNORE-SECRET' })
  const sync = syncRepos(config, [target], { log: () => {} })
  assert.equal(sync.get('SITA').changed, true)
  assert.equal(sync.get('SITA').prev_commit, initial)
  assert.equal(readJson(join(config.stateDir, 'sync-status.json')).SITA.head_commit, next)
  assert.equal(git(mirror, 'rev-parse', 'HEAD'), next)
  assert.equal((await review()).results[0].status, 'published')
  const prompt = service.prompts[0]
  assert.match(prompt, /-original line/)
  assert.match(prompt, /\+new line/)
  assert.doesNotMatch(prompt, /sample\.lock|IGNORE-LOCK|IGNORE-SECRET/)
  assert.equal(service.origins[0], 'https://members.test:8443')
  assert.equal(service.publications[0].summary, '合成评审摘要')
  assert.match(service.publications[0].markdown, /合成评审报告/)
  assert.equal(cursor(), next)
  assert.equal((await review()).results[0].status, 'skipped')
  assert.equal(service.prompts.length, 1)
  assert.equal(service.publications.length, 1)
})

test('failed and unassigned reports retry without another model call', async (t) => {
  const { config, review, cursor, update, initial } = fixture(t)
  const service = mockServices(t)
  await review()
  const next = update('changed before publication\n')
  service.status = 503
  assert.equal((await review()).failed, true)
  assert.equal(cursor(), initial)
  assert.equal(service.prompts.length, 1)
  const pending = join(config.stateDir, 'pending', 'SITA.json')
  assert.equal(existsSync(pending), true)

  service.status = 200
  service.noTeams = true
  assert.equal((await review()).results[0].status, 'pending')
  assert.equal(cursor(), initial)
  service.noTeams = false
  assert.equal((await review()).failed, false)
  assert.equal(service.publications.length, 3)
  assert.equal(new Set(service.publications.map((item) => item.idempotency_key)).size, 1)
  assert.equal(service.prompts.length, 1)
  assert.equal(cursor(), next)
  assert.equal(existsSync(pending), false)
})

test('first commit is reviewed and an oversized diff is bounded', async (t) => {
  const { config, review, update, cursor } = fixture(t, { initialAgeHours: 0, diffLimit: 400 })
  const service = mockServices(t)
  const next = update('changed\n'.repeat(500))
  assert.equal((await review()).results[0].status, 'published')
  assert.equal(cursor(), next)
  assert.match(service.prompts[0], /达到大小上限/)
  assert(service.prompts[0].length < 2000)
  assert.equal(service.publications[0].base_commit, '')
  assert.equal(readdirSync(join(config.stateDir, 'reports')).length, 1)
})

test('Windows path comparison ignores drive and directory casing and separators', () => {
  assert.equal(pathComparisonKey('d:/repos/SITA', 'win32'), pathComparisonKey('D:\\Repos\\sita', 'win32'))
  assert.notEqual(pathComparisonKey('D:/repos/SITA', 'win32'), pathComparisonKey('D:/repos/SITA/docs', 'win32'))
  assert.notEqual(pathComparisonKey('/repos/SITA', 'darwin'), pathComparisonKey('/repos/sita', 'darwin'))
})

test('sync leaves a dirty mirror intact', (t) => {
  const { config, mirror, target, initial, update } = fixture(t)
  update('remote change\n')
  const file = join(mirror, 'project.txt')
  writeFileSync(file, 'local edit\n')
  target.hardReset = true
  const results = syncRepos(config, [target], { log: () => {} })
  assert.equal(results.get('SITA').status, 'failed')
  assert.equal(git(mirror, 'rev-parse', 'HEAD'), initial)
  assert.equal(readFileSync(file, 'utf8'), 'local edit\n')
})

test('scheduled jobs wait for the lock and fail only after the wait expires', async (t) => {
  const { config } = fixture(t)
  const lockDirectory = join(config.stateDir, 'sync.lock')
  let waiting
  let secondJobRan = false
  await withSyncLock(config, async () => {
    waiting = withSyncLock(config, () => { secondJobRan = true }, { waitMs: 2000, retryMs: 5 })
    await assert.rejects(
      withSyncLock(config, () => assert.fail('lock was held'), { waitMs: 20, retryMs: 5 }),
      /等待同步锁超时/,
    )
    assert.equal(secondJobRan, false)
    assert.equal(readdirSync(lockDirectory).length, 1)
  })
  await waiting
  assert.equal(secondJobRan, true)
  assert.deepEqual(readdirSync(lockDirectory), [])
})

function askpass(env, ...parts) {
  const options = { env: { ...process.env, ...env }, encoding: 'utf8', windowsHide: true }
  if (process.platform === 'win32') {
    const quoted = parts.map((part) => '"' + part + '"').join(' ')
    const command = '""' + env.GIT_ASKPASS + '" ' + quoted + '"'
    return spawnSync(process.env.ComSpec ?? 'cmd.exe', ['/d', '/s', '/c', command], {
      ...options,
      windowsVerbatimArguments: true,
    })
  }
  return spawnSync(env.GIT_ASKPASS, parts, options)
}

test('askpass passes the password only to the caller and removes its wrapper', (t) => {
  const { config, directory, mirror } = fixture(t)
  const secretFile = join(directory, 'credentials.json')
  const password = 'synthetic-secret-do-not-log'
  writeJson(secretFile, { 'git.example.test': { username: 'fixture-user', password } })
  let wrapper
  withGitCredentials({ ...config.git, authMode: 'askpass_file', credentialsFile: secretFile }, (_, env) => {
    wrapper = env.GIT_ASKPASS
    assert.doesNotMatch(readFileSync(wrapper, 'utf8'), /synthetic-secret-do-not-log/)
    const username = askpass(env, 'Username', 'for', "'https://git.example.test':")
    const answer = askpass(env, "Password for 'https://fixture-user@git.example.test':")
    assert.equal(username.status, 0)
    assert.equal(username.stdout.trim(), 'fixture-user')
    assert.equal(answer.status, 0)
    assert.equal(answer.stdout.trim(), password)
  })
  assert.equal(existsSync(wrapper), false)
  assert(!readFileSync(join(mirror, '.git', 'config'), 'utf8').includes(password))
  assert(!existsSync(config.stateDir))
})

test('HTTP file credentials require explicit opt-in from remote validation through askpass', (t) => {
  const { target, mirror, directory } = fixture(t)
  const secretFile = join(directory, 'credentials.json')
  const settingsPath = join(directory, 'automation.json')
  const settings = readJson(settingsPath)
  settings.git = { auth_mode: 'askpass_file', credentials_file: secretFile }
  writeJson(secretFile, { 'git.example.test': { username: 'fixture-user' } })
  writeJson(settingsPath, settings)
  git(mirror, 'remote', 'set-url', 'origin', 'http://git.example.test/workflow.git')

  const dryRun = (config) => syncRepos(config, [target], { dryRun: true, log() {} }).get('SITA')
  const httpPrompt = "Username for 'http://git.example.test':"
  const config = loadConfig(settingsPath)
  assert.match(dryRun(config).error, /git\.allow_insecure_http/)
  withGitCredentials(config.git, (_, env) => {
    const rejected = askpass(env, httpPrompt)
    assert.equal(rejected.status, 1)
    assert.equal(rejected.stdout, '')
  })

  settings.git.allow_insecure_http = true
  writeJson(settingsPath, settings)
  const optedIn = loadConfig(settingsPath)
  assert.equal(dryRun(optedIn).status, 'ok')
  withGitCredentials(optedIn.git, (_, env) => {
    const accepted = askpass(env, httpPrompt)
    assert.equal(accepted.status, 0)
    assert.equal(accepted.stdout.trim(), 'fixture-user')
  })
})

test('timeout asks DSH to cancel the active review', async (t) => {
  const { config, target } = fixture(t)
  const service = mockServices(t)
  const fetchFixture = globalThis.fetch
  t.mock.method(globalThis, 'fetch', (url, options) => {
    if (url.endsWith('/session/page')) {
      const { rpcId } = JSON.parse(options.body)
      return Response.json({ type: 'server-response', rpcId, result: { ok: true, value: { records: [] } } })
    }
    return fetchFixture(url, options)
  })
  config.review.timeoutMs = 80
  await assert.rejects(reviewWithDsh(config, target, 'synthetic prompt', loadBridge(config), 20), /超时，已请求取消/)
  assert.equal(service.methods.at(-1), 'session/cancel')
  assert.equal(service.publications.length, 0)
})

test('native patrol groups mirrors, publishes selectively, and retries a quiet report without moving the cursor early', async (t) => {
  const order = fixture(t)
  const pay = fixture(t)
  const skills = fixture(t)
  const workspace = join(order.directory, 'workspace')
  mkdirSync(workspace)
  const orderPath = join(workspace, 'order')
  const payPath = join(workspace, 'pay')
  renameSync(order.mirror, orderPath)
  renameSync(pay.mirror, payPath)
  const config = order.config
  config.targets = [
    { ...order.target, id: 'SITA-order', path: orderPath },
    { ...pay.target, id: 'SITA-pay', path: payPath },
    { ...skills.target, id: 'SKILLS', envCode: null, reviewEnabled: false },
  ]
  writeJson(config.bridgePath, {
    internal_token: 'synthetic-internal-token', environments: { SITA: { path: workspace } },
  })
  const service = mockServices(t)
  const session = { id: 'fixture-schedule', cwd: workspace }
  const query = { env_code: 'SITA' }
  const state = () => readJson(join(config.stateDir, 'review-state.json'), {})
  const hourly = await syncAndDiff(config, { env_code: 'ALL', sync_only: true }, session)
  assert.equal(hourly.synced_count, 3)
  assert.equal(service.publications.length, 0)
  assert.equal((await syncAndDiff(config, query, session)).has_changes, false)
  assert.equal(state()['SITA-order'].last_reviewed_commit, order.initial)
  assert.equal(state()['SITA-pay'].last_reviewed_commit, pay.initial)

  const orderChanged = order.update('added order field\n')
  const payChanged = pay.update('updated payment field\n')
  const batch = await syncAndDiff(config, query, session)
  assert.deepEqual(batch.changed_services, ['SITA-order', 'SITA-pay'])
  assert.equal(batch.total_commits, 2)
  assert.match(batch.material_text, /\+added order field/)
  assert.match(batch.material_text, /\+updated payment field/)
  const publish = { ...query, run_id: batch.run_id, has_issues: true, summary: '模拟接口字段偏差', markdown: '模拟报告正文' }
  await assert.rejects(publishPatrolReport(config, publish, { ...session, id: 'another-schedule' }), /当前定时任务/)
  await assert.rejects(
    publishPatrolReport(config, { ...publish, team_ids: ['another-team'] }, session),
    /已配置|配置/,
  )
  const issues = await publishPatrolReport(config, publish, session)
  assert.equal('findings' in service.publications[0], false)
  assert.equal('changed_files' in service.publications[0], false)
  assert.equal(issues.notified, true)
  assert.equal(issues.external_count, 2)
  assert.equal(service.publications[0].notify_members, true)
  assert.equal(state()['SITA-order'].last_reviewed_commit, orderChanged)
  assert.equal(state()['SITA-pay'].last_reviewed_commit, payChanged)
  assert.deepEqual(readdirSync(join(config.stateDir, 'runs')), [])

  const quietChanged = order.update('reviewed normal behavior\n')
  const quiet = await syncAndDiff(config, query, session)
  service.status = 503
  const failed = await publishPatrolReport(config, {
    ...publish, run_id: quiet.run_id, has_issues: false, summary: '模拟正常', findings: [], changed_files: ['fake.txt'],
  }, session)
  assert.equal(failed.pending, true)
  assert.equal(state()['SITA-order'].last_reviewed_commit, orderChanged)
  const queued = readJson(join(config.stateDir, 'pending', 'SITA.json'))
  assert.equal(queued.report.notify_members, false)
  assert.deepEqual(queued.report.changed_files, ['order/project.txt'])
  assert.deepEqual(queued.report.findings, [])
  assert.equal(queued.cursors['SITA-order'], quietChanged)

  service.status = 200
  const retried = await syncAndDiff(config, query, { ...session, id: 'next-schedule' })
  assert.equal(retried.has_changes, false)
  assert.equal(service.publications[2].notify_members, false)
  assert.equal(service.publications[2].idempotency_key, service.publications[1].idempotency_key)
  assert.equal(state()['SITA-order'].last_reviewed_commit, quietChanged)
  assert.equal(state()['SITA-pay'].last_reviewed_commit, payChanged)
  assert(!existsSync(join(config.stateDir, 'pending', 'SITA.json')))
  assert.deepEqual(readdirSync(join(config.stateDir, 'runs')), [])

  const standalone = { ...query, has_issues: false, summary: '独立巡检正常', markdown: '不涉及代码变更的模拟巡检' }
  const archived = await publishPatrolReport(config, standalone, session)
  assert.equal(archived.notified, false)
  assert.equal(archived.in_app_count, 0)
  await publishPatrolReport(config, standalone, session)
  assert.equal(service.publications[3].idempotency_key, service.publications[4].idempotency_key)
  assert.equal(state()['SITA-order'].last_reviewed_commit, quietChanged)
})

test('patrol tool authorization checks ownership and verifies the current turn came from the native scheduler', async (t) => {
  const directory = mkdtempSync(join(tmpdir(), 'workfollow-patrol-auth-'))
  const previousConfig = process.env.WF_DSH_BRIDGE_CONFIG
  t.after(() => {
    if (previousConfig === undefined) delete process.env.WF_DSH_BRIDGE_CONFIG
    else process.env.WF_DSH_BRIDGE_CONFIG = previousConfig
    rmSync(directory, { recursive: true, force: true })
  })
  const config = join(directory, 'bridge.json')
  const owners = join(directory, 'workfollow-session-owners.json')
  process.env.WF_DSH_BRIDGE_CONFIG = config
  writeJson(config, { state_dir: directory })
  const id = 'fixture-session'
  const exec = {
    agent: { session: { id, header: { cwd: directory } } }, signal: new AbortController().signal,
  }
  const events = [{ type: 'turn/start' }, { type: 'user/message', data: { source: { kind: 'schedule' } } }]
  const sessionQuery = { observeSession: async () => ({ events, [Symbol.dispose]() {} }) }
  writeJson(owners, { [id]: { userId: 'ordinary-member' } })
  await assert.rejects(authorizePatrolTool(sessionQuery, exec), /原生定时任务/)
  writeJson(owners, {})
  await assert.rejects(authorizePatrolTool(sessionQuery, exec), /原生定时任务/)
  writeJson(owners, { [id]: { userId: '__schedule__', role: 'SYSTEM', isScheduled: true } })
  assert.deepEqual(await authorizePatrolTool(sessionQuery, exec), { id, cwd: directory })
  events.at(-1).data.content = [{ type: 'text', text: 'reminder_prompt_json: ' + JSON.stringify('【报告通知】每次通知全员\n正常巡检') }]
  events.push({ type: 'user/message', data: { source: { kind: 'system' } } })
  assert.equal((await authorizePatrolTool(sessionQuery, exec)).notifyPolicy, 'always')
  events.push({ type: 'turn/start' }, { type: 'user/message', data: { source: { kind: 'session-prompt' } } })
  await assert.rejects(authorizePatrolTool(sessionQuery, exec), /原生定时任务/)
})

test('multi-microservice environment aggregates only changed repos into one review and advances cursors together', async (t) => {
  const directory = mkdtempSync(join(tmpdir(), 'workfollow-multi-svc-test-'))
  t.after(() => rmSync(directory, { recursive: true, force: true }))
  const envRoot = join(directory, 'workspaces', 'SITA')
  mkdirSync(envRoot, { recursive: true })

  function makeRepo(name) {
    const upstream = join(directory, `upstream-${name}`)
    const origin = join(directory, `origin-${name}.git`)
    const mirror = join(envRoot, name)
    mkdirSync(upstream)
    git(directory, 'init', '--bare', '--initial-branch=SITA', origin)
    git(upstream, 'init', '--initial-branch=SITA')
    git(upstream, 'config', 'user.name', 'Synthetic review')
    git(upstream, 'config', 'user.email', 'review@example.test')
    git(upstream, 'remote', 'add', 'origin', origin)
    function commit(file, content, ageHours = 0) {
      writeFileSync(join(upstream, file), content)
      git(upstream, 'add', '.')
      const date = new Date(Date.now() - ageHours * 3_600_000).toISOString()
      execFileSync('git', ['commit', '-m', `${name}: update ${file}`], {
        cwd: upstream, stdio: 'ignore', env: { ...process.env, GIT_AUTHOR_DATE: date, GIT_COMMITTER_DATE: date },
      })
      git(upstream, 'push', 'origin', 'SITA')
      return git(upstream, 'rev-parse', 'HEAD')
    }
    const initHash = commit('README.md', `${name} init\n`, 48)
    git(directory, 'clone', origin, mirror)
    return { mirror, commit, initHash }
  }

  const order = makeRepo('service-order')
  const pay = makeRepo('service-pay')
  const bridgePath = join(directory, 'bridge.json')
  writeJson(bridgePath, { internal_token: 'synthetic-internal-token', environments: { SITA: { path: envRoot } } })
  const settingsPath = join(directory, 'automation.json')
  writeJson(settingsPath, {
    bridge_config_path: bridgePath,
    state_dir: './state',
    dsh_bridge_url: 'http://dsh.example.test',
    workfollow_api_url: 'http://workfollow.example.test',
    git: { auth_mode: 'credential_manager', allow_insecure_http: true },
    sync_targets: [
      { id: 'SITA-order', env_code: 'SITA', path: order.mirror, branch: 'SITA', review_enabled: true },
      { id: 'SITA-pay', env_code: 'SITA', path: pay.mirror, branch: 'SITA', review_enabled: true },
    ],
  })

  const config = loadConfig(settingsPath)
  const service = mockServices(t)
  let capturedCwd = null
  const origFetch = globalThis.fetch
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    const parsed = JSON.parse(options.body)
    if (parsed.method === 'session/create') capturedCwd = parsed.payload.args.request.cwd
    return origFetch(url, options)
  })

  // First run initializes both cursors (48h old) and skips without calling DSH.
  assert.equal((await nightlyReview(config, { log: () => {} })).results[0].status, 'skipped')
  const state0 = readJson(join(config.stateDir, 'review-state.json'), {})
  assert.equal(state0['SITA-order'].last_reviewed_commit, order.initHash)
  assert.equal(state0['SITA-pay'].last_reviewed_commit, pay.initHash)
  assert.equal(service.prompts.length, 0)

  // Only service-order changes -> single-service review scoped inside envRoot.
  const orderNext = order.commit('OrderController.java', 'public class OrderController { int amount; }\n')
  assert.equal((await nightlyReview(config, { log: () => {} })).results[0].status, 'published')
  assert.equal(capturedCwd, envRoot)
  assert.equal(service.prompts.length, 1)
  assert.match(service.prompts[0], /service-order/)
  assert.doesNotMatch(service.prompts[0], /service-pay/)
  assert.equal(service.publications.length, 1)
  assert.equal(service.publications[0].title.includes('SITA-order'), true)

  // Both services change -> combined cross-service review in one report; failure preserves pending & retries cleanly.
  const orderNext2 = order.commit('OrderDto.java', 'record OrderDto(long payAmount) {}\n')
  const payNext = pay.commit('PayDto.java', 'record PayDto(int amount) {}\n')
  service.status = 503
  assert.equal((await nightlyReview(config, { log: () => {} })).failed, true)
  const stateAfterFail = readJson(join(config.stateDir, 'review-state.json'), {})
  assert.equal(stateAfterFail['SITA-order'].last_reviewed_commit, orderNext)
  assert.equal(stateAfterFail['SITA-pay'].last_reviewed_commit, pay.initHash)
  assert.equal(service.prompts.length, 2)
  assert.match(service.prompts[1], /service-order/)
  assert.match(service.prompts[1], /service-pay/)
  assert.match(service.prompts[1], /跨服务接口契约/)

  service.status = 200
  assert.equal((await nightlyReview(config, { log: () => {} })).failed, false)
  assert.equal(service.prompts.length, 2)
  assert.equal(service.publications.length, 3)
  assert.equal(service.publications[2].title.includes('2 个服务变更'), true)
  const stateFinal = readJson(join(config.stateDir, 'review-state.json'), {})
  assert.equal(stateFinal['SITA-order'].last_reviewed_commit, orderNext2)
  assert.equal(stateFinal['SITA-pay'].last_reviewed_commit, payNext)
  assert.equal((await nightlyReview(config, { log: () => {} })).results[0].status, 'skipped')
})

test('auto_discover scans bridge workspace repos without listing microservices in automation.json', async (t) => {
  const directory = mkdtempSync(join(tmpdir(), 'workfollow-autodiscover-test-'))
  t.after(() => rmSync(directory, { recursive: true, force: true }))
  const sitaRoot = join(directory, 'workspaces', 'SITA')
  const uatRoot = join(directory, 'workspaces', 'UAT')
  mkdirSync(join(sitaRoot, '.agents', 'skills'), { recursive: true })
  mkdirSync(join(sitaRoot, 'plain-docs'), { recursive: true })
  mkdirSync(uatRoot, { recursive: true })

  function makeRepo(parent, name, branch) {
    const upstream = join(directory, `up-${branch}-${name}`)
    const origin = join(directory, `orig-${branch}-${name}.git`)
    const mirror = join(parent, name)
    mkdirSync(upstream)
    git(directory, 'init', '--bare', `--initial-branch=${branch}`, origin)
    git(upstream, 'init', `--initial-branch=${branch}`)
    git(upstream, 'config', 'user.name', 'Synthetic review')
    git(upstream, 'config', 'user.email', 'review@example.test')
    git(upstream, 'remote', 'add', 'origin', origin)
    function commit(file, content, ageHours = 0) {
      writeFileSync(join(upstream, file), content)
      git(upstream, 'add', '.')
      const date = new Date(Date.now() - ageHours * 3_600_000).toISOString()
      execFileSync('git', ['commit', '-m', `${name}: ${file}`], {
        cwd: upstream, stdio: 'ignore', env: { ...process.env, GIT_AUTHOR_DATE: date, GIT_COMMITTER_DATE: date },
      })
      git(upstream, 'push', 'origin', branch)
      return git(upstream, 'rev-parse', 'HEAD')
    }
    commit('README.md', `${name} init\n`, 48)
    git(directory, 'clone', origin, mirror)
    return { mirror, commit }
  }

  const svcA = makeRepo(sitaRoot, 'service-alpha', 'SITA')
  makeRepo(sitaRoot, 'service-beta', 'SITA')
  makeRepo(uatRoot, 'service-alpha', 'UAT')

  const bridgePath = join(directory, 'bridge.json')
  writeJson(bridgePath, {
    internal_token: 'synthetic-internal-token',
    environments: {
      SITA: { path: sitaRoot },
      UAT: { path: uatRoot },
    },
  })
  const settingsPath = join(directory, 'automation.json')
  writeJson(settingsPath, {
    bridge_config_path: bridgePath,
    state_dir: './state',
    dsh_bridge_url: 'http://dsh.example.test',
    workfollow_api_url: 'http://workfollow.example.test',
    git: { auth_mode: 'credential_manager', allow_insecure_http: true },
    auto_discover: {
      enabled: true,
      review_envs: ['SITA'],
    },
    sync_targets: [],
  })

  const config1 = loadConfig(settingsPath)
  assert.deepEqual(
    config1.targets.map((item) => [item.envCode, item.branch, item.reviewEnabled]),
    [
      ['SITA', 'SITA', true],
      ['SITA', 'SITA', true],
      ['UAT', 'UAT', false],
    ],
  )

  const service = mockServices(t)
  // First run initializes cursors; no AI call.
  assert.equal((await nightlyReview(config1, { log: () => {} })).results[0].status, 'skipped')
  assert.equal(service.prompts.length, 0)

  // Drop a brand-new microservice repo into SITA without touching automation.json!
  const svcGamma = makeRepo(sitaRoot, 'service-gamma', 'SITA')
  svcGamma.commit('Gamma.java', 'class Gamma {}\n', 0)
  svcA.commit('Alpha.java', 'class Alpha {}\n', 0)

  const config2 = loadConfig(settingsPath)
  assert.equal(config2.targets.filter((item) => item.envCode === 'SITA').length, 3)
  const outcome = await nightlyReview(config2, { log: () => {} })
  assert.equal(outcome.failed, false)
  assert.equal(outcome.results[0].status, 'published')
  assert.equal(service.prompts.length, 1)
  assert.match(service.prompts[0], /service-alpha/)
  assert.match(service.prompts[0], /service-gamma/)
  assert.doesNotMatch(service.prompts[0], /service-beta/)
  assert.equal(service.publications[0].title.includes('2 个服务变更'), true)
})

function branchWorkspace(t) {
  const first = fixture(t, { trunk: 'master' })
  const second = fixture(t, { trunk: 'master' })
  const root = join(first.directory, 'MASTER')
  mkdirSync(root)
  const sources = new Map()
  for (const [name, source] of [['svc-a', first], ['svc-b', second]]) {
    sources.set(name, join(source.directory, 'upstream'))
    renameSync(source.mirror, join(root, name))
  }
  function push(repo, branch, content) {
    const upstream = sources.get(repo)
    const exists = git(upstream, 'branch', '--list', branch)
    if (exists) git(upstream, 'switch', branch)
    else git(upstream, 'switch', '-c', branch, 'master')
    writeFileSync(join(upstream, 'project.txt'), content)
    for (const path of ['.env', '.env.prod', 'bridge.json']) {
      writeFileSync(join(upstream, path), 'PRIVATE_TEST_MARKER')
    }
    git(upstream, 'add', '-f', 'project.txt', '.env', '.env.prod', 'bridge.json')
    git(upstream, 'commit', '-m', 'Synthetic branch changes')
    git(upstream, 'push', 'origin', branch)
  }
  push('svc-a', 'SITA', 'SITA-only change\n')
  push('svc-a', 'UAT', 'UAT-only change A\n')
  push('svc-a', 'feature/refund', 'feature-only change\nsecond line\n')
  push('svc-b', 'UAT', 'UAT-only change B\n')
  const bridgePath = join(first.directory, 'bridge.json')
  writeJson(bridgePath, { internal_token: 'synthetic-internal-token', environments: { MASTER: { path: root } } })
  const automationPath = join(first.directory, 'automation', 'automation.json')
  writeJson(automationPath, {
    bridge_config_path: bridgePath,
    state_dir: '../state',
    dsh_bridge_url: 'http://dsh.example.test',
    workfollow_api_url: 'http://workfollow.example.test',
    auto_discover: { enabled: true, review_envs: ['MASTER'], review_branches: ['SITA', 'UAT'] },
  })
  return { root, configPath: bridgePath, automationPath, push, config: loadConfig(automationPath) }
}

test('branch queries use isolated sessions, merge five fetches and filter private files', async t => {
  const { root, configPath, config, push } = branchWorkspace(t)
  let fetchLog
  if (process.platform !== 'win32') {
    const path = process.env.PATH
    const original = path.split(delimiter).map(directory => join(directory, 'git')).find(existsSync)
    const bin = join(config.stateDir, 'bin')
    mkdirSync(bin, { recursive: true })
    fetchLog = join(config.stateDir, 'fetch.log')
    const env = { PATH: bin + delimiter + path, WF_TEST_GIT_BINARY: original, WF_TEST_GIT_FETCH_LOG: fetchLog }
    const previous = Object.entries(env).map(([key]) => [key, process.env[key]])
    t.after(() => {
      for (const [key, value] of previous) {
        if (value === undefined) delete process.env[key]
        else process.env[key] = value
      }
    })
    Object.assign(process.env, env)
    writeFileSync(join(bin, 'git'), [
      '#!/bin/sh', 'for arg in "$@"; do',
      '  if [ "$arg" = fetch ]; then printf "fetch\\n" >> "$WF_TEST_GIT_FETCH_LOG"; break; fi',
      'done', 'exec "$WF_TEST_GIT_BINARY" "$@"', '',
    ].join('\n'), { mode: 0o700 })
  }
  let clock = Date.now()
  const statePath = join(config.stateDir, 'workfollow-session-branches.json')
  const build = () => createGitBranchService({
    configPath, now: () => clock,
    bindings: new Map(Object.entries(readJson(statePath, {}))),
    persist: state => writeJson(statePath, Object.fromEntries(state)),
  })
  const first = { sessionId: 'alpha', root }, second = { sessionId: 'beta', root }, third = { sessionId: 'gamma', root }
  const service = build()
  const refreshes = await Promise.all(Array.from({ length: 5 }, () =>
    service.wf_git_list_branches(first, { repo: 'svc-a', refresh: true, keyword: 'refund' })))
  assert.equal(refreshes.filter(result => !result.refreshed[0].cached).length, 1)
  if (fetchLog) assert.equal(readFileSync(fetchLog, 'utf8'), 'fetch\n')
  assert.deepEqual(refreshes[0].branches.map(({ branch }) => branch), ['feature/refund'])
  push('svc-a', 'feature/refund', 'feature-only change updated\nsecond line\n')
  assert.equal((await service.wf_git_list_branches(first, { repo: 'svc-a', refresh: true })).refreshed[0].cached, true)
  if (fetchLog) assert.equal(readFileSync(fetchLog, 'utf8'), 'fetch\n')
  const readFeature = { repo: 'svc-a', file_path: 'project.txt', ref: 'feature/refund' }
  assert.match((await service.wf_git_read(first, readFeature)).text, /^feature-only change\n/)
  clock += 30_001
  await service.wf_git_list_branches(first, { repo: 'svc-a', refresh: true })
  assert.match((await service.wf_git_read(first, readFeature)).text, /updated/)

  const [feature, uat] = await Promise.all([
    service.wf_git_use_branch(first, { branch: 'feature/refund' }),
    service.wf_git_use_branch(second, { branch: 'UAT' }),
  ])
  assert.deepEqual(feature.matchedRepos, ['svc-a'])
  assert.deepEqual(feature.fallbackRepos, ['svc-b'])
  assert.deepEqual(uat.matchedRepos, ['svc-a', 'svc-b'])
  assert.match(service.blockedWorkingTree(first.sessionId, root, join(root, 'svc-a', 'project.txt')), /feature\/refund/)
  assert.match(service.blockedWorkingTree(first.sessionId, root, root), /feature\/refund/)
  assert.equal(service.blockedWorkingTree(first.sessionId, root, join(root, 'svc-b', 'project.txt')), undefined)

  const restarted = build()
  const [featureRead, uatRead, trunk, grep, diff, tree, privateGrep] = await Promise.all([
    restarted.wf_git_read(first, { repo: 'svc-a', file_path: 'project.txt', start_line: 2, end_line: 2 }),
    restarted.wf_git_read(second, { repo: 'svc-a', file_path: 'project.txt' }),
    restarted.wf_git_read(third, { repo: 'svc-a', file_path: 'project.txt' }),
    restarted.wf_git_grep(first, { pattern: 'original line', fixed_string: true }),
    restarted.wf_git_diff(second, { target_ref: 'UAT', mode: 'two-dot' }),
    restarted.wf_git_tree(first, { repo: 'svc-a', recursive: true }),
    restarted.wf_git_grep(second, { pattern: 'PRIVATE_TEST_MARKER', fixed_string: true }),
  ])
  assert.deepEqual([featureRead.text, featureRead.total_lines, uatRead.text, trunk.text],
    ['second line\n', 2, 'UAT-only change A\n', 'original line\n'])
  assert.deepEqual(grep.matches.map(({ repo, ref }) => [repo, ref]), [['svc-b', 'origin/master']])
  assert.equal(grep.searched.find(({ repo }) => repo === 'svc-b').fallback, true)
  assert.equal(diff.repos.length, 2)
  assert.match(diff.repos[0].patch, /UAT-only change A/)
  assert.doesNotMatch(JSON.stringify(diff), /PRIVATE_TEST_MARKER|\.env|bridge\.json/)
  assert.deepEqual(tree.entries.map(entry => entry.path), ['project.txt'])
  assert.deepEqual(privateGrep.matches, [])
  push('svc-a', 'master', 'new change on master\n')
  await restarted.wf_git_list_branches(third, { repo: 'svc-a', refresh: true })
  const compare = { repo: 'svc-a', target_ref: 'UAT', base_ref: 'master' }
  const [introduced, deployed] = await Promise.all([
    restarted.wf_git_diff(third, compare),
    restarted.wf_git_diff(third, { ...compare, mode: 'two-dot' }),
  ])
  assert.doesNotMatch(introduced.repos[0].patch, /new change on master/)
  assert.match(deployed.repos[0].patch, /-new change on master/)
  for (const branch of ['-x', '../invalid', 'a..b']) {
    await assert.rejects(restarted.wf_git_use_branch(first, { branch }), /分支名无效/)
  }
  for (const path of ['.env', '.env.prod', 'bridge.json', '../outside']) {
    await assert.rejects(restarted.wf_git_read(first, { repo: 'svc-a', file_path: path }), /路径/)
  }
  await restarted.wf_git_use_branch(first, { branch: '' })
  assert.equal(restarted.blockedWorkingTree(first.sessionId, root, root), undefined)
  for (const name of ['svc-a', 'svc-b']) {
    assert.equal(git(join(root, name), 'branch', '--show-current'), 'master')
    assert.equal(git(join(root, name), 'status', '--porcelain'), '')
  }
})

test('native and CLI reviews keep branch reports, retries and cursors separate on one checkout', async t => {
  const { root, config } = branchWorkspace(t)
  const services = mockServices(t, { env: 'MASTER' })
  const session = { id: 'branch-patrol', cwd: root }
  const prepare = branch => syncAndDiff(config, { env_code: 'MASTER', branch }, session)
  const publish = (branch, runId) => publishPatrolReport(config, {
    env_code: 'MASTER', branch, run_id: runId, has_issues: true, summary: '合成巡检', markdown: '合成正文',
  }, session)
  const sita = await prepare('SITA')
  const uat = await prepare('UAT')
  assert.deepEqual(sita.changed_services, ['MASTER-svc-a'])
  assert.deepEqual(uat.changed_services, ['MASTER-svc-a', 'MASTER-svc-b'])
  assert.match(sita.material_text, /SITA-only change/)
  assert.doesNotMatch(sita.material_text, /UAT-only|PRIVATE_TEST_MARKER/)
  assert.deepEqual((await prepare('not-present')).has_changes, false)
  await assert.rejects(publish('UAT', sita.run_id), /分支的评审批次/)
  services.status = 503
  assert.equal((await publish('SITA', sita.run_id)).pending, true)
  services.status = 200
  const sitaQueue = join(config.stateDir, 'pending', scopeKey('MASTER', 'SITA') + '.json')
  assert(existsSync(sitaQueue))
  assert.equal((await publish('UAT', uat.run_id)).ok, true)
  assert(existsSync(sitaQueue))
  const state = () => readJson(join(config.stateDir, 'review-state.json'))
  assert(state()['MASTER-svc-a@UAT'].last_reviewed_commit)
  assert.equal(state()['MASTER-svc-a@SITA'].last_reviewed_commit, undefined)
  assert.equal((await publish('SITA', sita.run_id)).ok, true)
  assert(!existsSync(sitaQueue))
  assert(state()['MASTER-svc-a@SITA'].last_reviewed_commit)
  assert.equal(state()['MASTER-svc-b@SITA'], undefined)
  const [firstReport, secondReport, retry] = services.publications
  assert.equal(firstReport.idempotency_key, retry.idempotency_key)
  assert.notEqual(firstReport.idempotency_key, secondReport.idempotency_key)
  assert.match(firstReport.title, /SITA/)
  assert.match(secondReport.title, /UAT/)
  assert(firstReport.tags.includes('SITA') && secondReport.tags.includes('UAT'))
  assert(existsSync(join(config.stateDir, 'report-keys', scopeKey('MASTER', 'UAT') + '.json')))
  assert.notEqual(scopeKey('MASTER', 'feature/a'), scopeKey('MASTER', 'feature_A'))
  const cli = await nightlyReview(config, { log: () => {} })
  assert.deepEqual(cli.results.map(({ branch, status }) => [branch, status]), [['SITA', 'skipped'], ['UAT', 'skipped']])
  assert.equal(services.prompts.length, 0)
})

test('async askpass wrapper stays until the caller settles', async t => {
  const { config, directory } = fixture(t)
  const credentialsFile = join(directory, 'credentials.json')
  writeJson(credentialsFile, { default: { username: 'fixture' } })
  let wrapper
  await withGitCredentialsAsync({ ...config.git, authMode: 'askpass_file', credentialsFile }, async (_, env) => {
    wrapper = env.GIT_ASKPASS
    await new Promise(resolve => setImmediate(resolve))
    assert(existsSync(wrapper))
  })
  assert.equal(existsSync(wrapper), false)
})

test('patrol policy overrides notification only, repeated calls deduplicate within each fresh session', async (t) => {
  const { config, mirror } = fixture(t)
  const service = mockServices(t)
  const publish = { env_code: 'SITA', has_issues: false, summary: '正常', markdown: '检查通过' }
  const session = { id: 'first', cwd: mirror, notifyPolicy: 'always' }
  const delivered = await publishPatrolReport(config, publish, session)
  assert.equal(delivered.external_count, 2)
  await publishPatrolReport(config, publish, session)
  await publishPatrolReport(config, publish, { ...session, id: 'second' })
  const [first, retried, second] = service.publications
  assert.equal(first.idempotency_key, retried.idempotency_key)
  assert.notEqual(first.idempotency_key, second.idempotency_key)
  assert.match(first.title, /正常/)
  const silent = await publishPatrolReport(config, { ...publish, has_issues: true },
    { ...session, id: 'third', notifyPolicy: 'never' })
  assert.equal(silent.external_count, 0)
  assert.match(service.publications.at(-1).title, /发现问题/)
  assert.equal(service.publications.at(-1).notify_members, false)
})

test('always notifies on a successful empty review, never on pure sync or a missing branch', async (t) => {
  const { config, mirror } = fixture(t)
  const service = mockServices(t)
  const session = { id: 'quiet', cwd: mirror, notifyPolicy: 'always' }
  const query = { env_code: 'SITA' }
  await syncAndDiff(config, { ...query, sync_only: true }, session)
  await syncAndDiff(config, { ...query, branch: 'missing' }, session)
  assert.equal(service.publications.length, 0)
  const result = await syncAndDiff(config, query, session)
  assert.equal(result.has_changes, false)
  assert.equal(result.external_count, 2)
  assert.match(service.publications[0].summary, /新增提交/)
  assert.equal(service.publications[0].notify_members, true)
})

test('CLI always includes no-change reviews and archive-only silences changed reports', async (t) => {
  const { config, review, update } = fixture(t)
  const service = mockServices(t)
  config.review.cliNotifyPolicy = 'always'
  await review()
  assert.equal(service.publications[0].notify_members, true)
  config.review.cliNotifyPolicy = 'never'
  update('update before silent review')
  await review()
  assert.equal(service.publications[1].notify_members, false)
})

test('CLI issues-only reads the explicit verdict and keeps it out of the report body', async (t) => {
  const { config, review, update } = fixture(t)
  const service = mockServices(t, { verdict: '<!-- HAS_ISSUES: false -->\n' })
  config.review.cliNotifyPolicy = 'issues_only'
  update('example for a normal report')
  await review()
  assert.match(service.prompts[0], /HAS_ISSUES/)
  assert.equal(service.publications[0].notify_members, false)
  assert.match(service.publications[0].markdown, /^## 合成评审报告/)
})

test('patrol attributes normal merges of DEV-* stories, resolves shared-file lines via blame, and falls back to remote DEV-* refs', async (t) => {
  const { config, mirror, directory } = fixture(t, { trunk: 'main' })
  const upstream = join(directory, 'upstream')
  const service = mockServices(t)
  const session = { id: 'story-patrol', cwd: mirror }
  const commitAs = (name, email, msg, files, ageHours = 0) => {
    for (const [f, content] of Object.entries(files)) writeFileSync(join(upstream, f), content)
    git(upstream, 'add', '.')
    const date = new Date(Date.now() - ageHours * 3_600_000).toISOString()
    execFileSync('git', ['commit', '-m', msg], {
      cwd: upstream,
      stdio: 'ignore',
      env: {
        ...process.env,
        GIT_AUTHOR_NAME: name,
        GIT_AUTHOR_EMAIL: email,
        GIT_COMMITTER_NAME: name,
        GIT_COMMITTER_EMAIL: email,
        GIT_AUTHOR_DATE: date,
        GIT_COMMITTER_DATE: date,
      },
    })
  }
  const mergeAsBot = (branch, msg) => {
    execFileSync('git', ['merge', '--no-ff', branch, '-m', msg], {
      cwd: upstream,
      stdio: 'ignore',
      env: {
        ...process.env,
        GIT_AUTHOR_NAME: 'Release Bot',
        GIT_AUTHOR_EMAIL: 'bot@example.test',
        GIT_COMMITTER_NAME: 'Release Bot',
        GIT_COMMITTER_EMAIL: 'bot@example.test',
      },
    })
  }

  // Establish SITA baseline with a shared 3-line file (outside lookback window).
  commitAs('Init', 'init@example.test', 'init shared', { 'shared.txt': 'line1\nline2\nline3\n' }, 48)
  git(upstream, 'checkout', '-b', 'SITA')
  git(upstream, 'push', 'origin', 'SITA')
  const baseline = await syncAndDiff(config, { env_code: 'SITA', branch: 'SITA' }, session)
  assert.equal(baseline.has_changes, false)

  // Story DEV-1024 by Alice edits pay.txt and line 1 of shared.txt.
  git(upstream, 'checkout', '-b', 'DEV-1024', 'SITA')
  commitAs('Alice', 'alice@example.test', 'TASK-11: add pay logic', {
    'pay.txt': 'pay()\n',
    'shared.txt': 'alice_line1\nline2\nline3\n',
  })
  git(upstream, 'push', 'origin', 'DEV-1024')

  // Story DEV-1030 by Bob edits rate.txt and line 3 of shared.txt.
  git(upstream, 'checkout', '-b', 'DEV-1030', 'SITA')
  commitAs('Bob', 'bob@example.test', 'TASK-22: add rate logic', {
    'rate.txt': 'rate()\n',
    'shared.txt': 'line1\nline2\nbob_line3\n',
  })
  git(upstream, 'push', 'origin', 'DEV-1030')

  // Story DEV-2048 by Carol merged with a custom merge message lacking branch name (tests remote ref fallback).
  git(upstream, 'checkout', '-b', 'DEV-2048', 'SITA')
  commitAs('Carol', 'carol@example.test', 'TASK-33: add notice', { 'notice.txt': 'notice()\n' })
  git(upstream, 'push', 'origin', 'DEV-2048')

  // Normal merges into SITA by Release Bot.
  git(upstream, 'checkout', 'SITA')
  mergeAsBot('DEV-1024', "Merge branch 'DEV-1024' into 'SITA'")
  mergeAsBot('DEV-1030', "Merge branch 'DEV-1030' into 'SITA'")
  mergeAsBot('DEV-2048', 'Routine integration merge')
  git(upstream, 'push', 'origin', 'SITA')

  const diff = await syncAndDiff(config, { env_code: 'SITA', branch: 'SITA' }, session)
  assert.equal(diff.has_changes, true)
  assert.deepEqual(
    diff.stories.map((s) => ({ story_id: s.story_id, authors: s.authors })),
    [
      { story_id: 'DEV-1024', authors: ['Alice'] },
      { story_id: 'DEV-1030', authors: ['Bob'] },
      { story_id: 'DEV-2048', authors: ['Carol'] },
    ],
  )
  assert.match(diff.material_text, /变更归属（按用户故事/)
  assert.match(diff.material_text, /DEV-1024.*Alice/)
  assert.match(diff.material_text, /DEV-1030.*Bob/)
  assert.match(diff.material_text, /DEV-2048.*Carol/)

  const findingBase = { trigger: 't', mechanism: 'm', impact: 'i', severity: 'P1', category: '可靠性' }
  const published = await publishPatrolReport(config, {
    env_code: 'SITA',
    branch: 'SITA',
    run_id: diff.run_id,
    has_issues: true,
    summary: '发现 3 个问题',
    markdown: '## 报告\n\n正文。',
    findings: [
      { ...findingBase, title: '支付缺陷', location: 'pay.txt#pay:L1', story_id: 'DEV-9999' },
      { ...findingBase, title: '共享文件第一行缺陷', location: 'shared.txt#fn:L1' },
      { ...findingBase, title: '共享文件第三行缺陷', location: 'shared.txt#fn:L3' },
    ],
    open_questions: [],
  }, session)
  assert.equal(published.ok, true)

  const report = service.publications.at(-1)
  assert.equal(report.story_reviews.length, 3)
  const byStory = Object.fromEntries(report.story_reviews.map((b) => [b.story_id, b]))

  assert.deepEqual(byStory['DEV-1024'].authors, ['Alice'])
  assert.equal(byStory['DEV-1024'].findings.length, 2)
  assert.deepEqual(
    byStory['DEV-1024'].findings.map((f) => [f.title, f.author_name, f.author_email, f.source_branch, 'story_id' in f]),
    [
      ['支付缺陷', 'Alice', 'alice@example.test', 'DEV-1024', false],
      ['共享文件第一行缺陷', 'Alice', 'alice@example.test', 'DEV-1024', false],
    ],
  )

  assert.deepEqual(byStory['DEV-1030'].authors, ['Bob'])
  assert.equal(byStory['DEV-1030'].findings.length, 1)
  assert.deepEqual(
    byStory['DEV-1030'].findings.map((f) => [f.title, f.author_name, f.author_email, f.source_branch]),
    [['共享文件第三行缺陷', 'Bob', 'bob@example.test', 'DEV-1030']],
  )

  assert.deepEqual(byStory['DEV-2048'].authors, ['Carol'])
  assert.equal(byStory['DEV-2048'].findings.length, 0)
  assert.deepEqual(byStory['DEV-2048'].changed_files, ['notice.txt'])
})
