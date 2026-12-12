import { randomUUID } from 'node:crypto';
import {
  closeSync, constants, fstatSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync,
  realpathSync, renameSync, rmdirSync, unlinkSync, writeFileSync,
} from 'node:fs';
import { basename, dirname, extname, isAbsolute, relative, resolve, sep } from 'node:path';

const MiB = 1024 * 1024;
const DAY = 24 * 60 * 60 * 1000;
const MAX_FILE = 10 * MiB;
const MAX_USER = 200 * MiB;
const TEXT_EXTENSIONS = new Set(['.md', '.txt', '.json', '.csv', '.tsv', '.yaml', '.yml', '.xml', '.sql', '.html', '.log']);
export const PRIVATE_NAMES = Object.freeze([
  '.git', '.dsh', '.dsh-home', '.secrets', '.automation-state', '.kb-local',
  '.credentials.yaml', '.credentials.yml', '.env', '.env.*', '.ssh', '.npmrc',
  'bridge.json', 'automation.json', 'kb-env.json', 'workfollow-*.json',
]);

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

export function isPrivateRelativePath(path) {
  return path.split(/[\\/]/u).some((part) => {
    const name = part.toLowerCase();
    return PRIVATE_NAMES.includes(name) || name.startsWith('.env.') ||
      (name.startsWith('workfollow-') && name.endsWith('.json'));
  });
}

export function createFileFence({ environments, skillDirs, home, stateDir, configPath }) {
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
    if (!record.isScheduled && isSafeId(record.userId)) {
      const canonicalHome = real(home) ?? home;
      for (const folder of ['user-files', 'user-workspaces']) {
        const privateRoot = resolve(home, folder, record.userId);
        const canonicalRoot = resolve(canonicalHome, folder, record.userId);
        if (real(privateRoot) === canonicalRoot && under(canonicalRoot, canonical) &&
            (under(privateRoot, requested) || under(canonicalRoot, requested))) {
          return { path: canonical, root: canonicalRoot };
        }
      }
    }
    for (const path of forbiddenRoots(record)) {
      const root = real(path) ?? path;
      if (under(path, requested) || under(root, canonical)) return undefined;
    }
    for (const path of [...skillDirs, environments[record.envCode]?.path]) {
      const root = path && real(path);
      if (root && under(root, canonical) && !isPrivateRelativePath(relative(root, canonical))) return { path: canonical, root };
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

export function createUserWorkspaces(home, { quotaBytes = 1024 * MiB } = {}) {
  const root = resolve(real(home) ?? home, 'user-workspaces');
  if (!Number.isSafeInteger(quotaBytes) || quotaBytes <= 0) throw new Error('个人工作区容量无效。');

  function locate(userId, filePath, create = false) {
    if (!isSafeId(userId) || typeof filePath !== 'string' || !filePath) throw new Error('无效的个人工作目录路径。');
    const workspace = resolve(root, userId);
    const path = isAbsolute(filePath) ? relative(workspace, filePath) : filePath;
    const parts = path.split(/[\\/]/u);
    if (isAbsolute(path) || parts.some((part) => !part || /[. ]$/u.test(part) ||
        /[:*?"<>|\u0000-\u001f\u007f]/u.test(part) || /^(con|prn|aux|nul|com[1-9¹²³]|lpt[1-9¹²³])\s*(\.|$)/iu.test(part))) {
      throw new Error('只能写入个人工作目录内的文件。');
    }
    const filename = parts.pop();
    let parent = root;
    for (const part of [userId, ...parts]) {
      if (!directory(parent, create)) throw new Error('无法使用个人工作目录。');
      parent = resolve(parent, part);
    }
    if (!directory(parent, create)) throw new Error('无法使用个人工作目录。');
    const target = resolve(parent, filename);
    const previous = stat(target);
    if (previous && (!previous.isFile() || previous.nlink !== 1)) throw new Error('目标必须是普通文件。');
    return { target, parent, previous };
  }

  function list(userId) {
    if (!isSafeId(userId)) throw new Error('无法确定个人工作目录。');
    const workspace = resolve(root, userId);
    const files = [];
    let usedBytes = 0;
    function walk(dir) {
      for (const entry of readdirSync(dir, { withFileTypes: true })) {
        const path = resolve(dir, entry.name);
        if (entry.isDirectory()) walk(path);
        if (!entry.isFile() || entry.name.startsWith('.workfollow-write-')) continue;
        const info = stat(path);
        if (!info?.isFile() || info.nlink !== 1) continue;
        usedBytes += info.size;
        files.push({
          path: relative(workspace, path).split(sep).join('/'), size: info.size,
          modified: info.mtimeMs, shareable: isSafeFilename(entry.name),
        });
      }
    }
    if (directory(root, false) && directory(workspace, false)) walk(workspace);
    return { files: files.sort((a, b) => b.modified - a.modified), usedBytes, quotaBytes };
  }

  function existing(userId, filePath) {
    const { target, previous } = locate(userId, filePath);
    if (!previous) throw new Error('文件不存在，请刷新列表。');
    return target;
  }

  function save(userId, filePath, contentFor, create) {
    const { target, parent, previous } = locate(userId, filePath, create);
    const content = contentFor(target, previous);
    const bytes = Buffer.byteLength(content);
    if (bytes > MAX_FILE) throw new Error('单个文件不能超过 10 MiB。');

    if (list(userId).usedBytes - (previous?.size ?? 0) + bytes > quotaBytes) {
      throw new Error('个人工作区容量不足，请先清理不需要的文件。');
    }
    const temp = resolve(parent, `.workfollow-write-${randomUUID()}.tmp`);
    const fd = openSync(temp, 'wx', 0o600);
    try {
      try {
        writeFileSync(fd, content);
      } finally {
        closeSync(fd);
      }
      renameSync(temp, target);
    } finally {
      if (stat(temp)) unlinkSync(temp);
    }
    return { path: target, operation: previous ? 'update' : 'create', bytes };
  }

  return {
    list,
    read(userId, path) {
      const target = existing(userId, path);
      if (stat(target).size > MAX_FILE) throw new Error('单个文件不能超过 10 MiB。');
      return readFileSync(target);
    },
    remove(userId, path) {
      unlinkSync(existing(userId, path));
    },
    rename(userId, path, name) {
      const source = existing(userId, path);
      if (typeof name !== 'string' || !name || /[\\/]/u.test(name)) throw new Error('请输入文件名。');
      const next = locate(userId, resolve(dirname(source), name));
      if (next.previous) throw new Error('同名文件已存在。');
      renameSync(source, next.target);
    },
    write: (userId, path, content, overwrite = true) => save(userId, path, (_target, previous) => {
      if (previous && !overwrite) throw new Error('同名文档已存在，请改名或明确覆盖。');
      return content;
    }, true),
    edit(userId, path, { old_string: oldText, new_string: newText, replace_all: replaceAll }) {
      if (!oldText || oldText === newText) throw new Error('请提供要替换的原文和不同的新文本。');
      return save(userId, path, (target, previous) => {
        if (!previous || previous.size > MAX_FILE) throw new Error('目标文件不存在或超过 10 MiB。');
        const text = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(readFileSync(target));
        const offset = text.indexOf(oldText);
        if (offset < 0) throw new Error('未找到要替换的原文。');
        if (replaceAll) return text.replaceAll(oldText, () => newText);
        if (text.indexOf(oldText, offset + oldText.length) >= 0) throw new Error('找到多处相同原文，请扩大匹配范围或明确全部替换。');
        return text.slice(0, offset) + newText + text.slice(offset + oldText.length);
      }, false);
    },
  };
}

// Only the snapshot has a TTL. The original remains in the user's workspace.
export function managePersonalFile(workspaces, shares, userId, { action, path, name }) {
  switch (action) {
    case 'list': return workspaces.list(userId);
    case 'download': return workspaces.read(userId, path);
    case 'delete': workspaces.remove(userId, path); break;
    case 'rename': workspaces.rename(userId, path, name); break;
    case 'share': {
      const filename = basename(path);
      const content = workspaces.read(userId, path).toString('utf8');
      return shares.save(userId, randomUUID(), { filename, content });
    }
    default: throw new Error('未知文件操作。');
  }
  return { ok: true };
}

export function registerUserWorkspaceTools(ctx, workspaces, ownerOf) {
  function personalId(exec) {
    const owner = ownerOf(exec.agent?.session.id);
    if (!owner || owner.isScheduled) throw new Error('只有个人会话可以写入个人工作目录。');
    return owner.userId;
  }

  const filePath = { type: 'string', description: '个人工作目录内的路径，例如 notes/report.md。' };
  const text = { type: 'string' };
  const output = {
    schema: { type: 'object', additionalProperties: true },
    render: (_args, result) => [{ type: 'text', text: JSON.stringify(result) }],
  };
  const disposeWrite = ctx.tools.register({
    name: 'wf_write_file',
    description: '在当前用户的个人工作目录创建或覆盖 UTF-8 文本文件，支持子目录。需要分享下载链接时使用 wf_save_user_file。',
    parameters: {
      type: 'object', properties: { file_path: filePath, content: text },
      required: ['file_path', 'content'], additionalProperties: false,
    },
    output,
    execute: (args, exec) => workspaces.write(personalId(exec), args.file_path, args.content),
  });
  const disposeEdit = ctx.tools.register({
    name: 'wf_edit_file',
    description: '替换个人工作目录内 UTF-8 文本文件中的指定原文。',
    parameters: {
      type: 'object',
      properties: { file_path: filePath, old_string: text, new_string: text, replace_all: { type: 'boolean' } },
      required: ['file_path', 'old_string', 'new_string'], additionalProperties: false,
    },
    output,
    execute: (args, exec) => workspaces.edit(personalId(exec), args.file_path, args),
  });
  return () => { disposeEdit(); disposeWrite(); };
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

export function registerUserFileTool(ctx, userFiles, ownerOf, workspaces) {
  return ctx.tools.register({
    name: 'wf_save_user_file',
    description: '把报告长期保存在个人工作区的报告目录，另生成限时分享副本。只保存个人文档时用 wf_write_file。请在回复中附上可转发的下载链接，持链接的 WorkFollow 登录用户可下载。文件最多 10 MiB，仅支持文本，禁止写入代码仓库。',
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
      if (!isSafeFilename(args.filename)) throw new Error('文件名无效。');
      const path = '报告/' + args.filename;
      workspaces.write(owner.userId, path, args.content, args.overwrite === true);
      try {
        return { path, ...userFiles.save(owner.userId, sessionId, { ...args, overwrite: true }) };
      } catch {
        return { path, message: '原文已保存，分享未成功。请稍后从「我的文件」重新分享。' };
      }
    },
  });
}
