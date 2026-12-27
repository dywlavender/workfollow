import test from 'node:test'
import assert from 'node:assert/strict'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { tmpdir } from 'node:os'
import { writeJson } from '../config.mjs'
import { buildTeamMirrorPlans, scanKnowledgeMirrorDocs, syncKbMirror } from '../sync-kb-mirror.mjs'

test('scanKnowledgeMirrorDocs separates business KB vs generic skills, skips private/script dirs, and syncKbMirror deduplicates by digest', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'wf-kb-mirror-test-'))
  t.after(() => rmSync(dir, { recursive: true, force: true }))

  const skillsRoot = join(dir, 'skills')
  const bizSkill = join(skillsRoot, 'loan-knowledge')
  const bizSkill2 = join(skillsRoot, 'pay-knowledge')
  const genericSkill = join(skillsRoot, 'knowledge-code-review')

  mkdirSync(join(bizSkill, 'business', 'repay'), { recursive: true })
  mkdirSync(join(bizSkill, '_research'), { recursive: true })
  mkdirSync(join(bizSkill2, 'business'), { recursive: true })
  mkdirSync(join(genericSkill, 'references'), { recursive: true })
  mkdirSync(join(genericSkill, 'scripts'), { recursive: true })

  writeFileSync(join(bizSkill, 'SKILL.md'), '---\nname: loan-knowledge\n---\n\n# 贷款系统知识\n')
  writeFileSync(join(bizSkill, 'architecture.md'), '# 贷款系统架构\n\n详见 [提前结清](business/repay/提前结清.md)\n')
  writeFileSync(join(bizSkill, 'business', 'repay', '提前结清.md'), '# 提前结清\n\n规则正文\n')
  writeFileSync(join(bizSkill, '_research', 'draft.md'), '# 忽略草稿\n')
  writeFileSync(join(bizSkill2, 'SKILL.md'), '# 支付系统知识\n')
  writeFileSync(join(bizSkill2, 'business', '退款.md'), '# 退款链路\n')
  writeFileSync(join(genericSkill, 'SKILL.md'), '---\nname: knowledge-code-review\n---\n\n# 增量代码评审\n')
  writeFileSync(join(genericSkill, 'references', 'PRODUCTION-CHECKLIST.md'), '# 生产核查清单\n')
  writeFileSync(join(genericSkill, 'scripts', 'helper.md'), '# 脚本说明应忽略\n')

  const scanned = scanKnowledgeMirrorDocs([skillsRoot])
  assert.equal(scanned.businessDocs.length, 5)
  assert.equal(scanned.skillDocs.length, 2)
  assert.ok(scanned.businessDocs.some((d) => d.title === '[repay] 提前结清'))
  assert.ok(!scanned.businessDocs.some((d) => d.relative_path.includes('_research')))
  assert.ok(!scanned.skillDocs.some((d) => d.relative_path.includes('scripts')))

  const bridgePath = join(dir, 'bridge.json')
  writeJson(bridgePath, {
    internal_token: 'synthetic-internal-token-123456',
    custom_skill_dirs: [skillsRoot],
  })

  const config = {
    bridgePath,
    stateDir: join(dir, 'state'),
    workfollowUrl: 'http://wf.example.test',
    targets: [],
    kbMirror: {
      enabled: true,
      businessCategoryName: '知识底座 · 业务文档',
      skillCategoryName: '知识底座 · 通用 Skill',
      includeGenericSkills: true,
      genericSkillsTeamIds: [],
      teams: [
        { teamId: 'team-loan', businessSkills: ['loan-knowledge'], includeGenericSkills: true },
        { teamId: 'team-pay', businessSkills: ['pay-knowledge'], includeGenericSkills: false },
      ],
    },
  }

  const plans = buildTeamMirrorPlans(config, scanned)
  assert.equal(plans.length, 2)
  assert.equal(plans[0].teamId, 'team-loan')
  assert.equal(plans[0].docs.length, 5) // 3 loan business + 2 generic skills
  assert.equal(plans[1].teamId, 'team-pay')
  assert.equal(plans[1].docs.length, 2) // 2 pay business only

  const sent = []
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    assert.equal(url, 'http://wf.example.test/api/dsh/kb-mirror/sync')
    const body = JSON.parse(options.body)
    sent.push(body)
    return Response.json({
      ok: true,
      teams: [{ team_id: body.team_ids[0], created: body.docs.length, updated: 0, unchanged: 0, archived: 0 }],
    })
  })

  const first = await syncKbMirror(config)
  assert.equal(first.skipped, false)
  assert.equal(sent.length, 2)

  // Second call without any file change skips HTTP via local digest cache
  const second = await syncKbMirror(config)
  assert.equal(sent.length, 2)
  assert.equal(second.teams.every((x) => x.skipped), true)

  // Modify a loan doc -> ONLY team-loan resyncs!
  writeFileSync(join(bizSkill, 'architecture.md'), '# 贷款系统架构\n\n新增一条不变量。\n')
  await syncKbMirror(config)
  assert.equal(sent.length, 3)
  assert.deepEqual(sent[2].team_ids, ['team-loan'])
})
