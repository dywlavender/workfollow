import { spawnSync } from 'node:child_process'
import { appendFileSync, existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { createHash, randomUUID } from 'node:crypto'
import { dirname, isAbsolute, join, relative, resolve, win32 } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const DEFAULT_CONFIG = fileURLToPath(new URL('./automation.json', import.meta.url))
const TARGET_ID = /^[A-Za-z0-9_-]{1,32}$/

// A shared browser entry ends in /dsh/. Never substitute an internal API address.
export function reportHeaders(token, publicUrl) {
  const headers = { 'x-wf-internal-token': token }
  if (!publicUrl) return headers
  try {
    const url = new URL(publicUrl)
    if (['http:', 'https:'].includes(url.protocol) && !url.username && !url.password
        && !url.search && !url.hash && /^\/(dsh\/?)?$/.test(url.pathname)
        && !/^(localhost\.?|127\..*|0\.0\.0\.0|\[::1\]|\[::\])$/i.test(url.hostname)) {
      headers['x-wf-report-origin'] = url.origin
    }
  } catch {
    // Missing or malformed public_url leaves the backend's configured URL in effect.
  }
  return headers
}

export function readJson(path, fallback) {
  try {
    return JSON.parse(readFileSync(path, 'utf8').replace(/^\uFEFF/, ''))
  } catch (error) {
    if (error.code === 'ENOENT' && fallback !== undefined) return fallback
    throw new Error(`无法读取 JSON：${path}`)
  }
}

export function writePrivate(path, contents) {
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 })
  const temporary = join(dirname(path), `.workfollow-${randomUUID()}.tmp`)
  try {
    writeFileSync(temporary, contents, { mode: 0o600, flag: 'wx' })
    renameSync(temporary, path)
  } finally {
    rmSync(temporary, { force: true })
  }
}

export function writeJson(path, value) {
  writePrivate(path, `${JSON.stringify(value, null, 2)}\n`)
}

export function isInside(path, directory, platform = process.platform) {
  const fromDirectory = platform === 'win32'
    ? win32.relative(pathComparisonKey(directory, 'win32'), pathComparisonKey(path, 'win32'))
    : relative(directory, path)
  return fromDirectory === '' || (!fromDirectory.split(/[\\/]/).includes('..') && !(platform === 'win32' ? win32.isAbsolute(fromDirectory) : isAbsolute(fromDirectory)))
}

export function pathComparisonKey(path, platform = process.platform) {
  return platform === 'win32' ? win32.normalize(path).toLowerCase() : path
}

export function sameDirectory(left, right) {
  return pathComparisonKey(realpathSync(left)) === pathComparisonKey(realpathSync(right))
}

export function isSameOrInsideReal(child, parent) {
  return isInside(realpathSync(child), realpathSync(parent))
}

export function validateGitBranch(branch) {
  if (typeof branch !== 'string' || !branch || Buffer.byteLength(branch) > 128 || branch.startsWith('-') ||
      branch === 'HEAD' || branch === '@' || branch.includes('..') || branch.includes('@{') || branch.endsWith('.') ||
      /[\s~^:*?\[\\\u0000-\u001f\u007f]/u.test(branch) ||
      branch.split('/').some((part) => !part || part.startsWith('.') || part.endsWith('.lock'))) {
    throw new Error('Git 分支名无效')
  }
  return branch
}

function requiredText(value, name) {
  if (typeof value !== 'string' || !value.trim()) throw new Error(`配置项 ${name} 不能为空`)
  return value.trim()
}

export function httpUrl(value, name) {
  try {
    const url = new URL(value)
    if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password || url.search || url.hash) {
      throw new Error()
    }
    return url.href.replace(/\/+$/, '')
  } catch {
    throw new Error(`配置项 ${name} 必须是 HTTP(S) 服务地址`)
  }
}

function positiveInteger(value, fallback, name) {
  const number = value ?? fallback
  if (!Number.isSafeInteger(number) || number < 1) throw new Error(`配置项 ${name} 必须是正整数`)
  return number
}

export function gitSettings(raw = {}, file) {
  const authMode = raw.auth_mode ?? 'credential_manager'
  if (!['credential_manager', 'askpass_file'].includes(authMode)) throw new Error('未知的 Git 认证方式')
  return {
    authMode,
    credentialsFile: resolve(dirname(file), requiredText(raw.credentials_file ?? '../.secrets/git-credentials.json', 'git.credentials_file')),
    allowInsecureHttp: raw.allow_insecure_http === true,
    timeoutMs: positiveInteger(raw.timeout_seconds, 120, 'git.timeout_seconds') * 1000,
    fetchAllBranches: raw.fetch_all_branches,
  }
}

function probeGitValue(cwd, args) {
  const result = spawnSync('git', [
    '-c', 'core.hooksPath=/dev/null',
    '-c', 'core.fsmonitor=false',
    '-c', 'core.askPass=',
    ...args,
  ], {
    cwd,
    env: {
      ...process.env,
      GIT_TERMINAL_PROMPT: '0',
      GIT_OPTIONAL_LOCKS: '0',
      LC_ALL: 'C',
    },
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
    timeout: 15_000,
    windowsHide: true,
  })
  return result.status === 0 ? result.stdout.trim() : ''
}

function makeDiscoveredId(envCode, dirName, usedIds) {
  if (!dirName) {
    if (!usedIds.has(envCode)) return envCode
  }
  const cleanDir = dirName
    ? dirName.replace(/[^A-Za-z0-9_-]+/g, '-').replace(/^-+|-+$/g, '') || 'repo'
    : 'repo'
  const base = `${envCode}-${cleanDir}`
  if (base.length <= 32 && TARGET_ID.test(base) && !usedIds.has(base)) {
    return base
  }
  const hash = createHash('sha256').update(`${envCode}/${dirName ?? ''}`).digest('hex').slice(0, 6)
  const prefixMax = Math.max(1, 32 - hash.length - 1)
  let candidate = `${base.slice(0, prefixMax).replace(/-+$/, '') || envCode}-${hash}`
  let suffix = 1
  while (usedIds.has(candidate)) {
    const tag = `${hash}${suffix++}`
    candidate = `${base.slice(0, Math.max(1, 32 - tag.length - 1)).replace(/-+$/, '') || envCode}-${tag}`
  }
  return candidate
}

function discoverTargetsFromBridge(bridgePath, autoDiscover, rawGit, manualPaths, usedIds) {
  const bridge = readJson(bridgePath, null)
  if (!bridge || typeof bridge !== 'object' || !bridge.environments || typeof bridge.environments !== 'object') {
    throw new Error(`启用 auto_discover 需要可读的 bridge.json 且包含 environments：${bridgePath}`)
  }
  const reviewEnvs = Array.isArray(autoDiscover.review_envs) ? new Set(autoDiscover.review_envs.map(String)) : null
  const excludeDirs = new Set([
    '.agents',
    '.git',
    'node_modules',
    ...(Array.isArray(autoDiscover.exclude_dirs) ? autoDiscover.exclude_dirs.map(String) : []),
  ].map((name) => (process.platform === 'win32' ? name.toLowerCase() : name)))
  const teamIdsByEnv = autoDiscover.team_ids_by_env && typeof autoDiscover.team_ids_by_env === 'object'
    ? autoDiscover.team_ids_by_env
    : {}
  const defaultHardReset = rawGit?.reset_hard === true
  const discovered = []

  for (const [envCode, envItem] of Object.entries(bridge.environments)) {
    if (!TARGET_ID.test(envCode) || !envItem || typeof envItem.path !== 'string' || !envItem.path.trim()) continue
    const envRoot = resolve(dirname(bridgePath), envItem.path.trim())
    if (!existsSync(envRoot)) continue

    const repoEntries = []
    if (existsSync(join(envRoot, '.git'))) {
      repoEntries.push({ dirName: null, repoPath: envRoot })
    } else {
      const children = readdirSync(envRoot, { withFileTypes: true })
        .filter((entry) => entry.isDirectory() && !entry.name.startsWith('.'))
        .sort((a, b) => a.name.localeCompare(b.name))
      for (const child of children) {
        const key = process.platform === 'win32' ? child.name.toLowerCase() : child.name
        if (excludeDirs.has(key)) continue
        const childPath = join(envRoot, child.name)
        if (existsSync(join(childPath, '.git'))) {
          repoEntries.push({ dirName: child.name, repoPath: childPath })
        }
      }
    }

    const envTeamIds = Array.isArray(teamIdsByEnv[envCode]) ? teamIdsByEnv[envCode] : []
    for (const { dirName, repoPath } of repoEntries) {
      const pathKey = pathComparisonKey(repoPath)
      if (manualPaths.has(pathKey)) continue
      const branch = probeGitValue(repoPath, ['symbolic-ref', '--quiet', '--short', 'HEAD'])
      const trackedRemote = branch ? probeGitValue(repoPath, ['config', '--get', `branch.${branch}.remote`]) : ''
      const remote = /^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/.test(trackedRemote) ? trackedRemote : 'origin'
      const id = makeDiscoveredId(envCode, dirName, usedIds)
      usedIds.add(id)
      manualPaths.add(pathKey)
      discovered.push({
        id,
        envCode,
        path: repoPath,
        remote,
        branch,
        reviewEnabled: reviewEnvs ? reviewEnvs.has(envCode) : true,
        teamIds: envTeamIds,
        hardReset: defaultHardReset,
        fetchAllBranches: rawGit?.fetch_all_branches ?? true,
        discovered: true,
      })
    }
  }
  return discovered
}

// A standalone DSH report can use workspace grants without provisioning Git mirrors.
// Never fall back when a custom automation file was requested or a configured file is invalid.
export function loadPatrolConfig(standalone, path = process.env.WF_DSH_AUTOMATION_CONFIG) {
  if (!standalone || path || existsSync(DEFAULT_CONFIG)) return loadConfig(path)
  const bridgePath = resolve(process.env.WF_DSH_BRIDGE_CONFIG)
  const bridge = readJson(bridgePath)
  return {
    bridgePath, targets: [], stateDir: resolve(dirname(bridgePath), '.automation-state'),
    git: gitSettings({}, bridgePath), review: { categoryName: '每日质量巡检' },
    workfollowUrl: httpUrl(bridge.workfollow_api_url ?? 'http://127.0.0.1:8123', 'workfollow_api_url'),
  }
}

export function loadConfig(path = DEFAULT_CONFIG) {
  const file = resolve(path)
  const raw = readJson(file)
  const fromConfig = (value, name) => resolve(dirname(file), requiredText(value, name))
  const stateDir = fromConfig(raw.state_dir ?? '../.automation-state', 'state_dir')
  const git = gitSettings(raw.git ?? {}, file)
  const { authMode, credentialsFile } = git
  const bridgePath = fromConfig(raw.bridge_config_path ?? '../bridge.json', 'bridge_config_path')
  const autoDiscover = raw.auto_discover && typeof raw.auto_discover === 'object' ? raw.auto_discover : {}
  const autoDiscoverEnabled = autoDiscover.enabled === true
  const reviewBranches = autoDiscover.review_branches ?? []
  if (!Array.isArray(reviewBranches)) throw new Error('auto_discover.review_branches 必须是 Git 分支名列表')
  if (git.fetchAllBranches !== undefined && typeof git.fetchAllBranches !== 'boolean') throw new Error('git.fetch_all_branches 必须为布尔值')
  const rawTargets = Array.isArray(raw.sync_targets) ? raw.sync_targets : []
  if (!rawTargets.length && !autoDiscoverEnabled) throw new Error('请设置 sync_targets 或启用 auto_discover')
  const ids = new Set()
  const paths = new Set()
  const targets = rawTargets.map((item) => {
    const target = {
      id: requiredText(item.id, 'sync_targets.id'),
      envCode: item.env_code || null,
      path: fromConfig(item.path, 'sync_targets.path'),
      remote: requiredText(item.remote ?? 'origin', 'sync_targets.remote'),
      branch: requiredText(item.branch, 'sync_targets.branch'),
      reviewEnabled: item.review_enabled === true,
      teamIds: item.team_ids ?? [],
      hardReset: (item.reset_hard ?? raw.git?.reset_hard) === true,
      fetchAllBranches: item.fetch_all_branches ?? (item.env_code ? git.fetchAllBranches ?? true : false),
    }
    const pathKey = pathComparisonKey(target.path)
    if (!TARGET_ID.test(target.id) || ids.has(target.id) || paths.has(pathKey)) {
      throw new Error('同步目标的 ID 和目录必须各自唯一')
    }
    ids.add(target.id)
    paths.add(pathKey)
    if (!/^[a-zA-Z0-9][a-zA-Z0-9_.-]*$/.test(target.remote) || target.branch.startsWith('-')) {
      throw new Error(`${target.id} 的 Git 远端名或分支名无效`)
    }
    if (typeof target.fetchAllBranches !== 'boolean') throw new Error(`${target.id} 的 fetch_all_branches 必须为布尔值`)
    if (isInside(stateDir, target.path) || isInside(bridgePath, target.path)
        || (authMode === 'askpass_file' && isInside(credentialsFile, target.path))) {
      throw new Error(`${target.id} 的状态和凭据文件必须置于 Git 工作树之外`)
    }
    if (target.envCode) {
      if (!TARGET_ID.test(target.envCode)) {
        throw new Error(`${target.id} 的代码环境无效`)
      }
    } else if (target.reviewEnabled) {
      throw new Error(`${target.id} 启用评审时需要填写 env_code`)
    }
    if (!Array.isArray(target.teamIds) || target.teamIds.some((id) => typeof id !== 'string' || !id.trim())) {
      throw new Error(`${target.id} 的 team_ids 必须是团队 ID 列表`)
    }
    return target
  })
  if (autoDiscoverEnabled) {
    const discovered = discoverTargetsFromBridge(bridgePath, autoDiscover, raw.git, paths, ids)
    for (const target of discovered) {
      if (isInside(stateDir, target.path) || isInside(bridgePath, target.path)
          || (authMode === 'askpass_file' && isInside(credentialsFile, target.path))) {
        throw new Error(`${target.id} 的状态和凭据文件必须置于 Git 工作树之外`)
      }
      if (!Array.isArray(target.teamIds) || target.teamIds.some((id) => typeof id !== 'string' || !id.trim())) {
        throw new Error(`${target.id} 的 team_ids 必须是团队 ID 列表`)
      }
      targets.push(target)
    }
  }
  if (!targets.length) {
    throw new Error('未找到任何可同步的 Git 仓库（请检查 bridge.json 环境目录或 sync_targets）')
  }
  for (let i = 0; i < targets.length; i++) {
    for (let j = i + 1; j < targets.length; j++) {
      if (isInside(targets[i].path, targets[j].path) || isInside(targets[j].path, targets[i].path)) {
        throw new Error(`同步目标目录不能互相嵌套：${targets[i].id} 与 ${targets[j].id}`)
      }
    }
  }
  const review = raw.review ?? {}
  const cliNotifyPolicy = review.cli_notify_policy
  if (cliNotifyPolicy !== undefined && !['always', 'issues_only', 'never'].includes(cliNotifyPolicy)) {
    throw new Error('review.cli_notify_policy 仅支持 always、issues_only、never')
  }
  const ignoreGlobs = review.ignore_globs ?? []
  if (!Array.isArray(ignoreGlobs) || ignoreGlobs.some((glob) => typeof glob !== 'string' || !glob)) {
    throw new Error('review.ignore_globs 必须是 Git glob 列表')
  }
  const prRaw = raw.pr_review ?? {}
  const prNotifyPolicy = prRaw.notify_policy ?? 'issues_only'
  if (!['always', 'issues_only', 'never'].includes(prNotifyPolicy)) {
    throw new Error('pr_review.notify_policy 仅支持 always、issues_only、never')
  }
  const prTargetBranches = prRaw.target_branches ?? []
  if (!Array.isArray(prTargetBranches)) throw new Error('pr_review.target_branches 必须是分支名列表')
  const prEnvs = prRaw.envs ?? []
  if (!Array.isArray(prEnvs)) throw new Error('pr_review.envs 必须是环境码列表')
  const prNoiseRaw = prRaw.noise_policy && typeof prRaw.noise_policy === 'object' ? prRaw.noise_policy : {}
  const fpThreshold = prNoiseRaw.fp_threshold === undefined ? 0.25 : Number(prNoiseRaw.fp_threshold)
  if (!Number.isFinite(fpThreshold) || fpThreshold < 0.05 || fpThreshold > 1) {
    throw new Error('pr_review.noise_policy.fp_threshold 必须在 0.05 到 1 之间')
  }
  const kbMirrorRaw = raw.kb_mirror && typeof raw.kb_mirror === 'object' ? raw.kb_mirror : {}
  const kbMirrorTeamsRaw = Array.isArray(kbMirrorRaw.teams) ? kbMirrorRaw.teams : []
  const kbMirrorTeams = kbMirrorTeamsRaw.map((entry, idx) => {
    if (!entry || typeof entry !== 'object') throw new Error(`kb_mirror.teams[${idx}] 必须是对象`)
    const teamId = requiredText(entry.team_id, `kb_mirror.teams[${idx}].team_id`)
    const businessSkills = entry.business_skills === undefined
      ? null
      : (Array.isArray(entry.business_skills)
        ? entry.business_skills.map((s) => requiredText(s, `kb_mirror.teams[${idx}].business_skills`))
        : (() => { throw new Error(`kb_mirror.teams[${idx}].business_skills 必须是列表`) })())
    return {
      teamId,
      businessSkills,
      includeGenericSkills: entry.include_generic_skills === undefined ? undefined : entry.include_generic_skills === true,
    }
  })
  const genericTeamIds = Array.isArray(kbMirrorRaw.generic_skills_team_ids)
    ? kbMirrorRaw.generic_skills_team_ids.map((id) => requiredText(id, 'kb_mirror.generic_skills_team_ids'))
    : []
  return {
    targets,
    stateDir,
    bridgePath,
    workfollowUrl: httpUrl(raw.workfollow_api_url ?? 'http://127.0.0.1:8123', 'workfollow_api_url'),
    dshUrl: httpUrl(raw.dsh_bridge_url ?? 'http://127.0.0.1:3089', 'dsh_bridge_url'),
    git,
    review: {
      cliNotifyPolicy,
      branches: [...new Set(reviewBranches.map(validateGitBranch))],
      lookbackHours: positiveInteger(review.initial_lookback_hours, 24, 'review.initial_lookback_hours'),
      commitLimit: positiveInteger(review.max_commits_per_run, 50, 'review.max_commits_per_run'),
      diffLimit: positiveInteger(review.max_diff_bytes, 120_000, 'review.max_diff_bytes'),
      timeoutMs: positiveInteger(review.prompt_timeout_seconds, 600, 'review.prompt_timeout_seconds') * 1000,
      ignoreGlobs,
      categoryName: requiredText(review.category_name ?? '每日代码评审', 'review.category_name'),
      reviewerId: requiredText(review.reviewer_user_id ?? 'system-code-review', 'review.reviewer_user_id'),
      preferredModel: typeof review.preferred_model === 'string' ? review.preferred_model.trim() : '',
    },
    prReview: {
      enabled: prRaw.enabled === true,
      intervalMinutes: positiveInteger(prRaw.interval_minutes, 10, 'pr_review.interval_minutes'),
      maxUnitsPerTick: positiveInteger(prRaw.max_units_per_tick, 3, 'pr_review.max_units_per_tick'),
      notifyPolicy: prNotifyPolicy,
      categoryName: requiredText(prRaw.category_name ?? 'PR代码评审', 'pr_review.category_name'),
      targetBranches: [...new Set(prTargetBranches.map(validateGitBranch))],
      envs: [...new Set(prEnvs.map((e) => requiredText(e, 'pr_review.envs')))],
      noisePolicy: {
        enabled: prNoiseRaw.enabled !== false,
        days: positiveInteger(prNoiseRaw.days, 30, 'pr_review.noise_policy.days'),
        minDecided: positiveInteger(prNoiseRaw.min_decided, 5, 'pr_review.noise_policy.min_decided'),
        fpThreshold,
      },
    },
    kbMirror: {
      enabled: kbMirrorRaw.enabled === true,
      businessCategoryName: requiredText(kbMirrorRaw.business_category_name ?? '知识底座 · 业务文档', 'kb_mirror.business_category_name'),
      skillCategoryName: requiredText(kbMirrorRaw.skill_category_name ?? '知识底座 · 通用 Skill', 'kb_mirror.skill_category_name'),
      includeGenericSkills: kbMirrorRaw.include_generic_skills !== false,
      genericSkillsTeamIds: [...new Set(genericTeamIds)],
      teams: kbMirrorTeams,
    },
  }
}

export function parseOptions(args, review = false) {
  const options = {}
  for (let index = 0; index < args.length; index++) {
    const option = args[index]
    if (option === '--help' || option === '-h') options.help = true
    else if (option === '--dry-run') options.dryRun = true
    else if (option === '--force' && review) options.force = true
    else if (option === '--config' || option === '--env' || (review && option === '--branch')) {
      const value = args[++index]
      if (!value || value.startsWith('--')) throw new Error(`${option} 缺少参数`)
      if (option === '--config') options.configPath = value
      if (option === '--env') options.env = value
      if (option === '--branch') options.branch = validateGitBranch(value)
    } else throw new Error(`未知选项：${option}`)
  }
  return options
}

export function localDay(date = new Date()) {
  const digits = (value) => String(value).padStart(2, '0')
  return `${date.getFullYear()}-${digits(date.getMonth() + 1)}-${digits(date.getDate())}`
}

export function logger(config, kind, dryRun) {
  return (message) => {
    const now = new Date()
    const line = `[${now.toISOString()}] ${message}`
    if (!dryRun) {
      const path = resolve(config.stateDir, 'logs', `${kind}-${localDay(now)}.log`)
      mkdirSync(dirname(path), { recursive: true, mode: 0o700 })
      appendFileSync(path, `${line}\n`, { mode: 0o600 })
    }
    console.log(line)
  }
}

export function isMain(metaUrl) {
  return process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === metaUrl
}
