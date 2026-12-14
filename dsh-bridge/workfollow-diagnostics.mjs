import { spawn } from 'node:child_process';
import { existsSync, lstatSync, realpathSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';

export const DIAGNOSTIC_TOOLS = Object.freeze([
  'wf_diag_list_log_sources',
  'wf_diag_search_logs',
  'wf_diag_describe_db',
  'wf_diag_query_db',
]);

const ID_RE = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,79}$/u;
const DB_NAME_RE = /^[A-Za-z0-9_$#][A-Za-z0-9_$#.-]{0,127}$/u;
const RECEIPT_RE = /^[a-f0-9]{64}$/u;
const LEVELS = new Set(['TRACE', 'DEBUG', 'INFO', 'WARN', 'WARNING', 'ERROR', 'FATAL']);
const FORBIDDEN_ENV_PREFIXES = ['WORKFOLLOW_', 'WF_DSH_', 'KB_GATEWAY_', 'PYTHON'];
const MAX_STDOUT_BYTES = 512 * 1024;
const MAX_STDERR_BYTES = 16 * 1024;
const MAX_SQL_BYTES = 16 * 1024;
const MAX_METADATA_CACHE_ENTRIES = 128;

function createSemaphore(maxConcurrent, maxQueue) {
  let active = 0;
  const queue = [];

  function release() {
    active = Math.max(0, active - 1);
    while (active < maxConcurrent && queue.length > 0) {
      const next = queue.shift();
      if (next.settled) continue;
      next.settled = true;
      next.cleanup();
      active += 1;
      next.resolve();
    }
  }

  async function acquire(signal) {
    if (signal?.aborted) throw new Error('查询已取消');
    if (active < maxConcurrent) {
      active += 1;
      return release;
    }
    if (queue.length >= maxQueue) {
      throw new Error('当前只读诊断并发队列已满，请稍后重试');
    }
    await new Promise((resolveWait, rejectWait) => {
      const waiter = {
        settled: false,
        resolve: resolveWait,
        cleanup: () => {},
      };
      const onAbort = () => {
        if (waiter.settled) return;
        waiter.settled = true;
        const index = queue.indexOf(waiter);
        if (index >= 0) queue.splice(index, 1);
        rejectWait(new Error('查询已取消'));
      };
      if (signal) {
        signal.addEventListener('abort', onAbort, { once: true });
        waiter.cleanup = () => signal.removeEventListener('abort', onAbort);
      }
      queue.push(waiter);
    });
    return release;
  }

  return { acquire };
}

function awaitWithSignal(promise, signal) {
  if (!signal) return promise;
  if (signal.aborted) return Promise.reject(new Error('查询已取消'));
  return new Promise((resolveResult, rejectResult) => {
    const onAbort = () => rejectResult(new Error('查询已取消'));
    signal.addEventListener('abort', onAbort, { once: true });
    promise.then(
      (value) => {
        signal.removeEventListener('abort', onAbort);
        resolveResult(value);
      },
      (error) => {
        signal.removeEventListener('abort', onAbort);
        rejectResult(error);
      },
    );
  });
}

function isPlainRecord(value) {
  if (typeof value !== 'object' || value === null || Array.isArray(value)) return false;
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

function safeId(value, label) {
  if (typeof value !== 'string' || !ID_RE.test(value)) {
    throw new Error(`${label}格式无效，只能包含字母、数字和 _ . -`);
  }
  return value;
}

function safeDbObject(value, label) {
  if (typeof value !== 'string' || !DB_NAME_RE.test(value)) {
    throw new Error(`${label}名称无效`);
  }
  return value;
}

function safeFilterValue(value, label) {
  if (typeof value !== 'string' || !value || value.length > 200 || /[\r\n\0]/u.test(value)) {
    throw new Error(`${label}无效`);
  }
  return value;
}

function safeTimestamp(value, label) {
  if (typeof value !== 'string' || !value || value.length > 64 || value.startsWith('-') || /[\s\0]/u.test(value)) {
    throw new Error(`${label}必须是带时区的 ISO 时间字符串`);
  }
  return value;
}

function safeLimit(value, fallback = 30) {
  if (value === undefined) return fallback;
  if (!Number.isSafeInteger(value) || value < 1 || value > 100) {
    throw new Error('limit 必须是 1 到 100 的整数');
  }
  return value;
}

function isRegularFile(filePath) {
  try {
    return lstatSync(filePath).isFile();
  } catch {
    return false;
  }
}

function resolveRegularFile(filePath) {
  if (!filePath || !existsSync(filePath)) return undefined;
  try {
    const canonical = realpathSync.native(filePath);
    return isRegularFile(canonical) ? canonical : undefined;
  } catch {
    return undefined;
  }
}

function findDiagnosticsScript(configuredPath, configDir, skillDirs, workspaceRoot) {
  const candidates = [];
  if (configuredPath) {
    candidates.push(resolve(configDir, configuredPath));
  } else {
    for (const dir of skillDirs) {
      candidates.push(join(dir, 'knowledge-log-analysis', 'scripts', 'diagnostics.py'));
      candidates.push(join(dir, 'scripts', 'diagnostics.py'));
    }
    if (workspaceRoot) {
      candidates.push(join(workspaceRoot, '.agents', 'skills', 'knowledge-log-analysis', 'scripts', 'diagnostics.py'));
    }
  }
  for (const candidate of candidates) {
    const resolved = resolveRegularFile(candidate);
    if (resolved) return resolved;
  }
  return undefined;
}

function sanitizeExtraEnv(raw) {
  const out = {};
  if (!isPlainRecord(raw)) return out;
  for (const [key, value] of Object.entries(raw)) {
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/u.test(key)) continue;
    const upper = key.toUpperCase();
    if (FORBIDDEN_ENV_PREFIXES.some((prefix) => upper.startsWith(prefix))) continue;
    if (typeof value !== 'string' || value.includes('\0')) continue;
    out[key] = value;
  }
  return out;
}

function sanitizeErrorMessage(stderr, exitCode) {
  const text = stderr.trim();
  const rejected = /Knowledge base rejected:\s*([^\r\n]+)/u.exec(text);
  if (rejected) return rejected[1].trim();
  if (/No module named ['"]fcntl['"]|module 'os' has no attribute 'geteuid'/u.test(text)) {
    return '当前只读诊断脚本依赖 Linux/macOS 环境（fcntl/geteuid）；Windows 主机请在 bridge.json 的 diagnostics 中配置通过 WSL 运行或适配诊断脚本。';
  }
  if (/No module named ['"]oracledb['"]/u.test(text)) {
    return '诊断环境未安装 oracledb 驱动，请联系管理员配置。';
  }
  if (/ENOENT/u.test(text)) {
    return '未找到 Python 运行时，请在 bridge.json 的 diagnostics.python_bin 中配置可用路径。';
  }
  return `只读诊断命令执行失败（退出码 ${exitCode ?? '未知'}），请联系管理员检查 kb-env.json 与运行环境。`;
}

function runSubprocess({ command, args, cwd, env, stdinText, timeoutMs, signal }) {
  return new Promise((resolveRun, rejectRun) => {
    if (signal?.aborted) {
      rejectRun(new Error('查询已取消'));
      return;
    }
    const child = spawn(command, args, {
      cwd,
      env,
      stdio: ['pipe', 'pipe', 'pipe'],
      windowsHide: true,
    });
    const stdoutParts = [];
    const stderrParts = [];
    let stdoutBytes = 0;
    let stderrBytes = 0;
    let stdoutOverflow = false;
    let settled = false;
    let timedOut = false;

    const cleanup = () => {
      clearTimeout(timer);
      signal?.removeEventListener('abort', onAbort);
    };
    const finish = (err, value) => {
      if (settled) return;
      settled = true;
      cleanup();
      if (err) rejectRun(err);
      else resolveRun(value);
    };
    const killChild = () => {
      try {
        child.kill('SIGKILL');
      } catch {
        // Ignore already-exited child.
      }
    };
    const onAbort = () => {
      killChild();
      finish(new Error('查询已取消'));
    };
    const timer = setTimeout(() => {
      timedOut = true;
      killChild();
      finish(new Error('只读诊断查询超时，请缩小时间窗或查询范围后重试'));
    }, timeoutMs);
    timer.unref?.();
    signal?.addEventListener('abort', onAbort, { once: true });

    child.stdout.on('data', (chunk) => {
      if (stdoutBytes + chunk.length > MAX_STDOUT_BYTES) {
        stdoutOverflow = true;
        killChild();
        return;
      }
      stdoutParts.push(chunk);
      stdoutBytes += chunk.length;
    });
    child.stderr.on('data', (chunk) => {
      if (stderrBytes >= MAX_STDERR_BYTES) return;
      const slice = chunk.subarray(0, MAX_STDERR_BYTES - stderrBytes);
      stderrParts.push(slice);
      stderrBytes += slice.length;
    });
    child.on('error', (error) => {
      if (error.code === 'ENOENT') {
        finish(new Error('未找到 Python 运行时，请在 bridge.json 的 diagnostics.python_bin 中配置可用路径。'));
      } else {
        finish(new Error('无法启动只读诊断进程'));
      }
    });
    child.on('close', (code) => {
      if (timedOut) return;
      if (stdoutOverflow) {
        finish(new Error('只读诊断返回结果超过 512 KiB 上限，请缩小查询范围或降低 limit'));
        return;
      }
      finish(null, {
        code,
        stdout: Buffer.concat(stdoutParts).toString('utf8'),
        stderr: Buffer.concat(stderrParts).toString('utf8'),
      });
    });

    child.stdin.on('error', () => {});
    if (stdinText !== undefined) child.stdin.end(stdinText, 'utf8');
    else child.stdin.end();
  });
}

export function createDiagnosticsService({ configPath, configDir = dirname(resolve(configPath)), skillDirs = [], diagnostics = {} }) {
  const raw = isPlainRecord(diagnostics) ? diagnostics : {};
  const enabled = raw.enabled !== false;
  const pythonBin = typeof raw.python_bin === 'string' && raw.python_bin.trim()
    ? raw.python_bin.trim()
    : (process.platform === 'win32' ? 'python' : 'python3');
  const pythonArgs = Array.isArray(raw.python_args)
    ? raw.python_args.filter((item) => typeof item === 'string' && item.length > 0 && !item.includes('\0'))
    : [];
  const configuredScript = typeof raw.script_path === 'string' && raw.script_path.trim() ? raw.script_path.trim() : '';
  const configuredEnvFile = typeof raw.env_file === 'string' && raw.env_file.trim() ? raw.env_file.trim() : '';
  const envFilesByEnv = isPlainRecord(raw.env_files_by_env) ? raw.env_files_by_env : {};
  const timeoutSec = Number(raw.timeout_seconds ?? 60);
  const timeoutMs = Number.isFinite(timeoutSec) && timeoutSec >= 5 && timeoutSec <= 300
    ? Math.round(timeoutSec * 1000)
    : 60_000;
  const maxConcurrentRaw = Number(raw.max_concurrent ?? 2);
  const maxConcurrent = Number.isInteger(maxConcurrentRaw) && maxConcurrentRaw >= 1 && maxConcurrentRaw <= 20
    ? maxConcurrentRaw
    : 2;
  const maxQueueRaw = Number(raw.max_queue_size ?? 16);
  const maxQueue = Number.isInteger(maxQueueRaw) && maxQueueRaw >= 0 && maxQueueRaw <= 100
    ? maxQueueRaw
    : 16;
  const cacheTtlSec = Number(raw.metadata_cache_ttl_seconds ?? 60);
  const metadataCacheTtlMs = Number.isFinite(cacheTtlSec) && cacheTtlSec >= 0 && cacheTtlSec <= 600
    ? Math.round(cacheTtlSec * 1000)
    : 60_000;
  const extraEnv = sanitizeExtraEnv(raw.extra_env);
  const semaphore = createSemaphore(maxConcurrent, maxQueue);
  const metadataCache = new Map();
  const inFlightMetadata = new Map();

  function resolveEnvFile(scope) {
    const byEnv = scope?.envCode && typeof envFilesByEnv[scope.envCode] === 'string'
      ? envFilesByEnv[scope.envCode].trim()
      : '';
    const candidates = [];
    if (byEnv) candidates.push(resolve(configDir, byEnv));
    else if (configuredEnvFile) candidates.push(resolve(configDir, configuredEnvFile));
    else {
      candidates.push(join(configDir, '.secrets', 'kb-env.json'));
      if (scope?.root) candidates.push(join(scope.root, 'kb-env.json'));
    }
    for (const candidate of candidates) {
      const resolved = resolveRegularFile(candidate);
      if (resolved) return resolved;
    }
    return undefined;
  }

  function fileStamp(filePath) {
    try {
      const info = statSync(filePath);
      return `${Math.trunc(info.mtimeMs)}:${info.size}`;
    } catch {
      return '0:0';
    }
  }

  function readCachedMetadata(key, now) {
    const entry = metadataCache.get(key);
    if (!entry) return undefined;
    if (now >= entry.expiresAt) {
      metadataCache.delete(key);
      return undefined;
    }
    return structuredClone(entry.value);
  }

  function writeCachedMetadata(key, value, now) {
    if (metadataCacheTtlMs <= 0) return;
    if (metadataCache.has(key)) metadataCache.delete(key);
    while (metadataCache.size >= MAX_METADATA_CACHE_ENTRIES) {
      const oldest = metadataCache.keys().next().value;
      if (oldest === undefined) break;
      metadataCache.delete(oldest);
    }
    metadataCache.set(key, { value: structuredClone(value), expiresAt: now + metadataCacheTtlMs });
  }

  async function executeCli(scope, subcommand, cliArgs, { stdinJson, allowExitOne = false, cacheable = false, signal } = {}) {
    if (!enabled) {
      throw new Error('管理员已在桥接配置中关闭只读日志与查库功能');
    }
    const scriptPath = findDiagnosticsScript(configuredScript, configDir, skillDirs, scope?.root);
    if (!scriptPath) {
      throw new Error('未找到只读诊断脚本 diagnostics.py，请联系管理员在 bridge.json 配置 diagnostics.script_path 或 custom_skill_dirs');
    }
    const envFile = resolveEnvFile(scope);
    if (!envFile) {
      throw new Error('未找到只读诊断配置文件 kb-env.json，请联系管理员在 bridge.json 配置 diagnostics.env_file');
    }

    const baseEnv = { ...process.env };
    for (const key of Object.keys(baseEnv)) {
      const upper = key.toUpperCase();
      if (upper.startsWith('WORKFOLLOW_') || upper.startsWith('WF_DSH_') || upper.startsWith('KB_GATEWAY_')) {
        delete baseEnv[key];
      }
    }
    const subprocessEnv = {
      ...baseEnv,
      ...extraEnv,
      PYTHONIOENCODING: 'utf-8',
      PYTHONUTF8: '1',
    };

    const fullArgs = [...pythonArgs, '-B', scriptPath, '--env', envFile, subcommand, ...cliArgs];
    const stdinText = stdinJson === undefined ? undefined : JSON.stringify(stdinJson);

    const runLocked = async (runSignal) => {
      const release = await semaphore.acquire(runSignal);
      try {
        const { code, stdout, stderr } = await runSubprocess({
          command: pythonBin,
          args: fullArgs,
          cwd: dirname(envFile),
          env: subprocessEnv,
          stdinText,
          timeoutMs,
          signal: runSignal,
        });

        if (code === 0 || (allowExitOne && code === 1)) {
          let parsed;
          try {
            parsed = JSON.parse(stdout);
          } catch {
            throw new Error('只读诊断工具返回了非法的 JSON 数据');
          }
          return code === 1 && isPlainRecord(parsed) ? { ...parsed, partial_failure: true } : parsed;
        }
        throw new Error(sanitizeErrorMessage(stderr, code));
      } finally {
        release();
      }
    };

    if (!cacheable || metadataCacheTtlMs <= 0 || stdinText !== undefined) {
      return runLocked(signal);
    }

    const cacheKey = `${scriptPath}\0${envFile}\0${fileStamp(envFile)}\0${subcommand}\0${JSON.stringify(cliArgs)}`;
    const now = Date.now();
    const cached = readCachedMetadata(cacheKey, now);
    if (cached !== undefined) return cached;

    let shared = inFlightMetadata.get(cacheKey);
    if (!shared) {
      shared = runLocked(undefined)
        .then((result) => {
          writeCachedMetadata(cacheKey, result, Date.now());
          return result;
        })
        .finally(() => {
          inFlightMetadata.delete(cacheKey);
        });
      inFlightMetadata.set(cacheKey, shared);
    }
    return structuredClone(await awaitWithSignal(shared, signal));
  }

  return {
    async wf_diag_list_log_sources(scope, args, signal) {
      const cliArgs = [];
      if (args.system !== undefined && args.system !== '') cliArgs.push(`--system=${safeId(args.system, 'system')}`);
      if (args.application !== undefined && args.application !== '') {
        cliArgs.push(`--application=${safeId(args.application, 'application')}`);
      }
      return executeCli(scope, 'list-log-sources', cliArgs, { cacheable: true, signal });
    },

    async wf_diag_search_logs(scope, args, signal) {
      const application = safeId(args.application, 'application');
      const start = safeTimestamp(args.start, 'start');
      const end = safeTimestamp(args.end, 'end');
      if (!Array.isArray(args.sources) || args.sources.length === 0 || args.sources.length > 20) {
        throw new Error('sources 必须提供 1 到 20 个已登记的日志来源 ID');
      }
      const sources = args.sources.map((item) => safeId(item, 'source'));
      const cliArgs = [`--application=${application}`, `--start=${start}`, `--end=${end}`];
      if (args.system !== undefined && args.system !== '') cliArgs.push(`--system=${safeId(args.system, 'system')}`);
      for (const source of sources) cliArgs.push(`--source=${source}`);
      if (args.trace_id !== undefined && args.trace_id !== '') {
        cliArgs.push(`--trace-id=${safeFilterValue(args.trace_id, 'trace_id')}`);
      }
      if (args.business_id !== undefined && args.business_id !== '') {
        cliArgs.push(`--business-id=${safeFilterValue(args.business_id, 'business_id')}`);
      }
      const transport = args.transport ?? 'local';
      if (!['local', 'remote', 'sftp'].includes(transport)) {
        throw new Error('transport 只能是 local、remote 或 sftp');
      }
      if (args.receipt_id !== undefined && args.receipt_id !== '') {
        if (transport !== 'local') throw new Error('receipt_id 只能与 local 传输方式一起使用');
        if (typeof args.receipt_id !== 'string' || !RECEIPT_RE.test(args.receipt_id)) {
          throw new Error('receipt_id 必须是 64 位小写十六进制 SHA-256');
        }
        cliArgs.push(`--receipt-id=${args.receipt_id}`);
      } else if (transport === 'remote') {
        cliArgs.push('--remote');
      } else if (transport === 'sftp') {
        cliArgs.push('--sftp');
      }
      if (args.levels !== undefined) {
        if (!Array.isArray(args.levels) || args.levels.length > 10) {
          throw new Error('levels 必须是日志级别列表');
        }
        for (const rawLevel of args.levels) {
          const level = typeof rawLevel === 'string' ? rawLevel.trim().toUpperCase() : '';
          if (!LEVELS.has(level)) throw new Error(`不支持的日志级别：${String(rawLevel)}`);
          cliArgs.push(`--level=${level}`);
        }
      }
      cliArgs.push(`--limit=${safeLimit(args.limit, 30)}`);
      return executeCli(scope, 'search-logs', cliArgs, { allowExitOne: true, signal });
    },

    async wf_diag_describe_db(scope, args, signal) {
      const cliArgs = [
        `--application=${safeId(args.application, 'application')}`,
        `--environment=${safeId(args.environment, 'environment')}`,
      ];
      if (args.system !== undefined && args.system !== '') cliArgs.push(`--system=${safeId(args.system, 'system')}`);
      if (args.schema !== undefined && args.schema !== '') cliArgs.push(`--schema=${safeDbObject(args.schema, 'schema')}`);
      if (args.table !== undefined && args.table !== '') cliArgs.push(`--table=${safeDbObject(args.table, 'table')}`);
      return executeCli(scope, 'describe-db', cliArgs, { cacheable: true, signal });
    },

    async wf_diag_query_db(scope, args, signal) {
      if (typeof args.sql !== 'string' || !args.sql.trim() || Buffer.byteLength(args.sql, 'utf8') > MAX_SQL_BYTES) {
        throw new Error('sql 必须是非空单条只读 SELECT 语句（最多 16 KiB）');
      }
      const params = args.params ?? {};
      if (!isPlainRecord(params)) throw new Error('params 必须是键值映射对象');
      const cliArgs = [
        `--application=${safeId(args.application, 'application')}`,
        `--environment=${safeId(args.environment, 'environment')}`,
        `--limit=${safeLimit(args.limit, 30)}`,
      ];
      if (args.system !== undefined && args.system !== '') cliArgs.push(`--system=${safeId(args.system, 'system')}`);
      return executeCli(scope, 'query-db', cliArgs, {
        stdinJson: { sql: args.sql, params },
        signal,
      });
    },
  };
}

export function registerDiagnosticsTools(ctx, service, scopeFor) {
  const string = { type: 'string' };
  const integer = { type: 'integer' };
  const output = {
    schema: { type: 'object', additionalProperties: true },
    render: (_args, result) => [{ type: 'text', text: JSON.stringify(result) }],
  };

  function register(name, description, properties, required = []) {
    return ctx.tools.register({
      name,
      description,
      parameters: { type: 'object', properties, required, additionalProperties: false },
      output,
      async execute(args, exec) {
        const scope = scopeFor(exec, name, args);
        if (!scope) throw new Error('当前会话无法执行只读日志与查库工具');
        return service[name](scope, args, exec.signal);
      },
    });
  }

  const disposers = [
    register(
      'wf_diag_list_log_sources',
      '发现已登记的诊断应用及其日志来源、读取方式和可查字段。排查具体故障且无 bash 权限时，请优先使用 wf_diag_* 工具替代命令行运行 diagnostics.py。',
      {
        system: { ...string, description: '可选系统 ID 校验。' },
        application: { ...string, description: '可选应用 ID；省略时列出全部已登记应用。' },
      },
    ),
    register(
      'wf_diag_search_logs',
      '按时间窗（带时区，最长 24 小时）和请求号或业务单号只读检索已登记的应用日志来源。支持 local、remote（HTTPS 导出）、sftp 读取方式。',
      {
        system: { ...string, description: '可选系统 ID 校验。' },
        application: { ...string, description: '已登记的应用 ID。' },
        sources: { type: 'array', items: string, description: '一个或多个已登记的日志来源 ID。' },
        start: { ...string, description: '起始时间（含时区，如 2026-11-24T10:00:00+08:00）。' },
        end: { ...string, description: '结束时间（含时区，左闭右开）。' },
        trace_id: { ...string, description: '可选请求号精确过滤。' },
        business_id: { ...string, description: '可选业务单号精确过滤（保留前导零）。' },
        transport: { type: 'string', enum: ['local', 'remote', 'sftp'], description: '读取方式，默认 local。' },
        receipt_id: { ...string, description: '仅 local 方式可用：已登记的 64 位 SHA-256 采集凭条 ID。' },
        levels: { type: 'array', items: string, description: '日志级别列表，如 ["INFO","WARN","ERROR","FATAL"]。' },
        limit: { ...integer, description: '最多返回条数，1~100，默认 30。' },
      },
      ['application', 'sources', 'start', 'end'],
    ),
    register(
      'wf_diag_describe_db',
      '查看已授权只读数据库的表、字段、类型、主键与外键元数据。执行 query 前请先调用本工具核对表名与字段名。',
      {
        system: { ...string, description: '可选系统 ID 校验。' },
        application: { ...string, description: '已登记的应用 ID。' },
        environment: { ...string, description: '已登记的数据库环境名（如 uat、sitb）。' },
        schema: { ...string, description: '可选 Schema 过滤（Oracle 常用）。' },
        table: { ...string, description: '可选表名过滤。' },
      },
      ['application', 'environment'],
    ),
    register(
      'wf_diag_query_db',
      '对已登记的只读诊断数据库执行单条参数化 SELECT 查询（使用命名绑定参数 :name，严禁拼接业务单号）。',
      {
        system: { ...string, description: '可选系统 ID 校验。' },
        application: { ...string, description: '已登记的应用 ID。' },
        environment: { ...string, description: '已登记的数据库环境名（如 uat、sitb）。' },
        sql: { ...string, description: '单条只读 SELECT 语句（使用命名绑定参数）。' },
        params: { type: 'object', additionalProperties: true, description: '命名绑定参数键值对象。' },
        limit: { ...integer, description: '最多返回行数，1~100，默认 30。' },
      },
      ['application', 'environment', 'sql'],
    ),
  ];

  return () => {
    for (const dispose of disposers.reverse()) dispose();
  };
}
