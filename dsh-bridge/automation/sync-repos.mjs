import { spawn, spawnSync } from 'node:child_process'
import { mkdirSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { randomUUID } from 'node:crypto'
import { join } from 'node:path'
import { setTimeout as sleep } from 'node:timers/promises'
import { isMain, loadConfig, logger, parseOptions, readJson, sameDirectory, validateGitBranch, writeJson } from './config.mjs'
import { withGitCredentials } from './git-auth-helper.mjs'
import { syncKbMirror } from './sync-kb-mirror.mjs'

export const GIT_OPTIONS = [
  '-c', 'core.hooksPath=/dev/null',
  '-c', 'core.fsmonitor=false',
  '-c', 'core.askPass=',
]

export const GIT_MAX_BUFFER = 256*1024*1024
export function gitEnvironment(extra = {}) {
  const env = { ...process.env }
  for (const name of Object.keys(env)) {
    if (/^(GIT_TRACE|GCM_TRACE|GIT_CONFIG_(COUNT|KEY_|VALUE_|PARAMETERS))/.test(name)) delete env[name]
  }
  for (const name of ['GIT_ASKPASS', 'SSH_ASKPASS', 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR',
    'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_NAMESPACE']) {
    delete env[name]
  }
  return {
    ...env,
    GIT_TERMINAL_PROMPT: '0',
    GIT_OPTIONAL_LOCKS: '0',
    GIT_LFS_SKIP_SMUDGE: '1',
    GCM_INTERACTIVE: 'Never',
    SSH_ASKPASS_REQUIRE: 'never',
    LC_ALL: 'C',
    ...extra,
  }
}

export function git(target, config, args, { allowMissing = false, env, gitOptions = [] } = {}) {
  const result = spawnSync('git', [...GIT_OPTIONS, ...gitOptions, ...args], {
    cwd: target.path,
    env: gitEnvironment(env),
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
    timeout: config.git.timeoutMs,
    maxBuffer: GIT_MAX_BUFFER,
    windowsHide: true,
  })
  if (result.status === 0) return result.stdout.trim()
  if (allowMissing && !result.error && [1, 128].includes(result.status)) return null
  const reason = result.error?.code === 'ETIMEDOUT' ? '超时' : result.error?.code === 'ENOBUFS'? '输出超出缓冲上限' : '失败'
  throw new Error(`Git ${args[0]} ${reason}`)
}

export function gitAsync(target, config, args, { signal, maxBytes = 64 * 1024, onChunk, allowMissing = false, env, gitOptions = [] } = {}) {
  signal?.throwIfAborted()
  return new Promise((resolve, reject) => {
    const child = spawn('git', [...GIT_OPTIONS, ...gitOptions, ...args], {
      cwd: target.path, env: gitEnvironment(env), stdio: ['ignore', 'pipe', 'ignore'],
      timeout: config.git.timeoutMs, killSignal: 'SIGKILL', windowsHide: true, shell: false, signal,
    })
    let remaining = maxBytes
    const chunks = []
    let truncated = false
    let spawnError
    child.on('error', (error) => { spawnError = error })
    child.stdout.on('data', (chunk) => {
      if (onChunk) return onChunk(chunk)
      if (truncated) return
      if (remaining) chunks.push(chunk.subarray(0, remaining))
      if (chunk.length > remaining) {
        truncated = true
        child.kill('SIGKILL')
      }
      remaining -= chunk.length
    })
    child.on('close', (code, killedBy) => {
      if (signal?.aborted) return reject(signal.reason)
      if (!spawnError && (code === 0 || truncated)) return resolve({ output: Buffer.concat(chunks), truncated })
      const missingStatuses = allowMissing === true ? [1, 128] : allowMissing || []
      if (!spawnError && missingStatuses.includes(code)) return resolve(null)
      reject(new Error(`Git ${args[0]} ${killedBy ? '超时' : '失败'}`))
    })
  })
}

export function validateGitRemote(remote, settings) {
  if (!remote || remote.startsWith('-') || /[\r\n\u0000]/u.test(remote)) throw new Error('Git 远端配置无效')
  if (/^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(remote)) {
    let url
    try { url = new URL(remote) } catch { throw new Error('Git 远端地址无效') }
    if (!['https:', 'http:', 'ssh:', 'file:'].includes(url.protocol)
        || url.password || (url.username && url.protocol !== 'ssh:') || url.search || url.hash) {
      throw new Error('Git 远端 URL 必须使用支持的协议且不含内嵌凭据')
    }
    if (settings.authMode === 'askpass_file' && url.protocol === 'http:' && !settings.allowInsecureHttp) {
      throw new Error('文件凭据模式访问 HTTP Git 远端需要显式启用 git.allow_insecure_http')
    }
  } else if (remote.includes('::')) {
    throw new Error('Git 远端不支持外部传输助手')
  }
}

export function remoteBranchRef(remote, branch) {
  return `refs/remotes/${remote}/${validateGitBranch(branch)}`
}

export function fetchRefspec(remote, branch) {
  return branch ? `+refs/heads/${branch}:${remoteBranchRef(remote, branch)}` : `+refs/heads/*:refs/remotes/${remote}/*`
}

function syncTarget(target, config, dryRun, branches) {
  const run = (args, options) => git(target, config, args, options)
  if (!target.branch) {
    throw new Error('镜像未检出分支（可能处于游离 HEAD），请先检出目标分支')
  }
  if (!sameDirectory(run(['rev-parse', '--show-toplevel']), target.path)) {
    throw new Error('配置目录不是 Git 工作树根目录')
  }
  run(['check-ref-format', `refs/heads/${target.branch}`])
  if (run(['symbolic-ref', '--quiet', '--short', 'HEAD'], { allowMissing: true }) !== target.branch) {
    throw new Error('请先在镜像中检出配置的分支')
  }
  if (run(['status', '--porcelain', '--untracked-files=all'])) throw new Error('Git 工作树有本地改动，已跳过同步')
  validateGitRemote(run(['remote', 'get-url', target.remote]), config.git)
  const previous = run(['rev-parse', 'HEAD'])
  const remoteRef = `refs/remotes/${target.remote}/${target.branch}`
  if (!dryRun) {
    const fetchAll = (target.fetchAllBranches ?? Boolean(target.envCode)) || Boolean(target.envCode && branches.length)
    withGitCredentials(config.git, (gitOptions, env) => {
      run(['fetch', '--no-recurse-submodules', '--prune', target.remote,
        fetchRefspec(target.remote, fetchAll ? undefined : target.branch)], { gitOptions, env })
    })
    const fetched = run(['rev-parse', '--verify', remoteRef])
    if (previous !== fetched) {
      if (target.hardReset) run(['reset', '--hard', remoteRef])
      else {
        if (run(['merge-base', '--is-ancestor', previous, fetched], { allowMissing: true }) === null) {
          throw new Error('本地分支无法快进，请核对历史改写或本地提交')
        }
        run(['merge', '--ff-only', remoteRef])
      }
    }
  }
  const head = run(['rev-parse', 'HEAD'])
  return {
    status: 'ok',
    prev_commit: previous,
    head_commit: head,
    commit_time: run(['show', '-s', '--format=%cI', head]),
    changed: previous !== head,
    error: null,
  }
}

export function selectTargets(config, env, includeSkills = false) {
  if (!env) return config.targets
  const selected = config.targets.filter((target) => target.id === env || target.envCode === env)
  if (!selected.length) throw new Error('没有匹配的同步目标')
  return config.targets.filter((target) => selected.includes(target) || (includeSkills && !target.envCode))
}

export function syncRepos(config, targets, { dryRun = false, branches = [], log } = {}) {
  const statePath = join(config.stateDir, 'sync-status.json')
  const state = dryRun ? {} : readJson(statePath, {})
  const results = new Map()
  for (const target of targets) {
    let result
    try {
      result = syncTarget(target, config, dryRun, branches)
      log(`${target.id} ${dryRun ? '镜像检查通过' : result.changed ? '已同步新提交' : '已与远端对齐'}`)
    } catch (error) {
      // Filesystem errors can contain arbitrary paths, including a configured remote.
      const message = error.code ? '无法读取 Git 镜像目录' : error.message
      result = { status: 'failed', prev_commit: null, head_commit: null, commit_time: null, changed: false, error: message }
      log(`${target.id} 同步失败：${message}`)
    }
    results.set(target.id, result)
    state[target.id] = { ...result, branch: target.branch, updated_at: new Date().toISOString() }
    if (!dryRun) writeJson(statePath, state)
  }
  return results
}

function pidAlive(pid) {
  try {
    process.kill(pid, 0)
    return true
  } catch (error) {
    return error.code !== 'ESRCH'
  }
}

function hasActiveLock(directory, marker, staleAfterMs) {
  for (const other of readdirSync(directory)) {
    const pid = Number(/^(\d+)-.*\.lock$/.exec(other)?.[1])
    if (other === marker || !pid) continue
    const existing = join(directory, other)
    const stats = statSync(existing, { throwIfNoEntry: false })
    if (!stats) continue
    if (pidAlive(pid) || Date.now() - stats.mtimeMs < staleAfterMs) return true
    rmSync(existing, { force: true })
  }
  return false
}

export async function withSyncLock(config, callback, { waitMs = 120_000, retryMs = 500, signal } = {}) {
  // Unique markers let contenders clean up their own attempt before retrying.
  const directory = join(config.stateDir, 'sync.lock')
  mkdirSync(directory, { recursive: true, mode: 0o700 })
  const marker = `${process.pid}-${randomUUID()}.lock`
  const path = join(directory, marker)
  const deadline = performance.now() + waitMs
  for (;;) {
    signal?.throwIfAborted()
    writeFileSync(path, '', { mode: 0o600, flag: 'wx' })
    try {
      if (!hasActiveLock(directory, marker, config.git.timeoutMs)) return await callback()
    } finally {
      rmSync(path, { force: true })
    }
    const remaining = deadline - performance.now()
    if (remaining <= 0) throw new Error('等待同步锁超时，已有同步或评审仍在运行')
    // Stagger retries when both scheduled jobs start in the same tick.
    await sleep(Math.min(remaining, retryMs * (1 + Math.random())), undefined, { signal })
  }
}

if (isMain(import.meta.url)) {
  try {
    const options = parseOptions(process.argv.slice(2))
    if (options.help) {
      console.log('用法：node sync-repos.mjs [--config 文件] [--env 环境] [--dry-run]')
    } else {
      const config = loadConfig(options.configPath)
      const log = logger(config, 'sync', options.dryRun)
      const run = async () => {
        const results = syncRepos(config, selectTargets(config, options.env), { ...options, log })
        if (config.kbMirror?.enabled) {
          try {
            await syncKbMirror(config, { dryRun: options.dryRun, log })
          } catch (mirrorErr) {
            log(`知识底座镜像同步失败（不影响 Git 同步）：${mirrorErr.message}`)
          }
        }
        return results
      }
      const results = options.dryRun ? await run() : await withSyncLock(config, run)
      if ([...results.values()].some((result) => result.status !== 'ok')) process.exitCode = 1
    }
  } catch (error) {
    console.error(error.message)
    process.exitCode = 1
  }
}
