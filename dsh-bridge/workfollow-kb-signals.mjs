import { spawnSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { basename, dirname, isAbsolute, join, relative, resolve } from 'node:path'

const CODE_EXT = '(?:java|kt|py|go|rs|vue|tsx?|jsx?|sql|xml|ya?ml|properties|cs|cpp|c|h|sh)'
const FILE_ANCHOR_RE = new RegExp(
  '(?:`([^`\\r\\n]+?\\.' + CODE_EXT + '(?:#[A-Za-z0-9_.-]+)?(?::L?\\d+(?:-L?\\d+)?)?)`|(?<![A-Za-z0-9_./-])([A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+\\.' + CODE_EXT + '(?:#[A-Za-z0-9_.-]+)?))',
  'gi',
)
const CATEGORY_RULES = [
  ['渠道安全', /渠道安全|越权|IDOR|验签|重放|防刷|脱敏|明文|注入|状态机绕过|鉴权/i],
  ['需求漏实现', /漏实现|未实现|部分实现|与需求不符|需求追溯/i],
  ['批量风险', /批量风险|放量|雪崩|积压|限流|并发|锁表|压测/i],
  ['常见坑', /常见坑|踩坑|历史坑|重演|Watchdog|主从|静默跳过/i],
  ['隐性规格', /隐性规格|排序|分页|ORDER BY|命名|跨零点|日切|精度|舍入|逻辑删除|空条件|编码|换行/i],
]
const SEVERITY_RULES = [
  ['P0', /\bP0\b|CRITICAL|阻断|严重|高危/i],
  ['P1', /\bP1\b|\bHIGH\b|重要|中危/i],
  ['P2', /\bP2\b|\bMEDIUM\b|\bLOW\b|低危|提示/i],
]

const MAX_STORED_FINDINGS = 1000
const RETENTION_MS = 60 * 24 * 3600 * 1000
const DEFAULT_EXPIRE_DAYS = 14
const MAX_ISSUES_PER_SKILL = 40

function cleanText(value) {
  return String(value ?? '')
    .replace(/[\r\n]+/g, ' ')
    .replace(/(?:Bearer\s+|password=|pwd=|token=|secret=|api_key=)\S+/gi, '[REDACTED]')
    .trim()
}

function readJsonSafe(filePath, fallback) {
  try {
    return JSON.parse(readFileSync(filePath, 'utf8'))
  } catch {
    return fallback
  }
}

function writePrivateJson(filePath, data) {
  mkdirSync(dirname(filePath), { recursive: true, mode: 0o700 })
  writeFileSync(filePath, JSON.stringify(data, null, 2) + '\n', { mode: 0o600 })
}

export function kbAnchorStatePath(stateDir) {
  return join(stateDir, 'kb-anchor-check.json')
}

export function kbSemanticDriftPath(stateDir) {
  return join(stateDir, 'kb-semantic-drift.json')
}

export function infraAlertsPath(stateDir) {
  return join(stateDir, 'infra-alerts.json')
}

export function reviewOutcomesPath(stateDir) {
  return join(stateDir, 'review-outcomes.json')
}

export function findKbCheckScript(bridge = {}, configDir = '.') {
  const candidates = []
  const diag = bridge.diagnostics ?? {}
  if (typeof diag.kb_check_path === 'string' && diag.kb_check_path.trim()) {
    candidates.push(resolve(configDir, diag.kb_check_path.trim()))
  }
  if (typeof diag.script_path === 'string' && diag.script_path.trim()) {
    const scriptDir = dirname(resolve(configDir, diag.script_path.trim()))
    candidates.push(resolve(scriptDir, '..', '..', '..', '..', 'kb_check.py'))
    candidates.push(resolve(scriptDir, '..', '..', 'kb_check.py'))
  }
  for (const raw of bridge.custom_skill_dirs ?? []) {
    if (typeof raw !== 'string' || !raw.trim()) continue
    const dir = resolve(configDir, raw.trim())
    candidates.push(join(dir, 'kb_check.py'))
    candidates.push(resolve(dir, '..', 'kb_check.py'))
    candidates.push(resolve(dir, '..', '..', 'kb_check.py'))
  }
  for (const candidate of candidates) {
    if (existsSync(candidate)) return candidate
  }
  return null
}

export function discoverBusinessSkills(skillDirs = []) {
  const found = []
  const seen = new Set()
  const add = (dir) => {
    const abs = resolve(dir)
    if (seen.has(abs)) return
    const name = basename(abs)
    if (/-knowledge$/i.test(name) && existsSync(join(abs, 'SKILL.md'))) {
      seen.add(abs)
      found.push({ name, dir: abs })
    }
  }
  for (const raw of skillDirs) {
    if (typeof raw !== 'string' || !raw.trim() || !existsSync(raw)) continue
    const dir = resolve(raw)
    if (existsSync(join(dir, 'SKILL.md'))) {
      add(dir)
      continue
    }
    let entries = []
    try {
      entries = readdirSync(dir, { withFileTypes: true })
    } catch {
      continue
    }
    for (const item of entries) {
      if (item.isDirectory() && !item.name.startsWith('.') && !item.name.startsWith('_')) {
        add(join(dir, item.name))
      }
    }
  }
  return found.sort((a, b) => a.name.localeCompare(b.name))
}

export function runKbAnchorCheck({ stateDir, envCode, appsRoot, bridge = {}, configDir = '.', pythonBin, timeoutMs = 15000 } = {}) {
  const checkedAt = new Date().toISOString()
  if (!appsRoot || !existsSync(appsRoot)) {
    return { status: 'skipped', reason: 'apps_root_missing', checked_at: checkedAt, env_code: envCode ?? null, total_issues: 0, skills: [] }
  }
  const skillDirs = (bridge.custom_skill_dirs ?? []).filter(Boolean).map((d) => resolve(configDir, d))
  const businessSkills = discoverBusinessSkills(skillDirs)
  if (!businessSkills.length) {
    return { status: 'skipped', reason: 'no_business_knowledge_skill', checked_at: checkedAt, env_code: envCode ?? null, total_issues: 0, skills: [] }
  }
  const script = findKbCheckScript(bridge, configDir)
  if (!script) {
    return { status: 'skipped', reason: 'kb_check_not_found', checked_at: checkedAt, env_code: envCode ?? null, total_issues: 0, skills: [] }
  }
  const bin = pythonBin || bridge.diagnostics?.python_bin || (process.platform === 'win32' ? 'python' : 'python3')
  const extraArgs = Array.isArray(bridge.diagnostics?.python_args) ? bridge.diagnostics.python_args.filter((x) => typeof x === 'string' && x) : []

  const results = []
  let totalIssues = 0
  let totalUnverified = 0
  let totalBloatWarnings = 0
  let errors = 0

  for (const { name, dir } of businessSkills) {
    const proc = spawnSync(bin, [...extraArgs, '-B', script, '--skill', dir, '--apps', appsRoot, '--json', 'check'], {
      encoding: 'utf8',
      timeout: timeoutMs,
      windowsHide: true,
      maxBuffer: 2 * 1024 * 1024,
    })
    if (proc.error || (proc.status !== 0 && proc.status !== 1)) {
      errors++
      results.push({
        skill: name,
        status: 'error',
        error: cleanText(proc.error?.message || proc.stderr || `exit ${proc.status ?? 'null'}`).slice(0, 200),
        issues_count: 0,
        issues: [],
      })
      continue
    }
    let parsed
    try {
      parsed = JSON.parse(proc.stdout)
    } catch {
      errors++
      results.push({ skill: name, status: 'error', error: 'invalid_json_output', issues_count: 0, issues: [] })
      continue
    }
    const rawIssues = Array.isArray(parsed.issues) ? parsed.issues : []
    const rawBloat = Array.isArray(parsed.bloat_warnings) ? parsed.bloat_warnings : []
    totalIssues += rawIssues.length
    totalUnverified += Number(parsed.unverified_count ?? 0)
    totalBloatWarnings += rawBloat.length
    results.push({
      skill: name,
      status: rawIssues.length ? 'issues' : 'ok',
      checked_docs: Number(parsed.checked_docs ?? 0),
      checked_links: Number(parsed.checked_links ?? 0),
      checked_anchors: Number(parsed.checked_anchors ?? 0),
      unverified_count: Number(parsed.unverified_count ?? 0),
      unanchored_business_docs: Array.isArray(parsed.unanchored_business_docs) ? parsed.unanchored_business_docs.slice(0, 20) : [],
      bloat_warnings_count: rawBloat.length,
      bloat_warnings: rawBloat.slice(0, MAX_ISSUES_PER_SKILL).map((item) => ({
        doc: String(item.doc ?? ''),
        line: Number(item.line ?? 0),
        kind: String(item.kind ?? ''),
        detail: cleanText(item.detail).slice(0, 240),
      })),
      issues_count: rawIssues.length,
      issues: rawIssues.slice(0, MAX_ISSUES_PER_SKILL).map((item) => ({
        doc: String(item.doc ?? ''),
        line: Number(item.line ?? 0),
        kind: String(item.kind ?? ''),
        detail: cleanText(item.detail).slice(0, 240),
      })),
    })
  }

  const snapshot = {
    status: errors && !totalIssues ? 'error' : totalIssues ? 'issues' : 'ok',
    checked_at: checkedAt,
    env_code: envCode ?? null,
    total_issues: totalIssues,
    total_unverified: totalUnverified,
    total_bloat_warnings: totalBloatWarnings,
    skills: results,
  }
  if (stateDir) writePrivateJson(kbAnchorStatePath(stateDir), snapshot)
  return snapshot
}

export function loadKbAnchorCheck(stateDir) {
  if (!stateDir) return null
  return readJsonSafe(kbAnchorStatePath(stateDir), null)
}

function classify(text, rules, fallback) {
  for (const [label, regex] of rules) {
    if (regex.test(text)) return label
  }
  return fallback
}

function splitRepoAndFile(rawPath, repoNames) {
  const clean = rawPath.replaceAll('\\', '/').replace(/^\.\//, '').replace(/:L?\d+(?:-L?\d+)?$/i, '')
  const [pathPart, symbolPart] = clean.split('#')
  if (!pathPart || pathPart.includes('..') || pathPart.startsWith('/')) return null
  const ordered = [...repoNames].sort((a, b) => b.length - a.length)
  for (const repo of ordered) {
    if (pathPart.startsWith(repo + '/')) {
      return { repo, file: pathPart.slice(repo.length + 1), symbol: symbolPart || null }
    }
  }
  if (repoNames.length === 1) {
    return { repo: repoNames[0], file: pathPart, symbol: symbolPart || null }
  }
  const slash = pathPart.indexOf('/')
  if (slash > 0) {
    const head = pathPart.slice(0, slash)
    if (repoNames.includes(head)) return { repo: head, file: pathPart.slice(slash + 1), symbol: symbolPart || null }
  }
  return null
}

function isNoiseLine(line) {
  return /^\s*[-*]?\s*(?:评审采纳回填|评审人|AI 输出条目总数|人工补充|边界声明|需同步核对的知识文档|受影响的业务文档)/i.test(line)
}

export function extractReviewFindings(markdown, context = {}) {
  if (typeof markdown !== 'string' || !markdown.trim()) return []
  const repoCommits = context.repoCommits ?? {}
  const repoNames = Object.keys(repoCommits)
  if (!repoNames.length) return []
  const envCode = context.envCode ?? ''
  const branch = context.branch ?? null
  const reportedAt = context.reportedAt ?? new Date().toISOString()

  const findings = []
  const seen = new Set()
  let sectionTitle = ''
  let inFence = false
  let inFeedbackBlock = false

  for (const rawLine of markdown.split(/\r?\n/)) {
    if (/^\s*```/.test(rawLine)) {
      inFence = !inFence
      continue
    }
    if (inFence) continue
    if (/^#{1,6}\s+/.test(rawLine)) {
      sectionTitle = rawLine.replace(/^#{1,6}\s+/, '').trim()
      inFeedbackBlock = /评审采纳回填|证据闸门拦截|已排除|正常项|无问题|知识文档/i.test(sectionTitle)
    }
    if (inFeedbackBlock || isNoiseLine(rawLine)) continue

    FILE_ANCHOR_RE.lastIndex = 0
    let match
    while ((match = FILE_ANCHOR_RE.exec(rawLine)) !== null) {
      const token = (match[1] || match[2] || '').trim()
      const parsed = splitRepoAndFile(token, repoNames)
      if (!parsed || !parsed.file) continue
      const reportedCommit = repoCommits[parsed.repo]
      if (!reportedCommit) continue
      const contextText = `${sectionTitle} ${rawLine}`
      const category = classify(contextText, CATEGORY_RULES, '其他')
      const severity = classify(contextText, SEVERITY_RULES, 'P2')
      const dedupeKey = `${parsed.repo}:${parsed.file}:${parsed.symbol || category}`.toLowerCase()
      if (seen.has(dedupeKey)) continue
      seen.add(dedupeKey)
      const id = createHash('sha256')
        .update([envCode, branch ?? '', parsed.repo, parsed.file, parsed.symbol ?? '', reportedCommit, reportedAt].join('|'))
        .digest('hex')
        .slice(0, 16)
      findings.push({
        id,
        env_code: envCode,
        branch,
        repo: parsed.repo,
        file: parsed.file,
        symbol: parsed.symbol,
        category,
        severity,
        title: cleanText(sectionTitle || rawLine).slice(0, 100),
        reported_at: reportedAt,
        reported_commit: reportedCommit,
        status: 'open',
        resolved_at: null,
        resolved_commit: null,
        followup_commits: 0,
      })
      if (findings.length >= 50) return findings
    }
  }
  return findings
}

function pruneOldFindings(list, nowMs) {
  return list
    .filter((item) => {
      const ts = Date.parse(item?.reported_at ?? '')
      return Number.isFinite(ts) && nowMs - ts <= RETENTION_MS
    })
    .slice(-MAX_STORED_FINDINGS)
}

export function recordReviewFindings(stateDir, findings, { now = new Date() } = {}) {
  if (!stateDir || !Array.isArray(findings) || !findings.length) return { recorded: 0, total: 0 }
  const filePath = reviewOutcomesPath(stateDir)
  const existing = readJsonSafe(filePath, { findings: [] })
  const list = Array.isArray(existing?.findings) ? existing.findings : []
  const existingIds = new Set(list.map((item) => item.id))
  const existingOpenKeys = new Set(
    list
      .filter((item) => item.status === 'open')
      .map((item) => `${item.env_code}|${item.branch ?? ''}|${item.repo}|${item.file}|${item.symbol ?? ''}`.toLowerCase()),
  )
  let recorded = 0
  for (const item of findings) {
    const openKey = `${item.env_code}|${item.branch ?? ''}|${item.repo}|${item.file}|${item.symbol ?? ''}`.toLowerCase()
    if (existingIds.has(item.id) || existingOpenKeys.has(openKey)) continue
    list.push(item)
    existingIds.add(item.id)
    existingOpenKeys.add(openKey)
    recorded++
  }
  const pruned = pruneOldFindings(list, now.getTime())
  writePrivateJson(filePath, { updated_at: now.toISOString(), findings: pruned })
  return { recorded, total: pruned.length }
}

function gitFollowupCommits(repoPath, baseCommit, targetRef) {
  const proc = spawnSync('git', ['-C', repoPath, 'log', '--format=COMMIT:%H', '--name-only', '-n', '200', `${baseCommit}..${targetRef}`], {
    encoding: 'utf8',
    timeout: 10000,
    windowsHide: true,
    maxBuffer: 2 * 1024 * 1024,
  })
  if (proc.error || proc.status !== 0) return null
  const commits = []
  let current = null
  for (const line of proc.stdout.split(/\r?\n/)) {
    const trimmed = line.trim()
    if (!trimmed) continue
    if (trimmed.startsWith('COMMIT:')) {
      current = { sha: trimmed.slice(7), files: new Set() }
      commits.push(current)
    } else if (current) {
      current.files.add(trimmed.replaceAll('\\', '/'))
    }
  }
  return commits
}

export function evaluateFollowupFixes(stateDir, targets = [], { now = new Date(), expireDays = DEFAULT_EXPIRE_DAYS } = {}) {
  if (!stateDir) return { checked: 0, resolved: 0, expired: 0 }
  const filePath = reviewOutcomesPath(stateDir)
  const stored = readJsonSafe(filePath, null)
  if (!stored || !Array.isArray(stored.findings) || !stored.findings.length) return { checked: 0, resolved: 0, expired: 0 }

  const targetByRepo = new Map()
  for (const t of targets) {
    if (t?.id && t?.path) targetByRepo.set(t.id, t)
    if (t?.path) targetByRepo.set(basename(t.path), t)
  }

  const nowMs = now.getTime()
  const expireMs = expireDays * 24 * 3600 * 1000
  const cache = new Map()
  let checked = 0
  let resolved = 0
  let expired = 0
  let dirty = false

  for (const item of stored.findings) {
    if (item.status !== 'open') continue
    const target = targetByRepo.get(item.repo)
    if (!target || !existsSync(target.path)) continue
    checked++
    const remote = target.remote || 'origin'
    const ref = item.branch ? `refs/remotes/${remote}/${item.branch}` : 'HEAD'
    const cacheKey = `${target.path}|${item.reported_commit}|${ref}`
    if (!cache.has(cacheKey)) {
      cache.set(cacheKey, gitFollowupCommits(target.path, item.reported_commit, ref) ?? gitFollowupCommits(target.path, item.reported_commit, 'HEAD'))
    }
    const commits = cache.get(cacheKey)
    if (commits) {
      if (commits.length !== item.followup_commits) {
        item.followup_commits = commits.length
        dirty = true
      }
      const normalizedFile = String(item.file ?? '').replaceAll('\\', '/')
      const matchCommit = [...commits].reverse().find((c) => c.files.has(normalizedFile))
      if (matchCommit) {
        item.status = 'fixed_followup'
        item.resolved_commit = matchCommit.sha
        item.resolved_at = now.toISOString()
        resolved++
        dirty = true
        continue
      }
    }
    const reportedMs = Date.parse(item.reported_at ?? '')
    if (Number.isFinite(reportedMs) && nowMs - reportedMs >= expireMs) {
      item.status = 'unaddressed_expired'
      item.resolved_at = now.toISOString()
      expired++
      dirty = true
    }
  }

  if (dirty) {
    const pruned = pruneOldFindings(stored.findings, nowMs)
    writePrivateJson(filePath, { updated_at: now.toISOString(), findings: pruned })
  }
  return { checked, resolved, expired }
}

export function summarizeReviewOutcomes(stateDir, { now = new Date(), days = 30 } = {}) {
  const empty = {
    window_days: days,
    total_tracked: 0,
    fixed_followup: 0,
    unaddressed_expired: 0,
    open: 0,
    fix_through_rate: null,
    by_category: [],
    noisy_categories: [],
  }
  if (!stateDir) return empty
  const stored = readJsonSafe(reviewOutcomesPath(stateDir), null)
  if (!stored || !Array.isArray(stored.findings) || !stored.findings.length) return empty

  const cutoff = now.getTime() - days * 24 * 3600 * 1000
  const recent = stored.findings.filter((item) => {
    const ts = Date.parse(item?.reported_at ?? '')
    return Number.isFinite(ts) && ts >= cutoff
  })
  if (!recent.length) return empty

  let fixed = 0
  let expired = 0
  let open = 0
  const catMap = new Map()

  for (const item of recent) {
    const cat = item.category || '其他'
    if (!catMap.has(cat)) catMap.set(cat, { category: cat, total: 0, fixed: 0, expired: 0, open: 0 })
    const entry = catMap.get(cat)
    entry.total++
    if (item.status === 'fixed_followup') {
      fixed++
      entry.fixed++
    } else if (item.status === 'unaddressed_expired') {
      expired++
      entry.expired++
    } else {
      open++
      entry.open++
    }
  }

  const settled = fixed + expired
  const byCategory = [...catMap.values()]
    .map((entry) => {
      const done = entry.fixed + entry.expired
      return {
        ...entry,
        fix_through_rate: done ? +(entry.fixed / done).toFixed(3) : null,
      }
    })
    .sort((a, b) => b.total - a.total)

  const noisyCategories = byCategory
    .filter((entry) => entry.fixed + entry.expired >= 5 && entry.fix_through_rate !== null && entry.fix_through_rate < 0.2)
    .map((entry) => entry.category)

  return {
    window_days: days,
    total_tracked: recent.length,
    fixed_followup: fixed,
    unaddressed_expired: expired,
    open,
    fix_through_rate: settled ? +(fixed / settled).toFixed(3) : null,
    by_category: byCategory,
    noisy_categories: noisyCategories,
  }
}

function gitChangedFiles(repoPath, prevCommit, headCommit) {
  if (!prevCommit || !headCommit || prevCommit === headCommit) return []
  const proc = spawnSync('git', ['-C', repoPath, 'diff', '--name-only', `${prevCommit}..${headCommit}`], {
    encoding: 'utf8',
    timeout: 10000,
    windowsHide: true,
    maxBuffer: 2 * 1024 * 1024,
  })
  if (proc.error || proc.status !== 0) return []
  return proc.stdout
    .split(/\r?\n/)
    .map((line) => line.trim().replaceAll('\\', '/'))
    .filter(Boolean)
}

export function recordSemanticDriftOnSync({
  stateDir,
  appsRoot,
  targets = [],
  synced = new Map(),
  bridge = {},
  configDir = '.',
  pythonBin,
  timeoutMs = 15000,
  now = new Date(),
} = {}) {
  if (!stateDir || !appsRoot || !existsSync(appsRoot)) return { checked_files: 0, affected_docs: 0 }
  const skillDirs = (bridge.custom_skill_dirs ?? []).filter(Boolean).map((d) => resolve(configDir, d))
  const businessSkills = discoverBusinessSkills(skillDirs)
  if (!businessSkills.length) return { checked_files: 0, affected_docs: 0 }
  const script = findKbCheckScript(bridge, configDir)
  if (!script) return { checked_files: 0, affected_docs: 0 }

  const resolvedRoot = resolve(appsRoot)
  const changedPaths = []
  for (const target of targets) {
    if (!target?.envCode || !target.path) continue
    const syncInfo = synced instanceof Map ? synced.get(target.id) : synced?.[target.id]
    if (!syncInfo || syncInfo.status !== 'ok' || !syncInfo.changed) continue
    const relApp = relative(resolvedRoot, resolve(target.path)).replaceAll('\\', '/')
    const appPrefix = !relApp || relApp.startsWith('..') || isAbsolute(relApp) ? basename(target.path) : relApp
    for (const file of gitChangedFiles(target.path, syncInfo.prev_commit, syncInfo.head_commit)) {
      changedPaths.push(`${appPrefix}/${file}`)
    }
  }
  if (!changedPaths.length) return { checked_files: 0, affected_docs: 0 }

  const bin = pythonBin || bridge.diagnostics?.python_bin || (process.platform === 'win32' ? 'python' : 'python3')
  const extraArgs = Array.isArray(bridge.diagnostics?.python_args) ? bridge.diagnostics.python_args.filter((x) => typeof x === 'string' && x) : []
  const filePath = kbSemanticDriftPath(stateDir)
  const stored = readJsonSafe(filePath, { items: {} })
  const items = typeof stored?.items === 'object' && stored.items !== null ? { ...stored.items } : {}
  const nowIso = now.toISOString()
  let affectedCount = 0

  for (const { name, dir } of businessSkills) {
    const proc = spawnSync(bin, [...extraArgs, '-B', script, '--skill', dir, '--apps', resolvedRoot, '--json', 'affected', '--stdin'], {
      input: changedPaths.join('\n') + '\n',
      encoding: 'utf8',
      timeout: timeoutMs,
      windowsHide: true,
      maxBuffer: 2 * 1024 * 1024,
    })
    if (proc.error || proc.status !== 0) continue
    let parsed
    try {
      parsed = JSON.parse(proc.stdout)
    } catch {
      continue
    }
    for (const docItem of parsed.affected_docs ?? []) {
      const relDoc = String(docItem?.doc ?? '').replaceAll('\\', '/')
      if (!relDoc) continue
      const absDoc = join(dir, relDoc)
      if (!existsSync(absDoc)) continue
      let docMtime = 0
      try {
        docMtime = Math.trunc(statSync(absDoc).mtimeMs)
      } catch {
        continue
      }
      const fullKey = `${name}/${relDoc}`
      const hitAnchors = [...new Set((docItem.hits ?? []).map((h) => String(h.anchor ?? '')).filter(Boolean))]
      const hitFiles = [...new Set((docItem.hits ?? []).map((h) => String(h.changed ?? h.changed_file ?? '')).filter(Boolean))]
      const prev = items[fullKey]
      items[fullKey] = {
        skill: name,
        doc: relDoc,
        full_doc: fullKey,
        title: cleanText(docItem.title).slice(0, 120),
        code_changed_at: nowIso,
        doc_mtime_at_change: docMtime,
        changed_files: [...new Set([...(prev?.changed_files ?? []), ...(hitFiles.length ? hitFiles : changedPaths)])].slice(-8),
        anchors: [...new Set([...(prev?.anchors ?? []), ...hitAnchors])].slice(-8),
      }
      affectedCount++
    }
  }

  // Prune entries older than 30 days.
  const cutoff = now.getTime() - 30 * 24 * 3600 * 1000
  for (const [k, v] of Object.entries(items)) {
    const ts = Date.parse(v?.code_changed_at ?? '')
    if (!Number.isFinite(ts) || ts < cutoff) delete items[k]
  }
  writePrivateJson(filePath, { updated_at: nowIso, items })
  return { checked_files: changedPaths.length, affected_docs: affectedCount }
}

export function summarizeSemanticDrift(stateDir, skillDirs = [], { now = new Date() } = {}) {
  if (!stateDir) return []
  const filePath = kbSemanticDriftPath(stateDir)
  const stored = readJsonSafe(filePath, null)
  const items = stored?.items
  if (!items || typeof items !== 'object') return []

  const skillMap = new Map(discoverBusinessSkills(skillDirs).map((s) => [s.name, s.dir]))
  const cutoff = now.getTime() - 30 * 24 * 3600 * 1000
  const active = []
  let dirty = false

  for (const [key, entry] of Object.entries(items)) {
    const ts = Date.parse(entry?.code_changed_at ?? '')
    if (!Number.isFinite(ts) || ts < cutoff) {
      delete items[key]
      dirty = true
      continue
    }
    const dir = skillMap.get(entry.skill)
    if (!dir) continue
    const absDoc = join(dir, entry.doc)
    if (!existsSync(absDoc)) {
      delete items[key]
      dirty = true
      continue
    }
    try {
      const currentMtime = Math.trunc(statSync(absDoc).mtimeMs)
      // Automatically clear once the knowledge document itself is edited/updated after the code change.
      if (currentMtime > Number(entry.doc_mtime_at_change ?? 0) + 500) {
        delete items[key]
        dirty = true
        continue
      }
    } catch {
      continue
    }
    active.push({
      doc: entry.full_doc,
      title: entry.title,
      code_changed_at: entry.code_changed_at,
      changed_files: entry.changed_files ?? [],
      anchors: entry.anchors ?? [],
    })
  }

  if (dirty) writePrivateJson(filePath, { updated_at: now.toISOString(), items })
  return active.sort((a, b) => String(b.code_changed_at).localeCompare(String(a.code_changed_at)))
}

export function pruneAutomationState(
  stateDir,
  {
    now = new Date(),
    logRetentionDays = 30,
    reportArchiveDays = 30,
    orphanRunDays = 7,
    dshHome = null,
    sessionRetentionDays = 0,
  } = {},
) {
  const removed = { logs: 0, report_dirs: 0, orphan_runs: 0, expired_sessions: 0 }
  if (!stateDir || !existsSync(stateDir)) return removed
  const nowMs = now.getTime()

  // 1. Prune .automation-state/logs/*.log
  const logsDir = join(stateDir, 'logs')
  if (logRetentionDays > 0 && existsSync(logsDir)) {
    const cutoff = nowMs - logRetentionDays * 24 * 3600 * 1000
    for (const entry of readdirSync(logsDir, { withFileTypes: true })) {
      if (!entry.isFile() || !entry.name.endsWith('.log')) continue
      const target = join(logsDir, entry.name)
      try {
        if (statSync(target).mtimeMs < cutoff) {
          rmSync(target, { force: true })
          removed.logs++
        }
      } catch { /* ignore */ }
    }
  }

  // 2. Prune .automation-state/reports/<YYYY-MM-DD> local archive folders
  const reportsDir = join(stateDir, 'reports')
  if (reportArchiveDays > 0 && existsSync(reportsDir)) {
    const cutoff = nowMs - reportArchiveDays * 24 * 3600 * 1000
    for (const entry of readdirSync(reportsDir, { withFileTypes: true })) {
      if (!entry.isDirectory()) continue
      const target = join(reportsDir, entry.name)
      const dayMs = /^\d{4}-\d{2}-\d{2}$/.test(entry.name) ? Date.parse(`${entry.name}T23:59:59Z`) : NaN
      try {
        const ageMs = Number.isFinite(dayMs) ? dayMs : statSync(target).mtimeMs
        if (ageMs < cutoff) {
          rmSync(target, { recursive: true, force: true })
          removed.report_dirs++
        }
      } catch { /* ignore */ }
    }
  }

  // 3. Prune .automation-state/runs/*.json (excluding any run_id still referenced by pending/*.json)
  const runsDir = join(stateDir, 'runs')
  if (orphanRunDays > 0 && existsSync(runsDir)) {
    const activeRunIds = new Set()
    const pendingDir = join(stateDir, 'pending')
    if (existsSync(pendingDir)) {
      for (const entry of readdirSync(pendingDir, { withFileTypes: true })) {
        if (!entry.isFile() || !entry.name.endsWith('.json')) continue
        const p = readJsonSafe(join(pendingDir, entry.name), null)
        if (typeof p?.run_id === 'string') activeRunIds.add(`${p.run_id}.json`)
      }
    }
    const cutoff = nowMs - orphanRunDays * 24 * 3600 * 1000
    for (const entry of readdirSync(runsDir, { withFileTypes: true })) {
      if (!entry.isFile() || !entry.name.endsWith('.json') || activeRunIds.has(entry.name)) continue
      const target = join(runsDir, entry.name)
      try {
        if (statSync(target).mtimeMs < cutoff) {
          rmSync(target, { force: true })
          removed.orphan_runs++
        }
      } catch { /* ignore */ }
    }
  }

  // 4. Optional DSH session retention (only when administrator explicitly configures >= 7 days)
  if (dshHome && Number.isInteger(sessionRetentionDays) && sessionRetentionDays >= 7) {
    const sessionsDir = join(dshHome, 'sessions')
    if (existsSync(sessionsDir)) {
      const cutoff = nowMs - sessionRetentionDays * 24 * 3600 * 1000
      for (const entry of readdirSync(sessionsDir, { withFileTypes: true })) {
        if (entry.name.startsWith('.')) continue
        const target = join(sessionsDir, entry.name)
        try {
          if (statSync(target).mtimeMs < cutoff) {
            rmSync(target, { recursive: true, force: true })
            removed.expired_sessions++
          }
        } catch { /* ignore */ }
      }
    }
  }

  return removed
}

const INFRA_AUTH_ERROR_RE =
  /ORA-01017|ORA-28000|ORA-28001|DPY-6005|OceanBase connection failed|Oracle connection failed|SSH 连接或文件读取失败|Authentication failed|auth(?:entication)?\s+fail|Access denied|password\s+has\s+expired|Permission denied|SSH 日志检索需要安装|请检查 (?:JayDeBeApi|PyMySQL|oracledb)|未找到 Python 运行时|未找到只读诊断/i

export function isInfraAlertMessage(text) {
  return INFRA_AUTH_ERROR_RE.test(String(text ?? ''))
}

export function recordInfraAlert(stateDir, { key, category = 'diagnostics', target = '', reason = '' } = {}, { now = new Date() } = {}) {
  if (!stateDir || !key) return
  const filePath = infraAlertsPath(stateDir)
  const stored = readJsonSafe(filePath, { alerts: {} })
  const alerts = typeof stored?.alerts === 'object' && stored.alerts !== null ? { ...stored.alerts } : {}
  const nowIso = now.toISOString()
  const prev = alerts[key]
  alerts[key] = {
    key: String(key).slice(0, 120),
    category: String(category).slice(0, 40),
    target: cleanText(target).slice(0, 120),
    reason: cleanText(reason).slice(0, 200),
    count: (prev?.count ?? 0) + 1,
    first_seen_at: prev?.first_seen_at ?? nowIso,
    last_seen_at: nowIso,
  }
  writePrivateJson(filePath, { updated_at: nowIso, alerts })
}

export function clearInfraAlert(stateDir, key, { now = new Date() } = {}) {
  if (!stateDir || !key) return
  const filePath = infraAlertsPath(stateDir)
  const stored = readJsonSafe(filePath, null)
  if (!stored?.alerts || !Object.hasOwn(stored.alerts, key)) return
  delete stored.alerts[key]
  writePrivateJson(filePath, { updated_at: now.toISOString(), alerts: stored.alerts })
}

export function collectInfraHealth(stateDir, { now = new Date(), staleBaselineDays = 30 } = {}) {
  const out = { sync_failures: [], diagnostics_alerts: [], stale_baselines: [] }
  if (!stateDir || !existsSync(stateDir)) return out
  const nowMs = now.getTime()

  const syncStatus = readJsonSafe(join(stateDir, 'sync-status.json'), {})
  if (syncStatus && typeof syncStatus === 'object') {
    const staleCutoff = nowMs - staleBaselineDays * 24 * 3600 * 1000
    for (const [id, info] of Object.entries(syncStatus)) {
      if (!info || typeof info !== 'object') continue
      if (info.status === 'failed') {
        out.sync_failures.push({
          id,
          branch: info.branch ?? null,
          error: cleanText(info.error ?? '同步失败').slice(0, 200),
          updated_at: info.updated_at ?? null,
        })
      } else if (info.status === 'ok' && info.commit_time) {
        const commitMs = Date.parse(info.commit_time)
        if (Number.isFinite(commitMs) && commitMs < staleCutoff) {
          out.stale_baselines.push({
            id,
            branch: info.branch ?? null,
            last_commit_time: info.commit_time,
            days_since_commit: Math.floor((nowMs - commitMs) / (24 * 3600 * 1000)),
          })
        }
      }
    }
  }

  const storedAlerts = readJsonSafe(infraAlertsPath(stateDir), null)
  if (storedAlerts?.alerts && typeof storedAlerts.alerts === 'object') {
    const alertCutoff = nowMs - 14 * 24 * 3600 * 1000
    for (const alert of Object.values(storedAlerts.alerts)) {
      const lastMs = Date.parse(alert?.last_seen_at ?? '')
      if (Number.isFinite(lastMs) && lastMs >= alertCutoff) {
        out.diagnostics_alerts.push(alert)
      }
    }
  }

  return out
}
