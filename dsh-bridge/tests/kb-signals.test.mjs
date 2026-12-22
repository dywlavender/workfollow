import test from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import { mkdtemp, mkdir, writeFile, utimes, rm } from 'node:fs/promises'
import { existsSync } from 'node:fs'
import { join } from 'node:path'
import { tmpdir } from 'node:os'
import {
  extractReviewFindings,
  recordReviewFindings,
  evaluateFollowupFixes,
  summarizeReviewOutcomes,
  runKbAnchorCheck,
  recordSemanticDriftOnSync,
  summarizeSemanticDrift,
  pruneAutomationState,
  recordInfraAlert,
  clearInfraAlert,
  collectInfraHealth,
} from '../workfollow-kb-signals.mjs'
import { collectKbHealth } from '../workfollow-kb-eval.mjs'

function git(cwd, ...args) {
  return execFileSync('git', ['-C', cwd, ...args], { encoding: 'utf8' }).trim()
}

test('review findings track followup git fixes, expiry, and noisy categories', async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'wf-kb-signals-'))
  t.after(() => rm(root, { recursive: true, force: true }))
  const stateDir = join(root, '.automation-state')
  const repoDir = join(root, 'loan-api')
  await mkdir(join(repoDir, 'src'), { recursive: true })

  git(repoDir, 'init')
  git(repoDir, 'config', 'user.email', 'bot@example.local')
  git(repoDir, 'config', 'user.name', 'Test Bot')
  await writeFile(join(repoDir, 'src/OrderController.java'), 'class OrderController { void queryDetail() {} }\n')
  await writeFile(join(repoDir, 'src/StyleUtil.java'), 'class StyleUtil { void fmt() {} }\n')
  git(repoDir, 'add', '.')
  git(repoDir, 'commit', '-m', 'init')
  const baseCommit = git(repoDir, 'rev-parse', 'HEAD')

  const markdown = `
# 代码预审报告

### H01 [P0 · 渠道安全] 订单详情水平越权
- 位置：\`loan-api/src/OrderController.java#queryDetail\`
- 触发：用户 A 传用户 B 的 orderNo

### H02 [P2 · 隐性规格] 排序未加主键兜底
- 位置：\`loan-api/src/StyleUtil.java#fmt\`
- 触发：同秒并发记录

## 评审采纳回填（可选）
- 不应解析 \`loan-api/src/Ignored.java\`
`

  const findings = extractReviewFindings(markdown, {
    envCode: 'MASTER',
    branch: null,
    repoCommits: { 'loan-api': baseCommit },
    reportedAt: '2026-12-01T00:00:00.000Z',
  })
  assert.equal(findings.length, 2)
  assert.equal(findings[0].category, '渠道安全')
  assert.equal(findings[0].severity, 'P0')
  assert.equal(findings[0].file, 'src/OrderController.java')
  assert.equal(findings[0].symbol, 'queryDetail')
  assert.equal(findings[1].category, '隐性规格')

  const rec = recordReviewFindings(stateDir, findings, { now: new Date('2026-12-01T01:00:00.000Z') })
  assert.equal(rec.recorded, 2)
  // Duplicate open findings on same location are deduplicated.
  assert.equal(recordReviewFindings(stateDir, findings, { now: new Date('2026-12-01T02:00:00.000Z') }).recorded, 0)

  // Developer fixes OrderController.java in a followup commit; StyleUtil.java is untouched.
  await writeFile(join(repoDir, 'src/OrderController.java'), 'class OrderController { void queryDetail(String custId) {} }\n')
  git(repoDir, 'add', '.')
  git(repoDir, 'commit', '-m', 'fix: check custId ownership')
  const fixCommit = git(repoDir, 'rev-parse', 'HEAD')

  const evalRes = evaluateFollowupFixes(stateDir, [{ id: 'loan-api', path: repoDir }], {
    now: new Date('2026-12-20T00:00:00.000Z'),
    expireDays: 14,
  })
  assert.equal(evalRes.resolved, 1)
  assert.equal(evalRes.expired, 1)

  const summary = summarizeReviewOutcomes(stateDir, { now: new Date('2026-12-20T00:00:00.000Z'), days: 30 })
  assert.equal(summary.total_tracked, 2)
  assert.equal(summary.fixed_followup, 1)
  assert.equal(summary.unaddressed_expired, 1)
  assert.equal(summary.fix_through_rate, 0.5)
  assert.equal(summary.by_category.find((c) => c.category === '渠道安全').fix_through_rate, 1)
  assert.equal(summary.by_category.find((c) => c.category === '隐性规格').fix_through_rate, 0)
  assert.ok(fixCommit.length >= 7)

  // Add 5 more expired noise items in '其他' to trigger noisy_categories warning.
  const noise = Array.from({ length: 5 }, (_, i) => ({
    id: `noise-${i}`,
    env_code: 'MASTER',
    branch: null,
    repo: 'loan-api',
    file: `src/Noise${i}.java`,
    symbol: null,
    category: '其他',
    severity: 'P2',
    title: 'noise',
    reported_at: '2026-12-01T00:00:00.000Z',
    reported_commit: baseCommit,
    status: 'open',
    resolved_at: null,
    resolved_commit: null,
    followup_commits: 0,
  }))
  recordReviewFindings(stateDir, noise, { now: new Date('2026-12-01T01:00:00.000Z') })
  evaluateFollowupFixes(stateDir, [{ id: 'loan-api', path: repoDir }], {
    now: new Date('2026-12-20T00:00:00.000Z'),
    expireDays: 14,
  })
  const noisySummary = summarizeReviewOutcomes(stateDir, { now: new Date('2026-12-20T00:00:00.000Z'), days: 30 })
  assert.deepEqual(noisySummary.noisy_categories, ['其他'])
})

test('runKbAnchorCheck detects broken code anchors via kb_check.py and feeds collectKbHealth', async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'wf-kb-anchor-'))
  t.after(() => rm(root, { recursive: true, force: true }))
  const stateDir = join(root, '.automation-state')
  const logsDir = join(root, 'logs')
  const appsRoot = join(root, 'MASTER')
  const skillParent = join(root, 'skills')
  const skillDir = join(skillParent, 'demo-knowledge')
  await mkdir(join(appsRoot, 'loan-api/src'), { recursive: true })
  await mkdir(join(skillDir, 'business'), { recursive: true })
  await mkdir(logsDir, { recursive: true })

  await writeFile(join(appsRoot, 'loan-api/src/Alive.java'), 'class Alive { void run() {} }\n')
  await writeFile(join(skillDir, 'SKILL.md'), '# demo-knowledge\n- `loan-api/`\n')
  await writeFile(join(skillDir, 'architecture.md'), '# 架构\n- `loan-api/`\n')
  await writeFile(
    join(skillDir, 'business/flow.md'),
    '# 流程\n- 有效：`loan-api/src/Alive.java#run`\n- 失效：`loan-api/src/Deleted.java#gone`\n',
  )
  // Low-frequency doc (e.g. year-end settlement): zero visits, but valid code anchor -> must NOT be in cleanup_candidates.
  await writeFile(
    join(skillDir, 'business/year-end-settle.md'),
    '# 年终决算\n- 有效锚点：`loan-api/src/Alive.java#run`\n',
  )
  // Empty prose doc with zero code anchors and zero visits -> flagged in cleanup_candidates.
  await writeFile(
    join(skillDir, 'business/vague-notes.md'),
    '# 泛泛说明\n没有绑定任何源码锚点的一般性描述。\n',
  )

  const kbCheckPath = join(root, 'kb_check.py')
  await writeFile(
    kbCheckPath,
    `import json, pathlib, re, sys
args = sys.argv[1:]
skill = pathlib.Path(args[args.index('--skill') + 1])
apps = pathlib.Path(args[args.index('--apps') + 1])
issues = []
unanchored = []
docs = list(skill.rglob('*.md'))
anchors = 0
for doc in docs:
    rel_doc = doc.relative_to(skill).as_posix()
    doc_anchors = 0
    for idx, line in enumerate(doc.read_text(encoding='utf-8').splitlines(), 1):
        for m in re.finditer(r'\`([A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+?)(?:#([A-Za-z0-9_.-]+))?\`', line):
            anchors += 1
            doc_anchors += 1
            rel = m.group(1)
            if not (apps / rel).is_file():
                issues.append({'doc': rel_doc, 'line': idx, 'kind': 'missing_file', 'detail': rel})
    if rel_doc.startswith('business/') and doc_anchors == 0:
        unanchored.append(rel_doc)
print(json.dumps({'status': 'issues' if issues else 'ok', 'checked_docs': len(docs), 'checked_links': 0, 'checked_anchors': anchors, 'unverified_count': 0, 'unanchored_business_docs': unanchored, 'issues': issues}))
sys.exit(1 if issues else 0)
`,
  )
  const bridge = {
    custom_skill_dirs: [skillParent],
    diagnostics: { kb_check_path: kbCheckPath },
    environments: { MASTER: { path: appsRoot } },
  }
  const snap = runKbAnchorCheck({ stateDir, envCode: 'MASTER', appsRoot, bridge, configDir: root })
  assert.equal(snap.status, 'issues')
  assert.equal(snap.total_issues, 1)
  assert.equal(snap.skills[0].skill, 'demo-knowledge')
  assert.match(snap.skills[0].issues[0].detail, /Deleted\.java/)

  const health = await collectKbHealth(
    logsDir,
    ['2026-12-19'],
    { skillDirs: [skillParent], stateDir, include_admins: false, blind_spot_min_steps: 8, missed_trigger_min_steps: 10 },
    null,
    {},
  )
  assert.equal(health.has_findings, true)
  assert.equal(health.metrics.anchor_check.total_issues, 1)
  assert.equal(health.metrics.review_fix_through.total_tracked, 0)
  // Healthy low-frequency doc is in unused_kb_docs, but EXCLUDED from cleanup_candidates.
  assert.ok(health.metrics.unused_kb_docs.includes('demo-knowledge/business/year-end-settle.md'))
  assert.deepEqual(health.metrics.cleanup_candidates, [
    { doc: 'demo-knowledge/business/flow.md', reason: 'unused_and_broken_anchor' },
    { doc: 'demo-knowledge/business/vague-notes.md', reason: 'unused_and_unanchored' },
  ])
})

test('semantic drift tracks code logic edits via affected and auto-clears when doc is updated', async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'wf-kb-drift-'))
  t.after(() => rm(root, { recursive: true, force: true }))
  const stateDir = join(root, '.automation-state')
  const appsRoot = join(root, 'MASTER')
  const repoDir = join(appsRoot, 'loan-api')
  const skillParent = join(root, 'skills')
  const skillDir = join(skillParent, 'loan-knowledge')
  await mkdir(join(repoDir, 'src'), { recursive: true })
  await mkdir(join(skillDir, 'business'), { recursive: true })

  git(repoDir, 'init')
  git(repoDir, 'config', 'user.email', 'bot@example.local')
  git(repoDir, 'config', 'user.name', 'Test Bot')
  await writeFile(join(repoDir, 'src/LimitService.java'), 'class LimitService { int max() { return 50; } }\n')
  git(repoDir, 'add', '.')
  git(repoDir, 'commit', '-m', 'v1')
  const prevCommit = git(repoDir, 'rev-parse', 'HEAD')

  // Code changes internal business rule (50 -> 100) without renaming class/method.
  await writeFile(join(repoDir, 'src/LimitService.java'), 'class LimitService { int max() { return 100; } }\n')
  git(repoDir, 'add', '.')
  git(repoDir, 'commit', '-m', 'feat: raise limit to 100')
  const headCommit = git(repoDir, 'rev-parse', 'HEAD')

  const docFile = join(skillDir, 'business/limit.md')
  await writeFile(join(skillDir, 'SKILL.md'), '# loan-knowledge\n- `loan-api/`\n')
  await writeFile(docFile, '# 额度校验\n上限 50 万，锚点：`loan-api/src/LimitService.java#max`\n')
  const oldTime = new Date('2026-12-10T00:00:00Z')
  await utimes(docFile, oldTime, oldTime)

  const kbCheckPath = join(root, 'kb_check.py')
  await writeFile(
    kbCheckPath,
    `import json, pathlib, re, sys
changed = {line.strip() for line in sys.stdin.read().splitlines() if line.strip()}
args = sys.argv[1:]
skill = pathlib.Path(args[args.index('--skill') + 1])
affected = []
for doc in skill.rglob('*.md'):
    rel_doc = doc.relative_to(skill).as_posix()
    hits = []
    for idx, line in enumerate(doc.read_text(encoding='utf-8').splitlines(), 1):
        for m in re.finditer(r'\`([A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+?)(?:#([A-Za-z0-9_.-]+))?\`', line):
            if m.group(1) in changed:
                hits.append({'anchor': m.group(0).strip('\`'), 'changed': m.group(1), 'doc_line': idx})
    if hits:
        affected.append({'doc': rel_doc, 'title': '额度校验', 'hits': hits, 'pitfalls': ''})
print(json.dumps({'changed_files': sorted(changed), 'affected_count': len(affected), 'affected_docs': affected}))
`,
  )

  const bridge = { custom_skill_dirs: [skillParent], diagnostics: { kb_check_path: kbCheckPath } }
  const targets = [{ id: 'MASTER-loan-api', envCode: 'MASTER', path: repoDir }]
  const synced = new Map([
    ['MASTER-loan-api', { status: 'ok', changed: true, prev_commit: prevCommit, head_commit: headCommit }],
  ])

  const recorded = recordSemanticDriftOnSync({
    stateDir,
    appsRoot,
    targets,
    synced,
    bridge,
    configDir: root,
    now: new Date('2026-12-19T10:00:00Z'),
  })
  assert.equal(recorded.checked_files, 1)
  assert.equal(recorded.affected_docs, 1)

  const active = summarizeSemanticDrift(stateDir, [skillParent], { now: new Date('2026-12-19T12:00:00Z') })
  assert.equal(active.length, 1)
  assert.equal(active[0].doc, 'loan-knowledge/business/limit.md')
  assert.deepEqual(active[0].changed_files, ['loan-api/src/LimitService.java'])

  // Once Knowledge Owner updates limit.md, mtime advances and semantic drift auto-clears.
  const updatedTime = new Date('2026-12-19T14:00:00Z')
  await writeFile(docFile, '# 额度校验\n上限 100 万，锚点：`loan-api/src/LimitService.java#max`\n')
  await utimes(docFile, updatedTime, updatedTime)
  const cleared = summarizeSemanticDrift(stateDir, [skillParent], { now: new Date('2026-12-19T15:00:00Z') })
  assert.equal(cleared.length, 0)
})

test('pruneAutomationState cleans expired logs/archives/runs safely and infra alerts auto-heal', async (t) => {
  const root = await mkdtemp(join(tmpdir(), 'wf-kb-maint-'))
  t.after(() => rm(root, { recursive: true, force: true }))
  const stateDir = join(root, '.automation-state')
  const dshHome = join(root, '.dsh-home')
  await mkdir(join(stateDir, 'logs'), { recursive: true })
  await mkdir(join(stateDir, 'reports/2026-10-01'), { recursive: true })
  await mkdir(join(stateDir, 'reports/2026-12-18'), { recursive: true })
  await mkdir(join(stateDir, 'runs'), { recursive: true })
  await mkdir(join(stateDir, 'pending'), { recursive: true })
  await mkdir(join(dshHome, 'sessions/old-s'), { recursive: true })
  await mkdir(join(dshHome, 'sessions/new-s'), { recursive: true })

  const oldLog = join(stateDir, 'logs/sync-2026-10-01.log')
  const newLog = join(stateDir, 'logs/sync-2026-12-19.log')
  const orphanRun = join(stateDir, 'runs/11111111-1111-1111-1111-111111111111.json')
  const pendingRun = join(stateDir, 'runs/22222222-2222-2222-2222-222222222222.json')
  await writeFile(oldLog, 'old')
  await writeFile(newLog, 'new')
  await writeFile(orphanRun, '{}')
  await writeFile(pendingRun, '{}')
  await writeFile(join(stateDir, 'pending/MASTER.json'), JSON.stringify({ run_id: '22222222-2222-2222-2222-222222222222' }))

  const ancient = new Date('2026-10-01T00:00:00Z')
  for (const p of [oldLog, orphanRun, pendingRun, join(dshHome, 'sessions/old-s')]) {
    await utimes(p, ancient, ancient)
  }

  const now = new Date('2026-12-19T00:00:00Z')
  const pruned = pruneAutomationState(stateDir, { now, dshHome, sessionRetentionDays: 30 })
  assert.equal(pruned.logs, 1)
  assert.equal(pruned.report_dirs, 1)
  assert.equal(pruned.orphan_runs, 1)
  assert.equal(pruned.expired_sessions, 1)
  assert.equal(existsSync(oldLog), false)
  assert.equal(existsSync(newLog), true)
  assert.equal(existsSync(orphanRun), false)
  // Pending run_id is strictly preserved even if older than 7 days.
  assert.equal(existsSync(pendingRun), true)
  assert.equal(existsSync(join(dshHome, 'sessions/old-s')), false)
  assert.equal(existsSync(join(dshHome, 'sessions/new-s')), true)

  // Infra health: sync failure + Oracle 90-day password expiry ORA-28001 + stale baseline
  await writeFile(
    join(stateDir, 'sync-status.json'),
    JSON.stringify({
      'MASTER-loan-api': { status: 'failed', branch: 'master', error: 'Git fetch 失败', updated_at: '2026-12-19T00:00:00Z' },
      'MASTER-legacy': { status: 'ok', branch: 'master', commit_time: '2026-10-01T00:00:00Z', updated_at: '2026-12-19T00:00:00Z' },
    }),
  )
  recordInfraAlert(
    stateDir,
    { key: 'diag:query-db:MASTER', category: 'diagnostics', target: 'query-db (MASTER)', reason: 'Oracle connection failed (ORA-28001) password=secret' },
    { now },
  )
  const infra1 = collectInfraHealth(stateDir, { now })
  assert.equal(infra1.sync_failures.length, 1)
  assert.equal(infra1.stale_baselines.length, 1)
  assert.equal(infra1.diagnostics_alerts.length, 1)
  assert.doesNotMatch(infra1.diagnostics_alerts[0].reason, /secret/)

  // Auto-clear once password is rotated and query succeeds
  clearInfraAlert(stateDir, 'diag:query-db:MASTER', { now })
  const infra2 = collectInfraHealth(stateDir, { now })
  assert.equal(infra2.diagnostics_alerts.length, 0)
})
