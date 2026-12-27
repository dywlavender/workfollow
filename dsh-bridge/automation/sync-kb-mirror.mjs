import { createHash } from 'node:crypto'
import { existsSync, readdirSync, readFileSync } from 'node:fs'
import { basename, dirname, join, resolve } from 'node:path'
import { isMain, loadConfig, logger, parseOptions, readJson, reportHeaders, writeJson } from './config.mjs'
import { loadBridge, postJson } from './dsh-client.mjs'
import { mergeTeamIds } from './report-delivery.mjs'

const SKIP_DIRS = new Set(['_research', '__pycache__', 'node_modules', 'scripts', 'tests', '__tests__', 'evals'])
const FRONT_MATTER_RE = /^\uFEFF?---\r?\n[\s\S]*?\r?\n(?:---|\.\.\.)(?:\r?\n|$)/
const H1_RE = /^\s*#\s+(.+?)\s*#*\s*$/m

function visibleEntry(name) {
  return Boolean(name) && !name.startsWith('.') && !name.startsWith('_')
}

export function kbMirrorStatePath(config) {
  return join(config.stateDir, 'kb-mirror-state.json')
}

function extractH1(markdown) {
  const body = String(markdown || '').replace(FRONT_MATTER_RE, '')
  const match = H1_RE.exec(body)
  return match ? match[1].trim() : ''
}

function buildDocTitle(kind, skillName, relWithinSkill, markdown) {
  const h1 = extractH1(markdown)
  const cleanRel = relWithinSkill.replaceAll('\\', '/')
  const baseName = basename(cleanRel, '.md')
  if (kind === 'business') {
    if (cleanRel === 'SKILL.md') return `[业务入口] ${h1 || skillName}`.slice(0, 200)
    if (cleanRel === 'architecture.md') return `[架构总览] ${h1 || '架构与公共机制'}`.slice(0, 200)
    const parts = cleanRel.split('/')
    if (parts[0] === 'business' && parts.length > 2) {
      const domain = parts.slice(1, -1).join('/')
      return `[${domain}] ${h1 || baseName}`.slice(0, 200)
    }
    return (h1 || baseName).slice(0, 200)
  }
  if (cleanRel === 'SKILL.md') return `[Skill] ${skillName}${h1 ? ` · ${h1}` : ''}`.slice(0, 200)
  return `[Skill细则] ${skillName} · ${h1 || baseName}`.slice(0, 200)
}

function collectMarkdownFiles(dir, prefix = '', out = []) {
  let entries = []
  try {
    entries = readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))
  } catch {
    return out
  }
  for (const item of entries) {
    if (!visibleEntry(item.name) || item.isSymbolicLink()) continue
    const rel = prefix ? `${prefix}/${item.name}` : item.name
    const full = join(dir, item.name)
    if (item.isDirectory()) {
      if (SKIP_DIRS.has(item.name)) continue
      collectMarkdownFiles(full, rel, out)
    } else if (item.isFile() && /\.md$/i.test(item.name)) {
      out.push({ rel, full })
    }
  }
  return out
}

export function discoverSkillDirectories(skillDirs = []) {
  const found = []
  const seen = new Set()
  const add = (dir) => {
    const abs = resolve(dir)
    if (seen.has(abs) || !existsSync(join(abs, 'SKILL.md'))) return
    seen.add(abs)
    const name = basename(abs)
    const kind = /-knowledge$/i.test(name) ? 'business' : 'skill'
    found.push({ name, kind, dir: abs })
  }

  for (const raw of skillDirs) {
    if (typeof raw !== 'string' || !raw.trim() || !existsSync(raw)) continue
    const abs = resolve(raw)
    if (existsSync(join(abs, 'SKILL.md'))) {
      add(abs)
      continue
    }
    let entries = []
    try {
      entries = readdirSync(abs, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))
    } catch {
      continue
    }
    for (const item of entries) {
      if (!item.isDirectory() || !visibleEntry(item.name) || item.isSymbolicLink()) continue
      add(join(abs, item.name))
    }
  }
  return found.sort((a, b) => a.kind.localeCompare(b.kind) || a.name.localeCompare(b.name))
}

export function scanKnowledgeMirrorDocs(skillDirs = [], options = {}) {
  const businessCategoryName = options.businessCategoryName || '知识底座 · 业务文档'
  const skillCategoryName = options.skillCategoryName || '知识底座 · 通用 Skill'
  const skills = discoverSkillDirectories(skillDirs)
  const businessDocs = []
  const skillDocs = []

  for (const skill of skills) {
    const files = collectMarkdownFiles(skill.dir)
    for (const file of files) {
      if (skill.kind === 'skill' && file.rel !== 'SKILL.md' && !file.rel.startsWith('references/')) continue
      let markdown = ''
      try {
        markdown = readFileSync(file.full, 'utf8')
      } catch {
        continue
      }
      if (!markdown.trim()) continue
      const relativePath = `${skill.name}/${file.rel}`
      const doc = {
        skillName: skill.name,
        mirror_key: `${skill.kind}:${relativePath}`,
        relative_path: relativePath,
        kind: skill.kind,
        category_name: skill.kind === 'business' ? businessCategoryName : skillCategoryName,
        title: buildDocTitle(skill.kind, skill.name, file.rel, markdown),
        markdown,
        tags: [skill.name],
      }
      if (skill.kind === 'business') businessDocs.push(doc)
      else skillDocs.push(doc)
    }
  }
  return { skills, businessDocs, skillDocs }
}

export function buildTeamMirrorPlans(config, scanned) {
  const mirrorCfg = config.kbMirror ?? {}
  const plans = new Map()
  const addPlan = (teamId, businessFilter, includeGeneric) => {
    const selectedBusiness = businessFilter === null
      ? scanned.businessDocs
      : scanned.businessDocs.filter((d) => businessFilter.includes(d.skillName))
    const selectedSkills = includeGeneric ? scanned.skillDocs : []
    const syncedCategories = []
    if (businessFilter === null || businessFilter.length > 0) {
      syncedCategories.push(mirrorCfg.businessCategoryName || '知识底座 · 业务文档')
    }
    if (includeGeneric) {
      syncedCategories.push(mirrorCfg.skillCategoryName || '知识底座 · 通用 Skill')
    }
    const docs = [...selectedBusiness, ...selectedSkills].map(({ skillName: _ignored, ...rest }) => rest)
    plans.set(teamId, { teamId, syncedCategories, docs })
  }

  if (Array.isArray(mirrorCfg.teams) && mirrorCfg.teams.length) {
    for (const entry of mirrorCfg.teams) {
      const includeGeneric = entry.includeGenericSkills ?? (mirrorCfg.includeGenericSkills !== false)
      addPlan(entry.teamId, entry.businessSkills, includeGeneric)
    }
    if (mirrorCfg.includeGenericSkills !== false) {
      for (const teamId of mirrorCfg.genericSkillsTeamIds ?? []) {
        if (!plans.has(teamId)) addPlan(teamId, [], true)
      }
    }
    return [...plans.values()]
  }

  const fallbackTeams = mirrorCfg.genericSkillsTeamIds?.length
    ? mirrorCfg.genericSkillsTeamIds
    : mergeTeamIds(config.targets ?? [])
  for (const teamId of fallbackTeams) {
    addPlan(teamId, null, mirrorCfg.includeGenericSkills !== false)
  }
  return [...plans.values()]
}

function planFingerprint(plan) {
  const h = createHash('sha256')
  h.update(JSON.stringify(plan.syncedCategories))
  for (const doc of plan.docs) {
    h.update('\0')
    h.update(doc.mirror_key)
    h.update('\0')
    h.update(doc.category_name)
    h.update('\0')
    h.update(doc.title)
    h.update('\0')
    h.update(doc.markdown)
  }
  return h.digest('hex')
}

export async function syncKbMirror(config, { dryRun = false, force = false, signal, log = () => {} } = {}) {
  const mirrorCfg = config.kbMirror ?? {}
  if (!mirrorCfg.enabled && !force) {
    return { skipped: true, reason: 'disabled', teams: [] }
  }
  const { bridge, internalToken } = loadBridge(config)
  const configDir = dirname(config.bridgePath)
  const skillDirs = (bridge.custom_skill_dirs ?? []).filter(Boolean).map((d) => resolve(configDir, d))
  const scanned = scanKnowledgeMirrorDocs(skillDirs, mirrorCfg)
  const plans = buildTeamMirrorPlans(config, scanned)
  if (!plans.length) {
    log('知识底座镜像同步：未配置目标团队，已跳过')
    return { skipped: true, reason: 'no_target_teams', teams: [] }
  }

  const state = dryRun ? {} : readJson(kbMirrorStatePath(config), {})
  const publicUrl = process.env.WF_DSH_PUBLIC_URL || bridge.public_url
  const results = []

  for (const plan of plans) {
    signal?.throwIfAborted?.()
    const digest = planFingerprint(plan)
    if (!force && !dryRun && state[plan.teamId]?.digest === digest) {
      results.push({ team_id: plan.teamId, skipped: true, doc_count: plan.docs.length })
      continue
    }
    if (dryRun) {
      log(`[dry-run] 团队 ${plan.teamId} 待同步镜像文档 ${plan.docs.length} 篇（分类：${plan.syncedCategories.join('、')}）`)
      results.push({ team_id: plan.teamId, dry_run: true, doc_count: plan.docs.length })
      continue
    }
    const timeout = AbortSignal.timeout(60_000)
    const { status, body } = await postJson(
      `${config.workfollowUrl}/api/dsh/kb-mirror/sync`,
      {
        team_ids: [plan.teamId],
        full_sync: true,
        synced_categories: plan.syncedCategories,
        docs: plan.docs,
      },
      reportHeaders(internalToken, publicUrl),
      signal ? AbortSignal.any([signal, timeout]) : timeout,
      'WorkFollow 知识底座镜像同步',
    )
    if (status !== 200 || body?.ok !== true) {
      throw new Error(`团队 ${plan.teamId} 知识底座镜像同步未确认`)
    }
    const teamResult = body.teams?.[0] ?? { team_id: plan.teamId }
    state[plan.teamId] = { digest, doc_count: plan.docs.length, updated_at: new Date().toISOString() }
    writeJson(kbMirrorStatePath(config), state)
    log(
      `知识底座镜像已同步至团队 ${teamResult.team_name || plan.teamId}：新增 ${teamResult.created ?? 0}，更新 ${teamResult.updated ?? 0}，未变 ${teamResult.unchanged ?? 0}，归档 ${teamResult.archived ?? 0}`,
    )
    results.push(teamResult)
  }

  return { skipped: false, teams: results }
}

if (isMain(import.meta.url)) {
  let exitCode = 0
  try {
    const options = parseOptions(process.argv.slice(2), true)
    if (options.help) {
      console.log('用法：node sync-kb-mirror.mjs [--config 文件] [--dry-run] [--force]')
    } else {
      const config = loadConfig(options.configPath)
      const log = logger(config, 'kb-mirror', options.dryRun)
      await syncKbMirror(config, { dryRun: options.dryRun, force: options.force ?? true, log })
    }
  } catch (error) {
    console.error(`[sync-kb-mirror] ${error.message}`)
    exitCode = 1
  } finally {
    process.exit(exitCode)
  }
}
