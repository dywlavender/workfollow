import { randomUUID } from 'node:crypto';
import {
  closeSync, constants, fstatSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync,
  realpathSync, renameSync, rmdirSync, unlinkSync, writeFileSync,
} from 'node:fs';
import { dirname, extname, isAbsolute, relative, resolve, sep } from 'node:path';

const MiB = 1024 * 1024;
const DAY = 24 * 60 * 60 * 1000;
const MAX_FILE = 10 * MiB;
const MAX_USER = 200 * MiB;
const TEXT_EXTENSIONS = new Set(['.md', '.txt', '.json', '.csv', '.tsv', '.yaml', '.yml', '.xml', '.sql', '.html', '.log']);
const PRIVATE_NAMES = [
  '.git', '.dsh', '.dsh-home', '.secrets', '.automation-state', '.credentials.yaml', '.credentials.yml',
  '.env', '.env.*', '.ssh', '.npmrc', 'bridge.json', 'automation.json', 'workfollow-*.json',
];

export const isSafeId = (id) => typeof id === 'string' && /^[A-Za-z0-9_-]{1,128}$/.test(id);
export const isReportShareId = (id) => typeof id === 'string' &&
  /^share-[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/u.test(id);

export function isSafeFilename(name) {
  return typeof name === 'string' && Buffer.byteLength(name) <= 240 &&
    !/[\\/:*?"<>|\u0000-\u001f\u007f]/u.test(name) && !/^[. ]|[. ]$/u.test(name) &&
    !/^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])\s*\./iu.test(name) &&
    TEXT_EXTENSIONS.has(extname(name).toLowerCase());
}

function stat(path) {
  return lstatSync(path, { throwIfNoEntry: false });
}

function directory(path, create) {
  if (create && !stat(path)) mkdirSync(path, { mode: 0o700 });
  return stat(path)?.isDirectory() === true;
}

function under(root, path) {
  const normalize = (value) => process.platform === 'win32' ? value.toLowerCase() : value;
  const rel = relative(normalize(root), normalize(path));
  return rel === '' || (!isAbsolute(rel) && rel !== '..' && !rel.startsWith(`..${sep}`));
}

function real(path) {
  try {
    return realpathSync.native(path);
  } catch {
    return undefined;
  }
}

function hasPrivateName(root, path) {
  return relative(root, path).split(sep).some((part) => {
    const name = part.toLowerCase();
    return PRIVATE_NAMES.includes(name) || name.startsWith('.env.') ||
      (name.startsWith('workfollow-') && name.endsWith('.json'));
  });
}

export function createFileFence({ environments, skillDirs, home, stateDir, configPath }) {
  function ownPrivateRoot(record) {
    return !record.isScheduled && isSafeId(record.userId) ? resolve(home, 'user-files', record.userId) : undefined;
  }

  function forbiddenRoots(record) {
    return [home, stateDir, configPath, ...Object.values(environments)
      .filter(({ code }) => code !== record.envCode).map(({ path }) => path)];
  }

  function readTarget(record, path, base = environments[record?.envCode]?.path) {
    if (!record || !base || typeof path !== 'string' || !path || path.includes('\0')) return undefined;
    if (process.platform === 'win32' && (/^[\\/]{2}[?.][\\/]/u.test(path) || path.replace(/^[a-z]:[\\/]/iu, '').includes(':'))) {
      return undefined;
    }
    const requested = resolve(base, path);
    const canonical = real(requested);
    if (!canonical) return undefined;
    const privateRoot = ownPrivateRoot(record);
    const canonicalPrivateRoot = privateRoot && resolve(real(home) ?? home, 'user-files', record.userId);
    if (privateRoot && real(privateRoot) === canonicalPrivateRoot && under(canonicalPrivateRoot, canonical) &&
        (under(privateRoot, requested) || under(canonicalPrivateRoot, requested))) {
      return { path: canonical, root: canonicalPrivateRoot };
    }
    for (const path of forbiddenRoots(record)) {
      const root = real(path) ?? path;
      if (under(path, requested) || under(root, canonical)) return undefined;
    }
    for (const path of [environments[record.envCode]?.path, ...skillDirs]) {
      const root = path && real(path);
      if (root && under(root, canonical) && !hasPrivateName(root, canonical)) return { path: canonical, root };
    }
    return undefined;
  }

  function searchExclusions(cwd) {
    const blocked = Object.values(environments).map(({ path }) => real(path) ?? path)
      .concat([real(home) ?? home, real(stateDir) ?? stateDir, real(configPath) ?? configPath]);
    const paths = blocked.filter((path) => path !== cwd && under(cwd, path)).map((path) => {
      return '/' + relative(cwd, path).split(sep).map((part) => part.replace(/[\\*?\[\]{}!]/gu, '\\$&')).join('/');
    });
    return [...PRIVATE_NAMES.map((name) => `**/${name}`), ...paths]
      .flatMap((path) => [`--glob=!${path}`, `--glob=!${path}/**`]);
  }

  return {
    readTarget, searchExclusions,
    resolveRead: (record, path, base) => readTarget(record, path, base)?.path,
  };
}

export function createUserFiles(home, { ttlDays = 7 } = {}) {
  const root = resolve(home, 'user-files');
  const shares = resolve(home, 'workfollow-user-file-shares');
  const ttl = ttlDays * DAY;

  function sessionDirectory(userId, sessionId, create) {
    if (!isSafeId(userId) || !isSafeId(sessionId)) return undefined;
    const user = resolve(root, userId);
    const session = resolve(user, sessionId);
    if (!directory(root, create) || !directory(user, create) || !directory(session, create)) return undefined;
    return session;
  }

  function walkUser(user, visit) {
    for (const session of readdirSync(user, { withFileTypes: true })) {
      if (!session.isDirectory()) continue;
      const folder = resolve(user, session.name);
      for (const file of readdirSync(folder, { withFileTypes: true })) {
        if (!file.isFile()) continue;
        const path = resolve(folder, file.name);
        const info = stat(path);
        if (info?.isFile()) visit(path, info);
      }
    }
  }

  function save(userId, sessionId, { filename, content, overwrite = false }) {
    if (!isSafeFilename(filename) || typeof content !== 'string') throw new Error('文件名或内容无效。');
    const bytes = Buffer.byteLength(content);
    if (bytes > MAX_FILE) throw new Error('单个文件不能超过 10 MiB。');
    const session = sessionDirectory(userId, sessionId, true);
    if (!session) throw new Error('无法使用当前会话的临时目录。');
    const path = resolve(session, filename);
    const previous = stat(path);
    if (previous && (!previous.isFile() || !overwrite)) throw new Error('文件已存在，请改名或明确覆盖。');
    let total = 0;
    walkUser(dirname(session), (_path, info) => { total += info.size; });
    if (total - (previous?.size ?? 0) + bytes > MAX_USER) throw new Error('用户临时文件总量不能超过 200 MiB。');

    // Only this service writes here. A synchronous replacement keeps the quota and
    // overwrite decision atomic across this process and never writes through a link.
    const id = `share-${randomUUID()}`;
    const temp = resolve(session, `.${id}.tmp`);
    if (!directory(shares, true)) throw new Error('无法生成报告下载链接。');
    const sharePath = resolve(shares, `${id}.json`);
    try {
      writeFileSync(temp, content, { encoding: 'utf8', flag: 'wx', mode: 0o600 });
      const { dev, ino, size, mtimeMs } = stat(temp);
      // Bind a link to the staged file. Replacing the report must not give
      // recipients of an older link access to the replacement.
      writeFileSync(sharePath, JSON.stringify({ userId, sessionId, filename, dev, ino, size, mtimeMs }), {
        encoding: 'utf8', flag: 'wx', mode: 0o600,
      });
      try {
        renameSync(temp, path);
      } catch (error) {
        unlinkSync(sharePath);
        throw error;
      }
    } finally {
      if (stat(temp)) unlinkSync(temp);
    }
    return { url: `/api/dsh/user-files/${id}/${encodeURIComponent(filename)}`, bytes };
  }

  function open(userId, sessionId, filename, now = Date.now(), share) {
    if (!isSafeFilename(filename)) return undefined;
    const session = sessionDirectory(userId, sessionId, false);
    if (!session) return undefined;
    const path = resolve(session, filename);
    if (!stat(path)?.isFile()) return undefined;
    const fd = openSync(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
    const info = fstatSync(fd);
    const matchesShare = !share || (info.dev === share.dev && info.ino === share.ino &&
      info.size === share.size && info.mtimeMs === share.mtimeMs);
    if (info.isFile() && now - info.mtimeMs <= ttl && matchesShare) return { fd, size: info.size };
    closeSync(fd);
    return undefined;
  }

  function openShared(id, filename, now = Date.now()) {
    if (!isReportShareId(id) || !isSafeFilename(filename) || !directory(shares, false)) return undefined;
    const path = resolve(shares, `${id}.json`);
    const info = stat(path);
    if (!info?.isFile() || now - info.mtimeMs > ttl) return undefined;
    let share;
    try {
      share = JSON.parse(readFileSync(path, 'utf8'));
    } catch {
      return undefined;
    }
    if (share?.filename !== filename) return undefined;
    return open(share.userId, share.sessionId, filename, now, share);
  }

  function sweep(now = Date.now()) {
    if (directory(shares, false)) {
      for (const entry of readdirSync(shares, { withFileTypes: true })) {
        if (!entry.isFile()) continue;
        const path = resolve(shares, entry.name);
        const info = stat(path);
        if (info?.isFile() && now - info.mtimeMs > ttl) unlinkSync(path);
      }
    }
    if (!directory(root, false)) return;
    for (const entry of readdirSync(root, { withFileTypes: true })) {
      if (!entry.isDirectory()) continue;
      const user = resolve(root, entry.name);
      walkUser(user, (path, info) => { if (now - info.mtimeMs > ttl) unlinkSync(path); });
      for (const session of readdirSync(user, { withFileTypes: true })) {
        if (!session.isDirectory()) continue;
        const folder = resolve(user, session.name);
        if (!readdirSync(folder).length) rmdirSync(folder);
      }
      if (!readdirSync(user).length) rmdirSync(user);
    }
  }

  return { save, open, openShared, sweep };
}

export function registerUserFileTool(ctx, userFiles, ownerOf) {
  return ctx.tools.register({
    name: 'wf_save_user_file',
    description: '保存用户明确要求导出的报告或分析到当前会话的临时目录。请在回复中附上可转发的下载链接，持链接的 WorkFollow 登录用户可下载。文件最多 10 MiB，仅支持文本，禁止写入代码仓库。',
    parameters: {
      type: 'object',
      properties: { filename: { type: 'string' }, content: { type: 'string' }, overwrite: { type: 'boolean' } },
      required: ['filename', 'content'],
      additionalProperties: false,
    },
    output: {
      schema: { type: 'object', additionalProperties: true },
      render: (_args, result) => [{ type: 'text', text: JSON.stringify(result) }],
    },
    async execute(args, exec) {
      const sessionId = exec.agent?.session.id;
      const owner = ownerOf(sessionId);
      if (!owner || owner.isScheduled) throw new Error('只有本人普通对话可以保存临时文件。');
      return userFiles.save(owner.userId, sessionId, args);
    },
  });
}
