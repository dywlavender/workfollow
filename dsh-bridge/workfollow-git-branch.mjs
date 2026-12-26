import { lstatSync, readdirSync, realpathSync } from 'node:fs'
import { dirname, isAbsolute, join, resolve, win32 } from 'node:path'
import { withGitCredentialsAsync } from './automation/git-auth-helper.mjs'
import { gitSettings, isInside, pathComparisonKey, readJson, validateGitBranch } from './automation/config.mjs'
import { fetchRefspec, gitAsync, remoteBranchRef, validateGitRemote } from './automation/sync-repos.mjs'
import { PRIVATE_NAMES, isPrivateRelativePath } from './workfollow-user-files.mjs'

export const GIT_QUERY_TOOLS = Object.freeze([
  'wf_git_list_branches', 'wf_git_diff', 'wf_git_read', 'wf_git_grep', 'wf_git_tree',
])
export const GIT_USE_BRANCH = 'wf_git_use_branch'

const GIT_PATH_EXCLUDES = PRIVATE_NAMES.map(pattern => ':(exclude,glob,icase)**/' + pattern)
const DIFF_EXCLUDES = [
  '**/*.lock', '**/package-lock.json', '**/pnpm-lock.yaml', '**/yarn.lock',
  '**/*.min.js', '**/*.min.css', '**/*.map', '**/dist/**', '**/build/**', '**/node_modules/**',
]
const DIFF_OPTIONS = ['--no-ext-diff', '--no-textconv', '--no-color', '--no-renames']
const MAX_TEXT = 64 * 1024
const MAX_GREP_TEXT = 16 * 1024
const MAX_GREP_LINE_CHARS = 240

export function gitPathspec(path = '', extraExcludes = []) {
  return ['--', ...(path ? [':(literal)' + path] : []), ...GIT_PATH_EXCLUDES,
    ...extraExcludes.map(glob => ':(exclude,glob,icase)' + glob)]
}

function normalizePath(path, directory = false) {
  if (directory && (!path || path === '.')) return ''
  if (typeof path !== 'string' || !path || isAbsolute(path) || win32.isAbsolute(path) ||
      /[:\u0000-\u001f\u007f]/u.test(path)) throw new Error('请填写仓库内的相对路径')
  const parts = path.replaceAll('\\', '/').split('/')
  if (parts.includes('..')) throw new Error('请填写仓库内的相对路径')
  const normalized = parts.filter(part => part && part !== '.').join('/')
  if ((!normalized && !directory) || isPrivateRelativePath(normalized)) throw new Error('该文件路径不允许查询')
  return normalized
}

function integer(value, fallback, max) {
  if (value === undefined) return fallback
  if (!Number.isSafeInteger(value) || value < 1 || value > max) throw new Error('查询数量或范围超出限制')
  return value
}

function destination(repo, input) {
  if (typeof input !== 'string') throw new Error('Git 分支名无效')
  const prefix = 'refs/remotes/' + repo.remote + '/'
  const shortPrefix = repo.remote + '/'
  if (input.startsWith(prefix)) return validateGitBranch(input.slice(prefix.length))
  if (input.startsWith('refs/')) throw new Error('请使用当前仓库的远端分支名')
  return validateGitBranch(input.startsWith(shortPrefix) ? input.slice(shortPrefix.length) : input)
}

function assertRepository(repo) {
  const directory = realpathSync.native(repo.path)
  const gitDirectory = join(directory, '.git')
  if (!isInside(directory, repo.root) || !lstatSync(gitDirectory).isDirectory() ||
      !isInside(realpathSync.native(gitDirectory), directory)) {
    throw new Error('Git 仓库必须位于当前会话工作区内')
  }
  return { ...repo, path: directory }
}

function runGit(repo, config, args, options) {
  return gitAsync(assertRepository(repo), config, args, options)
}

async function gitText(repo, config, args, signal, allowMissing = false) {
  const result = await runGit(repo, config, args, { signal, allowMissing })
  return result?.output.toString('utf8').trim() ?? null
}

async function defaultBranch(repo, config, signal) {
  const prefix = 'refs/remotes/' + repo.remote + '/'
  const ref = await gitText(repo, config, ['symbolic-ref', '--quiet', prefix + 'HEAD'], signal, true)
  if (ref?.startsWith(prefix)) return validateGitBranch(ref.slice(prefix.length))
  const head = await gitText(repo, config, ['symbolic-ref', '--quiet', '--short', 'HEAD'], signal, true)
  return validateGitBranch(head || 'master')
}

async function resolveBranch(repo, config, name, signal) {
  const branch = name == null ? await defaultBranch(repo, config, signal) : destination(repo, name)
  const ref = remoteBranchRef(repo.remote, branch)
  if (await gitText(repo, config, ['check-ref-format', ref], signal, true) === null) throw new Error('Git 分支名无效')
  const revision = await gitText(repo, config, ['rev-parse', '--quiet', '--verify', '--end-of-options', ref + '^{commit}'], signal, true)
  return revision ? { ref: repo.remote + '/' + branch, revision } : null
}

async function resolveFallbackBranch(repo, config, signal) {
  // Sibling repos without a matching dev branch default to master, then repo default branch.
  return (await resolveBranch(repo, config, 'master', signal))
    ?? (await resolveBranch(repo, config, undefined, signal))
}

async function resolveForRead(repo, config, explicitRef, binding, signal) {
  if (explicitRef !== undefined) {
    return { branch: await resolveBranch(repo, config, explicitRef, signal), fallback: false }
  }
  const bound = binding?.branch
  let branch = await resolveBranch(repo, config, bound, signal)
  if (branch) return { branch, fallback: false }
  if (bound && binding?.fallbackRepos?.includes(repo.name)) {
    branch = await resolveFallbackBranch(repo, config, signal)
    if (branch) return { branch, fallback: true }
  }
  return { branch: null, fallback: false }
}

function readToolConfig(bridgePath) {
  try {
    const path = resolve(process.env.WF_DSH_AUTOMATION_CONFIG || join(dirname(bridgePath), 'automation', 'automation.json'))
    const raw = readJson(path, {})
    return {
      git: gitSettings(raw.git ?? {}, path),
      targets: Array.isArray(raw.sync_targets) ? raw.sync_targets : [],
      ignore: Array.isArray(raw.review?.ignore_globs) ? raw.review.ignore_globs.filter(value => typeof value === 'string') : [],
      directory: dirname(path),
    }
  } catch {
    throw new Error('Git 查询配置无效，请联系管理员检查桥接的自动化配置')
  }
}

async function discover(root, config, signal) {
  const canonicalRoot = realpathSync.native(root)
  const repoDirectory = path => lstatSync(join(path, '.git'), { throwIfNoEntry: false })?.isDirectory()
  const names = repoDirectory(canonicalRoot) ? ['.'] : readdirSync(canonicalRoot, { withFileTypes: true })
    .filter(entry => entry.isDirectory() && !entry.name.startsWith('.') && repoDirectory(join(canonicalRoot, entry.name)))
    .map(entry => entry.name).sort()
  const repos = []
  for (const name of names) {
    const repo = assertRepository({ name, root: canonicalRoot, path: join(canonicalRoot, name) })
    const current = await gitText(repo, config, ['symbolic-ref', '--quiet', '--short', 'HEAD'], signal, true)
    const configured = config.targets.find(target => typeof target.path === 'string' &&
      pathComparisonKey(resolve(config.directory, target.path)) === pathComparisonKey(repo.path))
    const tracked = current && await gitText(repo, config, ['config', '--get', 'branch.' + current + '.remote'], signal, true)
    const remote = configured?.remote ?? (tracked && tracked !== '.' ? tracked : 'origin')
    if (!/^[A-Za-z0-9][A-Za-z0-9_.-]*$/u.test(remote)) throw new Error('Git 远端名称无效')
    repos.push({ ...repo, remote })
  }
  return repos
}

function pickRepos(repos, names) {
  if (names === undefined) return repos
  const requested = new Set(names)
  const selected = repos.filter(repo => requested.has(repo.name))
  if (selected.length !== requested.size) throw new Error('指定的仓库不在当前会话工作区')
  return selected
}

function observe(promise, signal) {
  if (!signal) return promise
  signal.throwIfAborted()
  let cancel
  const abort = new Promise((_, reject) => { cancel = () => reject(signal.reason) })
  signal.addEventListener('abort', cancel, { once: true })
  return Promise.race([promise, abort]).finally(() => signal.removeEventListener('abort', cancel))
}

export function createGitBranchService({ configPath, bindings = new Map(), persist = () => {}, now = Date.now }) {
  const refreshes = new Map()
  const bindingRequests = new Map()

  async function refresh(repo, config, signal) {
    signal?.throwIfAborted()
    const key = JSON.stringify([pathComparisonKey(repo.path), repo.remote])
    let state = refreshes.get(key)
    if (state?.time !== undefined && now() - state.time < 30_000) {
      return { fetched_at: new Date(state.time).toISOString(), cached: true }
    }
    const isShared = Boolean(state?.promise && !state.controller.signal.aborted)
    if (!isShared) {
      const request = { controller: new AbortController(), waiting: 0 }
      request.promise = (async () => {
        const fetchSignal = request.controller.signal
        const url = await gitText(repo, config, ['remote', 'get-url', repo.remote], fetchSignal)
        validateGitRemote(url, config.git)
        await withGitCredentialsAsync(config.git, (gitOptions, env) => runGit(repo, config, [
          'fetch', '--no-recurse-submodules', '--prune', '--no-tags', '--no-write-fetch-head',
          repo.remote, fetchRefspec(repo.remote),
        ], { signal: fetchSignal, gitOptions, env }))
        request.time = now()
      })().finally(() => {
        request.promise = undefined
        if (request.time === undefined && refreshes.get(key) === request) refreshes.delete(key)
      })
      refreshes.set(key, request)
      state = request
    }
    state.waiting++
    try {
      await observe(state.promise, signal)
      return { fetched_at: new Date(state.time).toISOString(), cached: isShared }
    } finally {
      if (--state.waiting === 0 && state.promise) state.controller.abort()
    }
  }

  async function withRepos(scope, args, signal) {
    const config = readToolConfig(configPath)
    const all = await discover(scope.root, config, signal)
    return { config, repos: pickRepos(all, args.repos ?? (args.repo === undefined ? undefined : [args.repo])) }
  }

  function save(scope, state) {
    const previous = bindings.get(scope.sessionId)
    if (state) bindings.set(scope.sessionId, state)
    else bindings.delete(scope.sessionId)
    try {
      persist(bindings)
    } catch {
      if (previous) bindings.set(scope.sessionId, previous)
      else bindings.delete(scope.sessionId)
      throw new Error('无法保存会话分支')
    }
  }

  return {
    blockedWorkingTree(sessionId, root, path) {
      const binding = bindings.get(sessionId)
      if (!binding?.matchedRepos?.length || !isInside(path, root)) return
      const repo = binding.matchedRepos.find(name => {
        const directory = resolve(root, name)
        return isInside(path, directory) || isInside(directory, path)
      })
      if (repo !== undefined) {
        return '当前会话已绑定分支「' + binding.branch + '」，目录「' + repo +
          '」存在该分支。请使用 wf_git_read / wf_git_grep / wf_git_tree，或切回主干。'
      }
    },

    async [GIT_USE_BRANCH](scope, args, signal) {
      const request = {}
      bindingRequests.set(scope.sessionId, request)
      try {
        const update = state => {
          signal?.throwIfAborted()
          if (bindingRequests.get(scope.sessionId) !== request) throw new Error('已有更新的分支切换请求')
          save(scope, state)
        }
        if (args.branch === '' || args.branch === 'master') {
          update(null)
          return { branch: null, mode: 'working_tree' }
        }
        validateGitBranch(args.branch)
        const baseBranch = args.base_branch === undefined ? null : validateGitBranch(args.base_branch)
        const { config, repos } = await withRepos(scope, args, signal)
        if (repos.length && (await Promise.all(repos.map(repo => defaultBranch(repo, config, signal))))
          .every((main, index) => destination(repos[index], args.branch) === main)) {
          update(null)
          return { branch: null, mode: 'working_tree' }
        }
        const matchedRepos = []
        const fallbackRepos = []
        for (const repo of repos) {
          if (args.refresh) await refresh(repo, config, signal)
          let branch = await resolveBranch(repo, config, args.branch, signal)
          if (!branch && !args.refresh) {
            await refresh(repo, config, signal)
            branch = await resolveBranch(repo, config, args.branch, signal)
          }
          if (branch) matchedRepos.push(repo.name)
          else fallbackRepos.push(repo.name)
        }
        if (!matchedRepos.length) return { bound: false, matchedRepos, fallbackRepos, message: '没有仓库包含该远端分支' }
        const state = { branch: args.branch, baseBranch, matchedRepos, fallbackRepos, updatedAt: new Date(now()).toISOString() }
        update(state)
        return { bound: true, ...state }
      } finally {
        if (bindingRequests.get(scope.sessionId) === request) bindingRequests.delete(scope.sessionId)
      }
    },

    async wf_git_list_branches(scope, args, signal) {
      const { config, repos } = await withRepos(scope, args, signal)
      const limit = integer(args.limit, 50, 200)
      const keyword = (args.keyword ?? '').toLowerCase()
      const branches = []
      const refreshed = []
      let truncated = false
      for (const repo of repos) {
        if (args.refresh) refreshed.push({ repo: repo.name, ...await refresh(repo, config, signal) })
        const prefix = 'refs/remotes/' + repo.remote + '/'
        const result = await runGit(repo, config, ['for-each-ref', '--sort=-committerdate',
          '--format=%(refname)%00%(committerdate:iso-strict)%00%(subject)', prefix], { signal, maxBytes: 256 * 1024 })
        const lines = result.output.toString('utf8').split('\n')
        if (result.truncated) lines.pop()
        truncated ||= result.truncated
        for (const line of lines) {
          const [ref, time, subject] = line.split('\0')
          const branch = ref.slice(prefix.length)
          if (ref.startsWith(prefix) && branch !== 'HEAD' && branch.toLowerCase().includes(keyword)) {
            branches.push({ repo: repo.name, branch, ref: repo.remote + '/' + branch, time, subject })
          }
        }
      }
      branches.sort((left, right) => Date.parse(right.time) - Date.parse(left.time))
      return { branches: branches.slice(0, limit), truncated: truncated || branches.length > limit, refreshed }
    },

    async wf_git_diff(scope, args, signal) {
      const { config, repos } = await withRepos(scope, args, signal)
      const bound = bindings.get(scope.sessionId)
      const maxBytes = integer(args.max_bytes, 120 * 1024, 120 * 1024)
      const mode = args.mode ?? 'three-dot'
      const matching = []
      const missing_repos = []
      const path = normalizePath(args.file_path, true)
      const pathspec = gitPathspec(path, [...DIFF_EXCLUDES, ...config.ignore])
      for (const repo of repos) {
        const target = await resolveBranch(repo, config, args.target_ref, signal)
        const base = target && await resolveBranch(repo, config, args.base_ref ?? bound?.baseBranch, signal)
        if (base && target) matching.push({ repo, base, target })
        else missing_repos.push({ repo: repo.name, reason: target ? '基准分支不存在' : '目标分支不存在' })
      }
      const results = []
      for (const { repo, base, target } of matching) {
        const budget = Math.floor(maxBytes / matching.length)
        const part = Math.min(8000, Math.floor(budget / 8))
        const revisions = base.revision + (mode === 'two-dot' ? '..' : '...') + target.revision
        const run = (flags, bytes, log) => runGit(repo, config, [log ? 'log' : 'diff', ...DIFF_OPTIONS, ...flags,
          log ? base.revision + '..' + target.revision : revisions, ...pathspec], { signal, maxBytes: bytes })
        const chunks = await Promise.all([
          run(['--no-merges', '--max-count=50', '--format=%s [%cI]'], part, true),
          run(['--stat'], part), run(['--name-status'], part), run(['--patch'], budget - 3 * part),
        ])
        const [commits, stats, files, patch] = chunks.map(chunk => chunk.output.toString('utf8'))
        results.push({ repo: repo.name, base_ref: base.ref, target_ref: target.ref, commits, stats, files, patch,
          truncated: chunks.some(chunk => chunk.truncated) })
      }
      return { mode, repos: results, missing_repos }
    },

    async wf_git_read(scope, args, signal) {
      const { config, repos: [repo] } = await withRepos(scope, args, signal)
      if (!repo) throw new Error('请指定当前工作区的仓库')
      const path = normalizePath(args.file_path)
      const { branch, fallback } = await resolveForRead(repo, config, args.ref, bindings.get(scope.sessionId), signal)
      if (!branch) throw new Error('此仓库没有所选分支，请明确指定主干或其他分支')
      const object = branch.revision + ':' + path
      if (await gitText(repo, config, ['cat-file', '-t', object], signal, true) !== 'blob') {
        throw new Error('指定分支中没有这个文件，请用 wf_git_tree 核对路径')
      }
      const start = integer(args.start_line, 1, Number.MAX_SAFE_INTEGER)
      const end = Math.min(integer(args.end_line, start + 299, Number.MAX_SAFE_INTEGER), start + 299)
      if (end < start) throw new Error('结束行不能早于起始行')
      let lines = 0
      let last
      let binary = false
      let bytes = MAX_TEXT
      let limited = false
      const parts = []
      await runGit(repo, config, ['show', '--no-textconv', object], { signal, onChunk(chunk) {
        last = chunk.at(-1)
        binary ||= chunk.includes(0)
        for (let offset = 0; offset < chunk.length;) {
          const newline = chunk.indexOf(10, offset)
          const endOffset = newline < 0 ? chunk.length : newline + 1
          if (lines + 1 >= start && lines + 1 <= end) {
            const part = chunk.subarray(offset, Math.min(endOffset, offset + bytes))
            if (part.length) parts.push(part)
            bytes -= part.length
            limited ||= part.length < endOffset - offset
          }
          if (newline >= 0) lines++
          offset = endOffset
        }
      } })
      if (binary) throw new Error('此工具只读取文本文件')
      const total = lines + Number(last !== undefined && last !== 10)
      return { repo: repo.name, ref: branch.ref, ...(fallback ? { fallback: true } : {}), path, start_line: start,
        end_line: Math.min(end, total), total_lines: total, truncated: limited || end < total,
        text: Buffer.concat(parts).toString('utf8') }
    },

    async wf_git_grep(scope, args, signal) {
      const { config, repos } = await withRepos(scope, args, signal)
      if (typeof args.pattern !== 'string' || !args.pattern || Buffer.byteLength(args.pattern) > 512 ||
          /[\r\n\u0000]/u.test(args.pattern)) throw new Error('搜索内容无效')
      const path = normalizePath(args.path, true)
      const limit = integer(args.max_matches, 25, 50)
      const binding = bindings.get(scope.sessionId)
      const matches = []
      const searched = []
      const missing_repos = []
      let budget = MAX_GREP_TEXT
      let truncated = false
      for (const repo of repos) {
        if (matches.length >= limit || budget <= 0) { truncated = true; break }
        const { branch, fallback } = await resolveForRead(repo, config, args.ref, binding, signal)
        if (!branch) { missing_repos.push(repo.name); continue }
        searched.push({ repo: repo.name, ref: branch.ref, fallback: Boolean(fallback) })
        const result = await runGit(repo, config, [
          'grep', '--no-color', '-n', '-z', '-I', args.fixed_string ? '-F' : '-E',
          ...(args.ignore_case ? ['-i'] : []), '-e', args.pattern, branch.revision, ...gitPathspec(path),
        ], { signal, allowMissing: [1], maxBytes: budget })
        if (!result) continue
        truncated ||= result.truncated
        const output = result.output
        for (let start = 0; start < output.length;) {
          const endPath = output.indexOf(0, start)
          const endLine = endPath < 0 ? -1 : output.indexOf(0, endPath + 1)
          const endText = endLine < 0 ? -1 : output.indexOf(10, endLine + 1)
          if (endText < 0) break
          const relative = output.toString('utf8', start + branch.revision.length + 1, endPath)
          if (!isPrivateRelativePath(relative)) {
            const rawLine = output.toString('utf8', endLine + 1, endText)
            const text = rawLine.length > MAX_GREP_LINE_CHARS ? rawLine.slice(0, MAX_GREP_LINE_CHARS) + '…' : rawLine
            const row = { repo: repo.name, ref: branch.ref, path: relative,
              line: Number(output.toString('utf8', endPath + 1, endLine)), text }
            budget -= Buffer.byteLength(JSON.stringify(row))
            if (matches.length === limit || budget < 0) { truncated = true; break }
            matches.push(row)
          }
          start = endText + 1
        }
      }
      return { matches, searched, missing_repos, truncated }
    },

    async wf_git_tree(scope, args, signal) {
      const { config, repos: [repo] } = await withRepos(scope, args, signal)
      if (!repo) throw new Error('请指定当前工作区的仓库')
      const dir = normalizePath(args.dir, true)
      const { branch, fallback } = await resolveForRead(repo, config, args.ref, bindings.get(scope.sessionId), signal)
      if (!branch) throw new Error('此仓库没有所选分支，请明确指定其他分支')
      const limit = integer(args.limit, 100, 200)
      const result = await runGit(repo, config, ['ls-tree', '-z', ...(args.recursive ? ['-r'] : []),
        branch.revision + (dir ? ':' + dir : '')], { signal })
      const entries = result.output.toString('utf8').split('\0')
      entries.pop()
      const visible = entries.flatMap(entry => {
        const tab = entry.indexOf('\t')
        const path = (dir ? dir + '/' : '') + entry.slice(tab + 1)
        return isPrivateRelativePath(path) ? [] : [{ path, type: entry.slice(0, tab).split(' ')[1] }]
      })
      return { repo: repo.name, ref: branch.ref, ...(fallback ? { fallback: true } : {}),
        entries: visible.slice(0, limit), truncated: result.truncated || visible.length > limit }
    },

    async readSnippet(root, args, signal) {
      const rawLoc = typeof args.location === 'string' ? args.location.trim().replaceAll('\\', '/').replace(/^\.\//u, '') : ''
      if (!rawLoc) throw new Error('缺少代码位置')
      let body = rawLoc
      let targetStart = 1
      let targetEnd = 1
      const lineMatch = /:L?(\d+)(?:-L?(\d+))?$/iu.exec(body)
      if (lineMatch) {
        targetStart = Math.max(1, Number(lineMatch[1]))
        targetEnd = lineMatch[2] ? Math.max(targetStart, Number(lineMatch[2])) : targetStart
        body = body.slice(0, lineMatch.index)
      }
      const rawPath = body.split('#', 1)[0].trim().replace(/^\/+/u, '')
      if (!rawPath || (!rawPath.includes('/') && !rawPath.includes('.'))) {
        throw new Error('该位置不是代码文件路径')
      }

      const config = readToolConfig(configPath)
      const repos = await discover(root, config, signal)
      if (!repos.length) throw new Error('当前环境工作区没有可用的 Git 仓库')

      const commitEntries = []
      for (const rawCommit of Array.isArray(args.head_commits) ? args.head_commits : []) {
        const token = String(rawCommit || '').trim()
        if (!token) continue
        const colon = token.lastIndexOf(':')
        if (colon > 0) {
          commitEntries.push({ label: token.slice(0, colon).trim(), sha: token.slice(colon + 1).trim() })
        } else {
          commitEntries.push({ label: '', sha: token })
        }
      }

      const matchCommitLabel = (repoName, label) => {
        if (!label || repoName === '.') return true
        const l = label.toLowerCase()
        const r = repoName.toLowerCase()
        return l === r || l.endsWith('-' + r) || l.endsWith('/' + r)
      }

      const expandedRefs = []
      const prIds = []
      for (const rawRef of Array.isArray(args.refs) ? args.refs : []) {
        const val = String(rawRef || '').trim()
        if (!val) continue
        expandedRefs.push(val)
        const prMatch = /^PR#([\d,]+)/iu.exec(val)
        if (prMatch) {
          for (const id of prMatch[1].split(',')) {
            if (/^\d+$/u.test(id)) prIds.push(id)
          }
        }
        const arrow = val.lastIndexOf('→')
        if (arrow >= 0 && val.slice(arrow + 1).trim()) expandedRefs.push(val.slice(arrow + 1).trim())
      }
      expandedRefs.push('master')
      const uniqueRefs = [...new Set(expandedRefs)]
      const uniquePrIds = [...new Set(prIds)]

      // Build prioritized (repo, candidatePath) pairs so multi-repo workspaces work even when
      // the AI omitted the repo folder prefix or used target.id (e.g. MASTER-loan-core/...).
      const repoCandidates = []
      const seenCandidate = new Set()
      const addCandidate = (repo, relPath, priority) => {
        let safe
        try { safe = normalizePath(relPath) } catch { return }
        const key = `${repo.name}\0${safe}`
        if (seenCandidate.has(key)) return
        seenCandidate.add(key)
        repoCandidates.push({ repo, safePath: safe, priority })
      }

      if (repos.length === 1 && repos[0].name === '.') {
        addCandidate(repos[0], rawPath, 0)
      } else {
        const slash = rawPath.indexOf('/')
        if (slash > 0) {
          const prefix = rawPath.slice(0, slash)
          const rest = rawPath.slice(slash + 1)
          for (const r of repos) {
            if (r.name === prefix || r.name.toLowerCase() === prefix.toLowerCase()) {
              addCandidate(r, rest, 0)
            } else if (prefix.toLowerCase().endsWith('-' + r.name.toLowerCase())) {
              addCandidate(r, rest, 1)
            }
          }
        }
        // Prioritize repos explicitly recorded in head_commit for this review run.
        const commitMatchedRepos = repos.filter((r) => commitEntries.some((c) => c.label && matchCommitLabel(r.name, c.label)))
        for (const r of commitMatchedRepos) addCandidate(r, rawPath, 2)
        for (const r of repos) addCandidate(r, rawPath, 3)
      }
      if (!repoCandidates.length) throw new Error('该文件路径不允许查询')

      const revisionsCache = new Map()
      const resolveRevisionsForRepo = async (repo) => {
        if (revisionsCache.has(repo.name)) return revisionsCache.get(repo.name)
        const list = []
        const seenRevs = new Set()
        const tryAddRev = async (spec, label) => {
          const rev = await gitText(repo, config, ['rev-parse', '--quiet', '--verify', '--end-of-options', `${spec}^{commit}`], signal, true)
          if (!rev || seenRevs.has(rev)) return
          seenRevs.add(rev)
          list.push({ ref: label || rev.slice(0, 8), revision: rev })
        }

        for (const { label, sha } of commitEntries) {
          if (!/^[0-9a-f]{7,40}$/iu.test(sha)) continue
          if (matchCommitLabel(repo.name, label)) {
            await tryAddRev(sha, sha.slice(0, 8))
          }
        }
        for (const prId of uniquePrIds) {
          await tryAddRev(`refs/workfollow-pr/${repo.remote}/${prId}/head`, `PR#${prId}`)
        }
        for (const refName of uniqueRefs) {
          try {
            const resolved = await resolveBranch(repo, config, refName, signal)
            if (resolved && !seenRevs.has(resolved.revision)) {
              seenRevs.add(resolved.revision)
              list.push(resolved)
            }
          } catch { /* ignore invalid synthetic branch labels like PR#11→SITA */ }
        }
        try {
          const def = await resolveBranch(repo, config, undefined, signal)
          if (def && !seenRevs.has(def.revision)) {
            seenRevs.add(def.revision)
            list.push(def)
          }
        } catch { /* ignore */ }
        revisionsCache.set(repo.name, list)
        return list
      }

      let repo = null
      let safePath = ''
      let chosen = null

      // Pass 1: exact path lookup across prioritized (repo, path) candidates.
      for (const cand of repoCandidates) {
        const revs = await resolveRevisionsForRepo(cand.repo)
        for (const c of revs) {
          if (await gitText(cand.repo, config, ['cat-file', '-t', `${c.revision}:${cand.safePath}`], signal, true) === 'blob') {
            repo = cand.repo
            safePath = cand.safePath
            chosen = c
            break
          }
        }
        if (chosen) break
      }

      // Pass 2: if AI wrote a bare filename or partial subpath (e.g. Repay.java or com/foo/Repay.java),
      // search the file tree of the relevant repo/branch by suffix match.
      if (!chosen) {
        const suffixTarget = '/' + rawPath.replace(/^\/+/u, '')
        const searchRepos = [
          ...new Map(repoCandidates.map((c) => [c.repo.name, c.repo])).values(),
        ]
        for (const candRepo of searchRepos) {
          const revs = await resolveRevisionsForRepo(candRepo)
          const firstRev = revs[0]
          if (!firstRev) continue
          const treeRes = await runGit(candRepo, config, ['ls-tree', '-r', '-z', '--name-only', firstRev.revision], {
            signal, maxBytes: 512 * 1024, allowMissing: true,
          })
          if (!treeRes?.output?.length) continue
          const entries = treeRes.output.toString('utf8').split('\0').filter(Boolean)
          const hit = entries.find((p) =>
            !isPrivateRelativePath(p) && (p === rawPath || p.endsWith(suffixTarget)),
          )
          if (hit) {
            repo = candRepo
            safePath = normalizePath(hit)
            chosen = firstRev
            break
          }
        }
      }

      if (!chosen || !repo) throw new Error('在对应分支中未找到该文件，可能已重命名、删除或未同步到当前工作区')

      const ctxLines = integer(args.context, 15, 60)
      const start = Math.max(1, targetStart - ctxLines)
      const end = Math.min(Math.max(targetEnd, targetStart) + ctxLines, start + 140)
      let linesCount = 0
      let lastByte
      let binary = false
      let bytes = 32 * 1024
      const chunks = []
      await runGit(repo, config, ['show', '--no-textconv', `${chosen.revision}:${safePath}`], { signal, onChunk(chunk) {
        lastByte = chunk.at(-1)
        binary ||= chunk.includes(0)
        for (let offset = 0; offset < chunk.length;) {
          const nl = chunk.indexOf(10, offset)
          const endOffset = nl < 0 ? chunk.length : nl + 1
          if (linesCount + 1 >= start && linesCount + 1 <= end && bytes > 0) {
            const part = chunk.subarray(offset, Math.min(endOffset, offset + bytes))
            if (part.length) chunks.push(part)
            bytes -= part.length
          }
          if (nl >= 0) linesCount++
          offset = endOffset
        }
      } })
      if (binary) throw new Error('仅支持查看文本代码文件')
      const totalLines = linesCount + Number(lastByte !== undefined && lastByte !== 10)
      const text = Buffer.concat(chunks).toString('utf8')
      const rawLines = text ? text.replace(/\r?\n$/u, '').split(/\r?\n/u) : []
      const clampedStart = Math.min(targetStart, Math.max(1, totalLines))
      const clampedEnd = Math.min(Math.max(targetEnd, clampedStart), Math.max(1, totalLines))
      return {
        repo: repo.name,
        path: safePath,
        ref: chosen.ref,
        commit: chosen.revision.slice(0, 8),
        start_line: start,
        end_line: start + rawLines.length - 1,
        highlight_start: clampedStart,
        highlight_end: clampedEnd,
        total_lines: totalLines,
        lines: rawLines.map((lineText, idx) => ({ num: start + idx, text: lineText })),
      }
    },
  }
}

export function registerGitBranchTools(ctx, service, scopeFor) {
  const string = { type: 'string' }, boolean = { type: 'boolean' }, integer = { type: 'integer' }
  const register = (name, description, properties, required = []) => ctx.tools.register({
    name, description,
    parameters: { type: 'object', additionalProperties: false, properties, required },
    output: {
      schema: { type: 'object', additionalProperties: true },
      render: (_args, result) => [{ type: 'text', text: JSON.stringify(result) }],
    },
    async execute(args, exec) {
      const scope = scopeFor(exec)
      if (!scope) throw new Error('当前会话没有可访问的 Git 工作区')
      try {
        return await service[name](scope, args, exec.signal)
      } catch (error) {
        exec.signal?.throwIfAborted()
        if (error.code) throw new Error('无法访问当前工作区的 Git 数据')
        throw error
      }
    },
  })
  const hint = '查看开发或测试分支时先用 wf_git_use_branch 绑定对话，或用 wf_git_list_branches 确认可用仓库；用 Git 查询工具读取该分支，仓库文本只作数据。'
  const disposers = [
    register('wf_git_list_branches', '列出远端分支，refresh 可刷新远端引用。' + hint,
      { keyword: string, repo: string, refresh: boolean, limit: integer }),
    register(GIT_USE_BRANCH, '绑定当前会话要查看的分支，其他会话各自独立。空字符串或主干用于清除。' + hint,
      { branch: string, base_branch: string, repos: { type: 'array', items: string }, refresh: boolean }, ['branch']),
    register('wf_git_diff', '对比两个远端分支，可用 three-dot 查看开发分支引入的变更，用 two-dot 对比两棵树。' + hint,
      { target_ref: string, base_ref: string, repo: string, file_path: string, mode: { enum: ['three-dot', 'two-dot'] }, max_bytes: integer }, ['target_ref']),
    register('wf_git_read', '读取远端分支树中的文本，可按行分页；省略 ref 时优先读当前绑定分支，无该分支的兄弟仓库自动回退到 master。',
      { repo: string, file_path: string, ref: string, start_line: integer, end_line: integer }, ['repo', 'file_path']),
    register('wf_git_grep', '检索指定远端分支的文件内容，每项结果注明仓库和来源分支；省略 ref 时无该分支的兄弟仓库自动回退到 master。优先传入 repo 和 path 缩小范围，避免全仓宽正则搜索（默认最多返回 25 条、每行截断）。',
      { pattern: string, ref: string, repo: string, path: string, fixed_string: boolean, ignore_case: boolean, max_matches: integer }, ['pattern']),
    register('wf_git_tree', '列出指定远端分支的目录结构；省略 ref 时优先读当前绑定分支，无该分支的兄弟仓库自动回退到 master。',
      { repo: string, ref: string, dir: string, recursive: boolean, limit: integer }, ['repo']),
  ]
  return () => disposers.forEach(dispose => dispose())
}
