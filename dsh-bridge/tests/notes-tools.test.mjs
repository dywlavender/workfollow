import assert from 'node:assert/strict'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import { readJson, writeJson } from '../automation/config.mjs'
import { isAdminToolAllowed, MEMBER_CHAT_TOOLS, PATROL_ALLOWED_TOOLS } from '../workfollow-authz.mjs'
import {
  kbSyncPrompt,
  kbSyncStatePath,
  kbSyncTools,
  kbSyncWorker,
  NOTE_QUERY_TOOLS,
  registerNoteTools,
} from '../workfollow-notes-tools.mjs'
import { planFor } from '../workfollow-task-control.mjs'

test('note tools are enabled in member chat and strictly excluded from automated code review patrols', () => {
  for (const tool of NOTE_QUERY_TOOLS) {
    assert.equal(MEMBER_CHAT_TOOLS.has(tool), true, `${tool} should be in MEMBER_CHAT_TOOLS`)
    assert.equal(PATROL_ALLOWED_TOOLS.has(tool), false, `${tool} must NOT be in PATROL_ALLOWED_TOOLS`)
  }
  for (const tool of kbSyncTools) {
    assert.equal(PATROL_ALLOWED_TOOLS.has(tool), true)
    assert.equal(MEMBER_CHAT_TOOLS.has(tool), false)
    assert.equal(isAdminToolAllowed(tool), false)
  }
  assert.equal(kbSyncPrompt('【知识吸收】增量拉取团队知识库'), true)
  assert.equal(kbSyncPrompt('【知识评估】周报'), false)
  const plan = planFor('【知识吸收】调用 wf_collect_team_kb_updates')
  assert.equal(plan.kind, 'kb_sync')
  assert.equal(plan.tools, kbSyncTools)
})

test('registerNoteTools binds logged-in user_id and rejects scheduled/subagent sessions', async (t) => {
  const registered = new Map()
  const ctx = {
    tools: {
      register(def) {
        registered.set(def.name, def)
        return () => registered.delete(def.name)
      },
    },
  }
  const calls = []
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    const token = options.headers['X-WF-Internal-Token'] ?? options.headers['x-wf-internal-token']
    calls.push({ url, body: JSON.parse(options.body), token })
    return Response.json({ ok: true, items: [], total: 0 })
  })

  const dispose = registerNoteTools(
    ctx,
    { workfollowUrl: 'http://wf.example.test', internalToken: 'tok-1', reportPublicUrl: '' },
    (sid) => (sid === 'chat-1' ? 'user-alice' : undefined),
  )
  t.after(dispose)

  assert.deepEqual([...registered.keys()].sort(), ['wf_list_notes', 'wf_read_note', 'wf_search_notes'])

  await registered.get('wf_search_notes').execute(
    { query: '提前结清', scope: 'all' },
    { agent: { session: { id: 'chat-1', header: {} } }, signal: AbortSignal.timeout(5000) },
  )
  assert.equal(calls.length, 1)
  assert.equal(calls[0].url, 'http://wf.example.test/api/dsh/notes/search')
  assert.equal(calls[0].token, 'tok-1')
  assert.equal(calls[0].body.user_id, 'user-alice')
  assert.equal(calls[0].body.query, '提前结清')

  await assert.rejects(
    () => registered.get('wf_search_notes').execute(
      { query: 'test' },
      { agent: { session: { id: 'scheduled-1', header: {} } }, signal: AbortSignal.timeout(5000) },
    ),
    /仅支持在本人对话会话/,
  )
})

test('kbSyncWorker deduplicates unchanged team notes by content_hash and advances cursor only after publish', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'wf-kb-sync-test-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))
  const bridgePath = join(dir, 'bridge.json')
  writeJson(bridgePath, {
    internal_token: 'sync-tok',
    workfollow_api_url: 'http://wf.example.test',
    state_dir: dir,
    kb_eval: { target_usernames: ['admin'] },
  })
  const prevEnv = process.env.WF_DSH_BRIDGE_CONFIG
  process.env.WF_DSH_BRIDGE_CONFIG = bridgePath
  t.after(() => {
    if (prevEnv === undefined) delete process.env.WF_DSH_BRIDGE_CONFIG
    else process.env.WF_DSH_BRIDGE_CONFIG = prevEnv
  })

  let publishedRequests = []
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    const body = JSON.parse(options.body)
    if (url.endsWith('/api/dsh/notes/team-updates')) {
      return Response.json({
        ok: true,
        since: '2026-12-12T00:00:00',
        notes: [
          { note_id: 'n1', title: '规则A', content_hash: 'hash-a1', updated_at: '2026-12-25T10:00:00', markdown: 'body' },
        ],
        review_conventions: [
          { issue_id: 'i1', title: '未验签', decision_reason: 'FRAMEWORK_GUARD', decision_note: '网关兜底' },
        ],
        data_notice: 'data only',
      })
    }
    if (url.endsWith('/api/dsh/reports/admin-audit')) {
      publishedRequests.push(body)
      return Response.json({ ok: true, published: [{ note_id: 'audit-1', deduplicated: false }] })
    }
    throw new Error(`unexpected url ${url}`)
  })

  // 1. First collect returns 1 note + 1 convention, does NOT persist cursor yet.
  const first = await kbSyncWorker('wf_collect_team_kb_updates', { days: 14 })
  assert.equal(first.ok, true)
  assert.equal(first.sessions, 2)
  assert.equal(first.new_or_updated_notes, 1)
  assert.equal(first.new_conventions, 1)
  assert.equal(readJson(kbSyncStatePath(dir), null), null)

  // 2. Publish proposal sends to ROOT folder 知识底座更新建议 and commits cursor.
  const pub = await kbSyncWorker('wf_publish_kb_sync_proposal', {
    markdown: '## 建议合入\n- 规则A',
    has_findings: true,
    date: first.date,
    pending_cursor: first.pending_cursor,
    cursor_digest: 'abc123',
  })
  assert.equal(pub.ok, true)
  assert.equal(pub.recipients, 1)
  assert.equal(publishedRequests[0].folder_name, '知识底座更新建议')
  assert.deepEqual(publishedRequests[0].target_usernames, ['admin'])

  // 3. Second collect with identical content_hash skips both unchanged note & convention!
  const second = await kbSyncWorker('wf_collect_team_kb_updates', { days: 14 })
  assert.equal(second.sessions, 0)
  assert.equal(second.skipped_unchanged_notes, 1)
  assert.equal(second.new_conventions, 0)
})
