import { randomUUID } from 'node:crypto';
import {
  closeSync, constants, fstatSync, lstatSync, mkdirSync, openSync, readdirSync, readFileSync,
  realpathSync, renameSync, rmdirSync, unlinkSync, writeFileSync,
} from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, dirname, extname, isAbsolute, relative, resolve, sep } from 'node:path';

const MiB = 1024 * 1024;
const DAY = 24 * 60 * 60 * 1000;
const MAX_FILE = 10 * MiB;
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

function normalizeCase(value) {
  return process.platform === 'win32' ? value.toLowerCase() : value;
}

function samePath(left, right) {
  return typeof left === 'string' && typeof right === 'string' && normalizeCase(left) === normalizeCase(right);
}

function under(root, path) {
  const rel = relative(normalizeCase(root), normalizeCase(path));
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

export function createFileFence({
  environments, skillDirs = [], home, stateDir = home, configPath, configDir,
  userDataDir = resolve(home, 'user-workspaces'), readAttachment, attachmentRoot, spillDirectory, adminWorkspace,
}) {
  const defaultAttachments = resolve(home, 'attachments', 'v1');
  const attachmentRoots = () => {
    const configured = attachmentRoot?.();
    return configured && !samePath(configured, defaultAttachments) ? [defaultAttachments, resolve(configured)] : [defaultAttachments];
  };
  const privateDirs = () => [home, stateDir, userDataDir, configPath, configDir ?? dirname(configPath), ...attachmentRoots()];
  const protectedRoots = (record) => [...privateDirs(), ...Object.values(environments)
    .filter(({ code }) => code !== record.envCode).map(({ path }) => path)];

  function ownedAttachmentTarget(record, requested, canonical) {
    if (typeof readAttachment !== 'function' || !canonical) return undefined;
    let canonicalAttachRoot;
    for (const root of attachmentRoots()) {
      const resolved = real(root);
      if (!resolved || !under(resolved, canonical)) continue;
      const base = under(root, requested) ? root : resolved;
      if (!under(base, requested) || !samePath(resolve(resolved, relative(base, requested)), canonical)) continue;
      canonicalAttachRoot = resolved;
      break;
    }
    if (!canonicalAttachRoot) return undefined;
    if (stat(requested)?.isFile() !== true || stat(canonical)?.isFile() !== true) return undefined;
    const parts = relative(canonicalAttachRoot, canonical).split(/[\\/]/u);
    let sha256;
    if (parts.length === 4 && parts[0].toLowerCase() === 'files' &&
        /^[a-f0-9]{2}$/iu.test(parts[1]) && /^[a-f0-9]{64}$/iu.test(parts[2]) &&
        parts[2].toLowerCase().startsWith(parts[1].toLowerCase()) && parts[3]) {
      sha256 = parts[2].toLowerCase();
    } else if (parts.length === 3 && parts[0].toLowerCase() === 'objects' &&
        /^[a-f0-9]{2}$/iu.test(parts[1]) && /^[a-f0-9]{64}$/iu.test(parts[2]) &&
        parts[2].toLowerCase().startsWith(parts[1].toLowerCase())) {
      sha256 = parts[2].toLowerCase();
    } else {
      return undefined;
    }
    if (!readAttachment(record.userId, `sha256:${sha256}`, record.sessionId)) return undefined;
    return { path: canonical, root: dirname(canonical), attachment: true };
  }

  const temp = resolve(tmpdir());
  const realTemp = real(temp);
  function spillTarget(record, requested, canonical) {
    if (!realTemp || !isSafeId(record.sessionId) || !under(realTemp, canonical)) return undefined;
    const [root, session, file, extra] = relative(realTemp, canonical).split(sep);
    if (!root.startsWith('dsh-spill-') || !file || extra !== undefined) return undefined;
    if (session !== record.sessionId && !samePath(dirname(canonical), spillDirectory?.(record.sessionId))) return undefined;
    const base = under(temp, requested) ? temp : realTemp;
    if (!samePath(resolve(base, root, session, file), requested)) return undefined;
    const info = stat(requested);
    if (info?.isFile() && info.nlink === 1) return { path: canonical, root: dirname(canonical) };
  }

  function workspace(record) {
    return record?.envCode === '__admin__' ? adminWorkspace?.(record.workspaceId) : environments[record?.envCode]?.path;
  }

  function readTarget(record, path, base = workspace(record)) {
    if (!record || typeof path !== 'string' || !path || path.includes('\0')) return undefined;
    if (process.platform === 'win32' && (/^[\\/]{2}[?.][\\/]/u.test(path) || path.replace(/^[a-z]:[\\/]/iu, '').includes(':'))) {
      return undefined;
    }
    const alias = /^\.dsh-home[\\/]attachments[\\/]v1[\\/](.*)$/iu.exec(path);
    if (alias) {
      const parts = alias[1].split(/[\\/]/u);
      if (record.isScheduled || !isSafeId(record.userId) || parts.some(part => !part || part === '.' || part === '..')) return undefined;
      for (const root of attachmentRoots()) {
        const requested = resolve(root, ...parts);
        const target = ownedAttachmentTarget(record, requested, real(requested));
        if (target) return target;
      }
      return undefined;
    }
    const requested = base ? resolve(base, path) : (isAbsolute(path) ? resolve(path) : undefined);
    const canonical = requested ? real(requested) : undefined;
    if (!record.isScheduled && isSafeId(record.userId)) {
      const root = resolve(real(userDataDir) ?? userDataDir, record.userId);
      const personal = resolve(userDataDir, record.userId);
      if (canonical) {
        const attachmentTarget = ownedAttachmentTarget(record, requested, canonical);
        if (attachmentTarget) return attachmentTarget;
        const spill = spillTarget(record, requested, canonical);
        if (spill) return spill;
      }
      // DSH also sends cwd-prefixed names for relative links in chat.
      const rel = !isAbsolute(path) ? path : base && under(base, requested) ? relative(base, requested) : '';
      const candidate = canonical ? requested : rel && resolve(personal, rel);
      if (candidate && (under(personal, candidate) || under(root, candidate)) &&
          samePath(real(personal), root) && stat(personal)?.isDirectory()) {
        const file = real(candidate);
        const info = file && stat(file);
        if (file && under(root, file) && (info?.isDirectory() || (info?.isFile() && info.nlink === 1))) {
          return { path: file, root };
        }
      }
    }
    if (!canonical || !base) return undefined;
    const info = stat(canonical);
    if (!info?.isDirectory() && !(info?.isFile() && info.nlink === 1)) return undefined;
    for (const dir of [...skillDirs, workspace(record)]) {
      const root = dir && real(dir);
      if (!root || !under(root, canonical) || isPrivateRelativePath(relative(root, canonical))) continue;
      for (const blocked of protectedRoots(record)) {
        const protectedRoot = real(blocked) ?? blocked;
        // Only the implicit configuration parent may contain approved skill/checkout roots.
        if (!configDir && blocked === dirname(configPath) && blocked !== home && blocked !== stateDir &&
            !samePath(protectedRoot, root) && under(protectedRoot, root)) continue;
        if (under(blocked, requested) || under(protectedRoot, canonical)) return undefined;
      }
      return { path: canonical, root };
    }
    return undefined;
  }

  // Diagnostic only. A missing entry never becomes an authorized read target.
  function missingCodeFile(record, path) {
    const base = workspace(record);
    if (!base || typeof path !== 'string' || !path) return false;
    const file = resolve(base, path);
    if (!under(base, file) || isPrivateRelativePath(relative(base, file))) return false;
    for (const blocked of protectedRoots(record)) {
      if (under(blocked, file) && !under(blocked, base)) return false;
    }
    let candidate = file;
    while (!samePath(candidate, base)) {
      try {
        lstatSync(candidate);
        return candidate !== file && samePath(readTarget(record, candidate)?.root, real(base));
      } catch (error) {
        if (error.code !== 'ENOENT') return false;
        candidate = dirname(candidate);
      }
    }
    return samePath(readTarget(record, base)?.root, real(base));
  }

  function searchExclusions(cwd) {
    const blocked = Object.values(environments).map(({ path }) => real(path) ?? path)
      .concat(privateDirs().flatMap(dir => [dir, real(dir) ?? dir]));
    const paths = [...new Set(blocked)].filter((path) => path !== cwd && under(cwd, path)).map((path) => {
      return '/' + relative(cwd, path).split(sep).map((part) => part.replace(/[\\*?\[\]{}!]/gu, '\\$&')).join('/');
    });
    return [...PRIVATE_NAMES.map((name) => `**/${name}`), ...paths]
      .flatMap((path) => [`--glob=!${path}`, `--glob=!${path}/**`]);
  }

  return {
    readTarget, missingCodeFile, searchExclusions,
    resolveRead: (record, path, base) => readTarget(record, path, base)?.path,
  };
}

// Connection's native exact Fetch handlers accept owner peers only. Serve an
// already fenced path directly, without elevating the caller or following links.
export function openPreview(path, maxBytes = MAX_FILE) {
  if (!stat(path)?.isFile()) return;
  const fd = openSync(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
  const info = fstatSync(fd);
  if (!info.isFile() || info.size > maxBytes) {
    closeSync(fd);
    return;
  }
  const mime = {
    '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.gif': 'image/gif',
    '.webp': 'image/webp', '.bmp': 'image/bmp', '.avif': 'image/avif', '.pdf': 'application/pdf',
    '.svg': 'image/svg+xml',
  };
  const ext = extname(path).toLowerCase();
  const type = TEXT_EXTENSIONS.has(ext) ? 'text/plain; charset=utf-8' : mime[ext] ?? 'application/octet-stream';
  return { fd, size: info.size, type };
}

export function createUserWorkspaces(home, { quotaBytes = 1024 * MiB, userDataDir } = {}) {
  const root = userDataDir ?? resolve(real(home) ?? home, 'user-workspaces');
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
    list, existing,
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

// Only the share index has a TTL. The original remains in the user's workspace.
export function managePersonalFile(workspaces, shares, userId, { action, path, name }) {
  switch (action) {
    case 'list': return workspaces.list(userId);
    case 'download': return workspaces.read(userId, path);
    case 'delete': workspaces.remove(userId, path); break;
    case 'rename': workspaces.rename(userId, path, name); break;
    case 'share': return shares.share(userId, path);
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
    description: '在当前用户的个人工作目录创建或覆盖 UTF-8 文本文件，支持子目录。可在回复中链接返回的 path 或调用 present 让用户在右侧栏直接点击预览；需要浏览器下载链接时使用 wf_save_user_file。',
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

export function createUserFiles(home, { ttlDays = 7, publicOrigin = '', workspaces = createUserWorkspaces(home) } = {}) {
  const root = resolve(home, 'user-files');
  const shares = resolve(home, 'workfollow-user-file-shares');
  const ttl = ttlDays * DAY;
  const origin = typeof publicOrigin === 'string' && /^https?:\/\/[^/\s]+$/iu.test(publicOrigin.trim())
    ? publicOrigin.trim().replace(/\/+$/u, '')
    : '';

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

  function share(userId, relPath) {
    const filename = basename(relPath);
    if (isAbsolute(relPath) || !isSafeFilename(filename)) throw new Error('文件名无效。');
    const { dev, ino, size, mtimeMs } = stat(workspaces.existing(userId, relPath));
    if (size > MAX_FILE) throw new Error('单个文件不能超过 10 MiB。');
    if (!directory(shares, true)) throw new Error('无法生成报告下载链接。');
    const id = `share-${randomUUID()}`;
    writeFileSync(resolve(shares, `${id}.json`), JSON.stringify({ userId, relPath, filename, dev, ino, size, mtimeMs }), {
      encoding: 'utf8', flag: 'wx', mode: 0o600,
    });
    return { url: `${origin}/api/dsh/user-files/${id}/${encodeURIComponent(filename)}`, bytes: size };
  }

  // Compatibility for exports created before 0.1.19, until their original expiry.
  function open(userId, sessionId, filename, now = Date.now(), share) {
    if (!isSafeFilename(filename)) return undefined;
    const session = sessionDirectory(userId, sessionId, false);
    if (!session) return undefined;
    const path = resolve(session, filename);
    if (!stat(path)?.isFile()) return undefined;
    return openVersion(path, share, now);
  }

  function openVersion(path, share, legacyNow) {
    const fd = openSync(path, constants.O_RDONLY | (constants.O_NOFOLLOW ?? 0));
    const info = fstatSync(fd);
    const matchesShare = !share || (info.dev === share.dev && info.ino === share.ino &&
      info.size === share.size && info.mtimeMs === share.mtimeMs);
    if (info.isFile() && info.nlink === 1 && (legacyNow === undefined || legacyNow - info.mtimeMs <= ttl) && matchesShare) return { fd, size: info.size };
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
    if (share.relPath === undefined) return open(share.userId, share.sessionId, filename, now, share);
    try {
      if (isAbsolute(share.relPath) || basename(share.relPath) !== filename) return undefined;
      return openVersion(workspaces.existing(share.userId, share.relPath), share);
    } catch {
      return undefined; // Renamed or deleted since sharing.
    }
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

  return { share, open, openShared, sweep };
}

export function registerUserFileTool(ctx, userFiles, ownerOf, workspaces) {
  return ctx.tools.register({
    name: 'wf_save_user_file',
    description: '把报告长期保存在个人工作区的报告目录，生成限时分享链接，修改、改名或删除原文件后链接失效。只保存个人文档时用 wf_write_file。返回中的 file_path 可传给 present 或写成 Markdown 文件链接供用户在右侧栏直接点击预览，url 为可点击下载/转发的链接。文件最多 10 MiB，仅支持文本，禁止写入代码仓库。',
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
      if (!owner || owner.isScheduled) throw new Error('只有本人普通对话可以保存个人文件。');
      if (!isSafeFilename(args.filename)) throw new Error('文件名无效。');
      const path = '报告/' + args.filename;
      const saved = workspaces.write(owner.userId, path, args.content, args.overwrite === true);
      try {
        return { path, file_path: saved.path, ...userFiles.share(owner.userId, path) };
      } catch {
        return { path, file_path: saved.path, message: '原文已保存，分享未成功。请稍后从「我的文件」重新分享。' };
      }
    },
  });
}
