import { createTaskControl, planFor, runKey } from "./workfollow-task-control.mjs";
import { apply as installPatrolTools } from "./workfollow-patrol-tools.mjs";
import {
  adminPolicy, logAuthzDeny, MEMBER_CHAT_TOOLS, MEMBER_TEAM_TOOLS, PATROL_ALLOWED_TOOLS, ADMIN_CHAT_TOOLS, isAdminToolAllowed,
  GLOBAL_USER_ACTIONS, WORKSPACE_USER_ACTIONS, WORKSPACE_ADMIN_ACTIONS, SESSION_USER_ACTIONS, SESSION_ADMIN_ACTIONS,
} from "./workfollow-authz.mjs";
import { AsyncLocalStorage } from "node:async_hooks";
import { spawn } from "node:child_process";
import { timingSafeEqual } from "node:crypto";
import { closeSync, createReadStream, existsSync, statSync, mkdirSync, readFileSync, realpathSync, renameSync, writeFileSync } from "node:fs";
import { dirname, isAbsolute, resolve } from "node:path";
import { pipeline } from "node:stream/promises";
import { fileURLToPath } from "node:url";
import {
  createFileFence, openPreview, createUserFiles, createUserWorkspaces, isReportShareId, isSafeFilename, isSafeId,
  registerUserFileTool, registerUserWorkspaceTools, managePersonalFile,
} from "./workfollow-user-files.mjs";
import { canAccessSession, protectGateway, protectSearchProcess, SCHEDULE_HISTORY_ACTIONS, SCHEDULE_USER } from "./workfollow-dsh-privacy.mjs";
import { connectScheduleHistory, registerScheduleHistory } from "./workfollow-schedule-history.mjs";
import { createConcurrencyPools } from "./workfollow-concurrency.mjs";
import { createUsageAudit } from "./workfollow-usage-audit.mjs";
import { createGitBranchService, registerGitBranchTools } from "./workfollow-git-branch.mjs";
import { registerTeamReportTool, registerReviewTool } from "./workfollow-team-reports.mjs";
import { registerNoteTools } from "./workfollow-notes-tools.mjs";
import { createDiagnosticsService, registerDiagnosticsTools } from "./workfollow-diagnostics.mjs";

export const name = "workfollow-dsh-bridge";
export const inject = ["webServer", "connection", "remoteAccess", "workspaceRegistry", "sessions", "agents"];
const BRIDGE_VERSION = "0.1.41";
const ADMIN_PERMISSION_VERSION = 2;

const WORKFOLLOW_PRINCIPAL_KIND = "workfollow-user";
const REMOTE_ACCESS_SNAPSHOT_KEY = "__DSH_REMOTE_ACCESS__";
const WELCOME_NOTICE_VERSION = "2026-09-28.1";
const STANDARD_PRESET = "standard";
const PATROL_PRESET = "workfollow-code-review";
const ADMIN_PERMISSION_PRESET = "danger-full-access";
const NO_TOOLS = new Set();

function normalizeIp(ip) {
  if (!ip || typeof ip !== "string") return "";
  return ip.startsWith("::ffff:") ? ip.slice(7) : ip;
}

function normalizePath(p) {
  const absolute = resolve(p);
  const resolved = existsSync(absolute) ? realpathSync.native(absolute) : absolute;
  return process.platform === "win32" ? resolved.toLowerCase() : resolved;
}

function headerValue(headers, key) {
  if (!headers) return undefined;
  if (typeof headers.get === "function") {
    const raw = headers.get(key);
    return typeof raw === "string" ? raw : undefined;
  }
  const raw = headers[key.toLowerCase()];
  if (Array.isArray(raw)) return raw[0];
  return typeof raw === "string" ? raw : undefined;
}

function safeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const bufA = Buffer.from(a, "utf8");
  const bufB = Buffer.from(b, "utf8");
  if (bufA.length !== bufB.length) return false;
  return timingSafeEqual(bufA, bufB);
}

function loadBridgeConfig() {
  const configPath = process.env.WF_DSH_BRIDGE_CONFIG;
  if (!configPath) {
    throw new Error("workfollow-dsh-bridge: WF_DSH_BRIDGE_CONFIG environment variable is required");
  }
  const raw = JSON.parse(readFileSync(configPath, "utf8").replace(/^\uFEFF/, ""));
  const internalToken = process.env.WF_DSH_INTERNAL_TOKEN || raw.internal_token || "";
  if (internalToken.length < 16 || internalToken.startsWith("REPLACE_")) {
    throw new Error("workfollow-dsh-bridge: configure a real internal_token (>= 16 chars)");
  }
  const allowedClientIps = new Set((raw.allowed_client_ips || []).map(normalizeIp).filter(Boolean));
  const limits = {
    maxConcurrent: Number(raw.limits?.max_concurrent ?? 3),
    adminReservedConcurrent: raw.limits?.admin_reserved_concurrent ?? 1,
    maxPerUser: Math.max(1, Number(raw.limits?.max_per_user ?? 1)),
    maxQueueSize: Math.max(0, Number(raw.limits?.max_queue_size ?? 10)),
    queueWaitTimeoutMs: Math.max(5000, Number(raw.limits?.queue_wait_timeout_ms ?? 600000)),
  };
  if (!Number.isInteger(limits.maxConcurrent) || limits.maxConcurrent < 1 || limits.maxConcurrent > 50) {
    throw new Error("max_concurrent 必须是 1 到 50 的整数");
  }
  if (!Number.isInteger(limits.adminReservedConcurrent) || limits.adminReservedConcurrent < 0 || limits.adminReservedConcurrent > 10) {
    throw new Error("admin_reserved_concurrent 必须是 0 到 10 的整数");
  }
  const environments = {};
  for (const [code, item] of Object.entries(raw.environments || {})) {
    if (!item || typeof item.path !== "string") continue;
    const path = resolve(dirname(resolve(configPath)), item.path);
    environments[code] = {
      code,
      label: String(item.label || code),
      path,
      normalizedPath: normalizePath(path),
    };
  }
  const home = resolve(process.env.DSH_HOME || dirname(resolve(configPath)));
  const stateDir = raw.state_dir ? resolve(raw.state_dir) : home;
  const ttlDays = Number(raw.user_files_ttl_days ?? 7);
  if (!Number.isFinite(ttlDays) || ttlDays <= 0) throw new Error("user_files_ttl_days 必须为正数");
  const limitsFile = resolve(stateDir, "workfollow-limits.json");
  if (existsSync(limitsFile)) {
    try {
      const saved = JSON.parse(readFileSync(limitsFile, "utf8"));
      if (saved && typeof saved === "object") {
        if (Number.isInteger(saved.max_concurrent) && saved.max_concurrent >= 1 && saved.max_concurrent <= 50) {
          limits.maxConcurrent = saved.max_concurrent;
        }
        if (Number.isInteger(saved.admin_reserved_concurrent) && saved.admin_reserved_concurrent >= 0 && saved.admin_reserved_concurrent <= 10) {
          limits.adminReservedConcurrent = saved.admin_reserved_concurrent;
        }
        if (saved.max_per_user !== undefined) limits.maxPerUser = Math.max(1, Number(saved.max_per_user));
        if (saved.max_queue_size !== undefined) limits.maxQueueSize = Math.max(0, Number(saved.max_queue_size));
        if (saved.queue_wait_timeout_seconds !== undefined) {
          limits.queueWaitTimeoutMs = Math.max(5000, Number(saved.queue_wait_timeout_seconds) * 1000);
        }
      }
    } catch {
      // Ignore corrupt override file and keep bridge.json defaults.
    }
  }

  let publicOrigin = "";
  const rawPublicUrl = process.env.WF_DSH_PUBLIC_URL || raw.public_url || "";
  if (typeof rawPublicUrl === "string" && rawPublicUrl.trim()) {
    try {
      const parsed = new URL(rawPublicUrl.trim());
      if (parsed.protocol === "http:" || parsed.protocol === "https:") {
        publicOrigin = parsed.origin;
      }
    } catch {
      // Fall back to relative URL if public_url is malformed.
    }
  }

  return {
    configPath: resolve(configPath),
    configDir: raw.config_dir ? resolve(dirname(configPath), raw.config_dir) : undefined,
    userDataDir: raw.user_data_dir ? resolve(dirname(configPath), raw.user_data_dir) : undefined,
    internalToken,
    publicOrigin,
    reportPublicUrl: rawPublicUrl,
    usageAudit: raw.usage_audit, kbEval: raw.kb_eval,
    workfollowUrl: raw.workfollow_api_url,
    allowedClientIps,
    rootAsOwner: raw.root_as_owner !== false,
    limits,
    environments,
    home,
    stateDir,
    ttlDays,
    quotaBytes: Number(raw.user_workspace_quota_mib ?? 1024) * 1024 * 1024,
    skillDirs: (raw.custom_skill_dirs ?? []).filter((path) => typeof path === "string" && path.trim())
      .map((path) => resolve(dirname(resolve(configPath)), path.trim())),
    diagnostics: raw.diagnostics && typeof raw.diagnostics === "object" ? raw.diagnostics : {},
    ownersFile: resolve(stateDir, "workfollow-session-owners.json"),
    branchesFile: resolve(stateDir, "workfollow-session-branches.json"),
    attachmentsFile: resolve(stateDir, "workfollow-attachment-owners.json"),
    limitsFile,
  };
}

function readOwnersFile(filePath) {
  if (!existsSync(filePath)) return new Map();
  try {
    const data = JSON.parse(readFileSync(filePath, "utf8"));
    return new Map(Object.entries(data || {}));
  } catch {
    return new Map();
  }
}

function writeStateFile(filePath, value) {
  mkdirSync(dirname(filePath), { recursive: true });
  const tmp = `${filePath}.${process.pid}.${Date.now()}.tmp`;
  writeFileSync(tmp, JSON.stringify(value, null, 2), { encoding: "utf8", mode: 0o600 });
  renameSync(tmp, filePath);
}

function writeOwnersFile(filePath, map) {
  writeStateFile(filePath, Object.fromEntries(map));
}

function sameStringSet(a, b) {
  if (!a || !b || a.size !== b.size) return false;
  for (const item of a) if (!b.has(item)) return false;
  return true;
}

export async function apply(ctx) {
  const cfg = loadBridgeConfig();
  const requestContext = new AsyncLocalStorage();
  const searchContext = new AsyncLocalStorage();
  const owners = readOwnersFile(cfg.ownersFile);
  for (const [sessionId, record] of owners) record.sessionId = sessionId;
  const taskControl = createTaskControl(cfg.stateDir, async () => {
    for (const actor of actors.values()) ctx.remoteAccess.invalidate(actor.principal);
    for (const agent of ctx.agents.list()) {
      syncAgentAccess(agent);
      await syncTeamMode(agent);
    }
  });
  const usageAudit = createUsageAudit(cfg.home, cfg.usageAudit, cfg);
  const disposeUsage = ctx.on("session/event", (session, event) => {
    const owner = owners.get(String(session.id));
    const actor = actors.get(owner?.userId);
    if (event.type === "team/mode" && owner && !owner.isScheduled) {
      for (const agent of ctx.agents.list()) {
        if (owners.get(String(agent.session.id))?.userId === owner.userId) syncAgentAccess(agent);
      }
    }
    if (owner?.isScheduled) ctx.agents.get(String(session.id))?.[runKey]?.event(event);
    usageAudit.event(session, event, actor ? { ...owner, role: actor.role, codeReview: actor.codeReview } : owner);
  }, { global: true });
  const gitBranches = createGitBranchService({
    configPath: cfg.configPath,
    bindings: readOwnersFile(cfg.branchesFile),
    persist: (bindings) => writeOwnersFile(cfg.branchesFile, bindings),
  });
  const attachmentOwners = readOwnersFile(cfg.attachmentsFile);
  const actors = new Map();
  const userPeers = new Map();
  const adminPeers = new Map();
  const peerIdentities = new WeakMap();
  const toolRestrictions = new WeakMap();
  const userWorkspaces = createUserWorkspaces(cfg.home, { quotaBytes: cfg.quotaBytes, userDataDir: cfg.userDataDir });
  const userFiles = createUserFiles(cfg.home, { ttlDays: cfg.ttlDays, publicOrigin: cfg.publicOrigin, workspaces: userWorkspaces });
  const diagnostics = createDiagnosticsService({
    configPath: cfg.configPath,
    configDir: cfg.configDir,
    skillDirs: cfg.skillDirs,
    diagnostics: cfg.diagnostics,
    automationStateDir: resolve(cfg.home, ".automation-state"),
  });
  // DSH's local store may encode the session folder. Trust only the directory
  // returned by saveText for that session, never a path supplied by the model.
  const spillDirectories = new Map();
  ctx.inject(["spillStore"], (scope) => {
    const { spillStore } = scope;
    const { saveText } = spillStore;
    spillStore.saveText = async function (input, ...args) {
      const result = await saveText.call(this, input, ...args);
      const id = input.owner?.sessionId;
      if (owners.has(id) && typeof result?.locator === "string" && isAbsolute(result.locator)) {
        spillDirectories.set(id, normalizePath(dirname(result.locator)));
      }
      return result;
    };
    scope.effect(() => () => { spillStore.saveText = saveText; });
  });
  const fileFence = createFileFence({
    ...cfg, readAttachment,
    attachmentRoot: () => ctx.get("attachments")?.root,
    spillDirectory: id => spillDirectories.get(id),
    adminWorkspace: id => ctx.workspaceRegistry.list().find(item => String(item.id) === id)?.path,
  });
  let privacyReady = false;
  const envByWorkspaceId = new Map(); // workspaceId -> envCode
  const workspaceIdByEnv = new Map(); // envCode -> workspaceId
  const envByNormalizedPath = new Map(); // normalizedPath -> envCode
  const envCodeByLower = new Map(); // lower(envCode) -> canonical envCode

  function syncRegisteredWorkspaces() {
    envByWorkspaceId.clear();
    workspaceIdByEnv.clear();
    const listed = ctx.workspaceRegistry.list();
    for (const env of Object.values(cfg.environments)) {
      const ws = listed.find((item) => normalizePath(item.path) === env.normalizedPath);
      if (ws) {
        envByWorkspaceId.set(String(ws.id), env.code);
        workspaceIdByEnv.set(env.code, String(ws.id));
      }
    }
  }

  // 1. Register configured environments in workspaceRegistry.
  for (const env of Object.values(cfg.environments)) {
    envByNormalizedPath.set(env.normalizedPath, env.code);
    envCodeByLower.set(env.code.toLowerCase(), env.code);
    if (!existsSync(env.path)) {
      console.warn(`[workfollow-dsh-bridge] environment ${env.code} path does not exist: ${env.path}`);
      continue;
    }
    try {
      let ws = ctx.workspaceRegistry.list().find((item) => normalizePath(item.path) === env.normalizedPath);
      if (!ws) {
        ws = await ctx.workspaceRegistry.create(env.path, env.label);
      }
      envByWorkspaceId.set(String(ws.id), env.code);
      workspaceIdByEnv.set(env.code, String(ws.id));
    } catch (err) {
      console.error(`[workfollow-dsh-bridge] failed to register workspace ${env.code}:`, err);
    }
  }

  function canonicalEnvCode(code) {
    if (typeof code !== "string") return undefined;
    const trimmed = code.trim();
    if (!trimmed) return undefined;
    if (Object.hasOwn(cfg.environments, trimmed)) return trimmed;
    return envCodeByLower.get(trimmed.toLowerCase());
  }

  function findEnvByPath(targetPath) {
    if (!targetPath) return undefined;
    const norm = normalizePath(targetPath);
    return envByNormalizedPath.get(norm);
  }

  function getOrCreatePeer(actor, asOwner = false) {
    const peers = asOwner ? adminPeers : userPeers;
    let peer = peers.get(actor.userId);
    if (!peer) {
      peer = ctx.connection.createPeer({
        principal: asOwner ? { kind: "owner" } : actor.principal,
      });
      peers.set(actor.userId, peer);
    }
    peerIdentities.set(peer, { userId: actor.userId, role: actor.role, asOwner });
    return peer;
  }

  function isIpAllowed(req) {
    if (cfg.allowedClientIps.size === 0) return true;
    const rawAddr = req?.socket?.remoteAddress;
    return cfg.allowedClientIps.has(normalizeIp(rawAddr));
  }

  function authenticateRequest(req) {
    const reject = (rejection, reason) => {
      logAuthzDeny({ layer: "http", action: "authenticate", reason });
      return { rejection };
    };
    if (req?.socket?.remoteAddress && !isIpAllowed(req)) {
      return reject(403, "client-address");
    }
    const token = headerValue(req?.headers, "x-wf-internal-token");
    if (!safeEqual(token, cfg.internalToken)) {
      return reject(401, "invalid-identity");
    }
    const userId = headerValue(req?.headers, "x-wf-user-id")?.trim();
    if (!isSafeId(userId) || userId === SCHEDULE_USER) {
      return reject(401, "invalid-identity");
    }
    const role = (headerValue(req?.headers, "x-wf-user-role") || "USER").trim().toUpperCase();
    const codeReview = role === "USER" && headerValue(req?.headers, "x-wf-automation") === "code-review";
    const rawEnvs = headerValue(req?.headers, "x-wf-allowed-envs") || "";
    const isOwner = role === "ROOT" && cfg.rootAsOwner;
    const allowedEnvs = new Set(isOwner ? Object.keys(cfg.environments) :
      rawEnvs
        .split(",")
        .map(canonicalEnvCode)
        .filter(Boolean),
    );

    const principal = { kind: WORKFOLLOW_PRINCIPAL_KIND, id: userId };
    const prev = actors.get(userId);
    const actor = { userId, role, allowedEnvs, codeReview, principal, isOwner };
    actors.set(userId, actor);
    if (!prev || prev.isOwner !== isOwner || !sameStringSet(prev.allowedEnvs, allowedEnvs)) {
      if (prev) ctx.remoteAccess.invalidate(principal);
      for (const agent of ctx.agents.list()) {
        if (owners.get(String(agent.session.id))?.userId !== userId) continue;
        syncAgentAccess(agent);
        void syncTeamMode(agent).catch(() => console.warn("协作权限更新失败"));
      }
    }
    return actor;
  }

  // 2. Register official RemoteAccess policy for WorkFollow users.
  const globalRole = Object.freeze({ actions: GLOBAL_USER_ACTIONS });
  let globalAdminRole = adminPolicy();
  ctx.inject(["typert"], (scope) => {
    const { local } = scope.typert;
    const refresh = () => {
      globalAdminRole = adminPolicy([...local.list()]);
      for (const actor of actors.values()) {
        if (actor.isOwner) ctx.remoteAccess.invalidate(actor.principal);
      }
    };
    refresh();
    local.subscribe(refresh); // Cordis binds the subscription lifetime to scope.
  });
  const workspaceRole = Object.freeze({ actions: WORKSPACE_USER_ACTIONS });
  const workspaceAdminRole = Object.freeze({ actions: WORKSPACE_ADMIN_ACTIONS });
  const sessionRole = Object.freeze({ actions: SESSION_USER_ACTIONS });
  const memberTeamRole = Object.freeze({ actions: [...SESSION_USER_ACTIONS, "agentTeams/setEnabled"] });
  const sessionAdminRole = Object.freeze({ actions: SESSION_ADMIN_ACTIONS });
  const scheduleHistoryRole = Object.freeze({ actions: SCHEDULE_HISTORY_ACTIONS });

  const disposePolicy = ctx.remoteAccess.registerPolicy(WORKFOLLOW_PRINCIPAL_KIND, {
    bindings(principal) {
      const actor = actors.get(principal.id);
      if (!actor) return [];
      const { userId, allowedEnvs, isOwner } = actor;
      function condition({ action, resource, args }) {
        if (action === "agentTeams/setEnabled" && ((!isOwner && !taskControl.members) ||
            (args !== undefined && args?.agentId !== resource.id) ||
            !canAccessSession(actor, owners.get(resource.id), action))) {
          return { kind: "deny", reason: "agent-team-disabled" };
        }
        if (!isOwner && action === "agentPresets/read" && args?.agentPreset === PATROL_PRESET) {
          return { kind: "deny", reason: "admin-preset" };
        }
        if (action !== "session/create") return { kind: "allow" };
        // Capability snapshots evaluate conditions without RPC args.
        if (args === undefined) {
          if (isOwner) return { kind: "allow" };
          if (resource?.kind === "workspace") {
            const code = envByWorkspaceId.get(String(resource.id));
            return code && allowedEnvs.has(code)
              ? { kind: "allow" } : { kind: "deny", reason: "workspace-not-allowed" };
          }
          return allowedEnvs.size > 0 ? { kind: "allow" } : { kind: "deny", reason: "no-allowed-workspace" };
        }
        const request = args?.request ?? args?.[0] ?? args;
        if (!request || typeof request !== "object") return { kind: "deny", reason: "missing-workspace" };
        const auth = requestContext.getStore();
        const preset = request.agentPreset ?? ctx.get("agentPresets")?.defaultId;
        if (preset === PATROL_PRESET && !(auth?.codeReview && auth.userId === userId)) {
          return { kind: "deny", reason: "admin-preset" };
        }
        const envCode = request.workspaceId
          ? envByWorkspaceId.get(String(request.workspaceId)) : findEnvByPath(request.cwd);
        if (request.sessionId) {
          const record = owners.get(request.sessionId);
          if (!canAccessSession(actor, record, action) || (!isOwner && record.envCode !== envCode)) {
            return { kind: "deny", reason: "session-owner-or-environment" };
          }
        }
        if (isOwner) return { kind: "allow" };
        return envCode && allowedEnvs.has(envCode)
          ? { kind: "allow" } : { kind: "deny", reason: "workspace-not-allowed" };
      }
      const result = [
        {
          resource: { kind: "global" },
          role: isOwner ? globalAdminRole : globalRole,
          condition,
        },
      ];

      if (isOwner) {
        const seenWorkspaceIds = new Set();
        for (const ws of ctx.workspaceRegistry.list()) {
          const wsId = String(ws.id);
          seenWorkspaceIds.add(wsId);
          result.push({
            resource: { kind: "workspace", id: wsId },
            role: workspaceAdminRole,
            condition,
          });
        }
        for (const envCode of allowedEnvs) {
          const wsId = workspaceIdByEnv.get(envCode);
          if (wsId && !seenWorkspaceIds.has(wsId)) {
            result.push({
              resource: { kind: "workspace", id: wsId },
              role: workspaceAdminRole,
              condition,
            });
          }
        }
      } else {
        if ([...allowedEnvs].some((envCode) => !workspaceIdByEnv.has(envCode))) {
          syncRegisteredWorkspaces();
        }
        for (const envCode of allowedEnvs) {
          const wsId = workspaceIdByEnv.get(envCode);
          if (wsId) {
            result.push({
              resource: { kind: "workspace", id: wsId },
              role: workspaceRole,
              condition,
            });
          }
        }
      }

      for (const [sessionId, record] of owners.entries()) {
        if (!canAccessSession(actor, record, "session/inspect")) continue;
        result.push({
          resource: { kind: "session", id: sessionId },
          role: record.isScheduled ? scheduleHistoryRole : (isOwner ? sessionAdminRole : taskControl.members ? memberTeamRole : sessionRole),
          condition,
        });
      }

      return result;
    },
    explain({ action }) {
      return `workfollow: action ${action} is not permitted for your account`;
    },
  });

  function agentPreset(agent) {
    return ctx.get("agentPresets")?.presetForSession?.(agent.session) ?? agent.session.header?.agentPreset;
  }

  ctx.inject(["agentPresets"], (presetCtx) => {
    const service = presetCtx.agentPresets;
    const list = service.remoteExportList;
    if (typeof list !== "function") return;
    service.remoteExportList = async function (...args) {
      const roster = await list.apply(this, args);
      if (requestContext.getStore()?.isOwner !== false) return roster;
      return { ...roster, presets: roster.presets.filter(({ id }) => id !== PATROL_PRESET) };
    };
    presetCtx.effect(() => () => { service.remoteExportList = list; });
  });

  function isAdminSession(agent, owner = owners.get(String(agent?.session.id))) {
    if (!owner || owner.isScheduled) return false;
    if (agent && agentPreset(agent) === PATROL_PRESET) return false;
    const actor = actors.get(owner.userId);
    if (actor) return actor.isOwner === true;
    return owner.role === "ROOT" && cfg.rootAsOwner;
  }

  // Never change the DSH-wide default. Respect a ROOT user's explicit off selection.
  async function syncTeamMode(agent) {
    const owner = owners.get(String(agent.session.id));
    if (!owner || owner.isScheduled || agent.session.header?.origin === "subagent" || agentPreset(agent) === PATROL_PRESET) return;
    const service = agent.ctx?.get("agentTeams") ?? ctx.get("agentTeams");
    if (!service) return;
    const selected = service.projection.stateOf(agent.session).enabled;
    if (isAdminSession(agent, owner)) {
      if (selected === undefined) await service.setEnabled(agent, true);
    } else if (!taskControl.members && selected) await service.setEnabled(agent, false);
  }

  function allowedTools(agent) {
    if (agent && agentPreset(agent) === PATROL_PRESET) return PATROL_ALLOWED_TOOLS;
    const record = owners.get(String(agent?.session.id));
    if (!record || record.isScheduled) return record?.isScheduled ? PATROL_ALLOWED_TOOLS : NO_TOOLS;
    if (isAdminSession(agent, record)) return ADMIN_CHAT_TOOLS;
    const actor = actors.get(record.userId);
    if (!actor?.allowedEnvs.has(record.envCode)) return NO_TOOLS;
    const teams = agent.ctx?.get("agentTeams") ?? ctx.get("agentTeams");
    return taskControl.members && teams?.isEnabled(agent) ? MEMBER_TEAM_TOOLS : MEMBER_CHAT_TOOLS;
  }

  function isToolAllowedForAgent(agent, toolName) {
    if (isAdminSession(agent)) return isAdminToolAllowed(toolName);
    return allowedTools(agent).has(toolName);
  }

  function syncAgentAccess(agent) {
    if (!agent) return;
    const tools = agent.ctx?.tools;
    if (!tools) return;
    const sessionId = String(agent.session.id);
    const owner = owners.get(sessionId);
    const admin = isAdminSession(agent, owner);
    const allowed = allowedTools(agent);
    const restrictionKey = admin ? "admin" : allowed;
    const previous = toolRestrictions.get(agent);
    // Team tools may mount after the first restriction, with the same role.
    const offered = new Set(tools.names?.(agent)?.restrictable ?? tools.getAll(agent).map(({ name }) => name));
    if (previous?.allowed !== restrictionKey || !sameStringSet(previous.offered, offered)) {
      previous?.dispose();
      const permit = admin ? isAdminToolAllowed : (name) => allowed.has(name);
      const dispose = tools.restrict({ allow: [...offered].filter(name => name !== "run_code" && permit(name)) });
      toolRestrictions.set(agent, { allowed: restrictionKey, offered, dispose });
    }

    if (!owner || owner.isScheduled) return;
    const actor = actors.get(owner.userId);
    const permissions = agent.ctx?.get("permissionPresets") ?? ctx.get("permissionPresets");
    if (!permissions) return;
    if (admin) {
      if (owner.adminPermissionVersion === ADMIN_PERMISSION_VERSION) return;
      if (permissions.current(agent.session) !== ADMIN_PERMISSION_PRESET) {
        permissions.set(agent.session, ADMIN_PERMISSION_PRESET);
      }
      const updated = { ...owner, adminPermissionInitialized: true, adminPermissionVersion: ADMIN_PERMISSION_VERSION };
      owners.set(sessionId, updated);
      try {
        writeOwnersFile(cfg.ownersFile, owners);
      } catch (error) {
        owners.set(sessionId, owner);
        throw error;
      }
      return;
    }
    // Only downgrade when the live actor is explicitly known to be non-admin.
    if (!actor || (!owner.adminPermissionInitialized && !owner.adminPermissionVersion)) return;
    permissions.set(agent.session, "read-only");
    const updated = { ...owner, adminPermissionInitialized: false, adminPermissionVersion: 0 };
    owners.set(sessionId, updated);
    try {
      writeOwnersFile(cfg.ownersFile, owners);
    } catch (error) {
      owners.set(sessionId, owner);
      throw error;
    }
  }

  // Presets can mount tools independently of the host overlay. Guard execution
  // as well as filtering the model-facing catalog.
  const disposeToolRestrictions = ctx.on("agent/created", async ({ agent }) => {
    const parent = agent.session.header?.parentSession;
    const inherited = parent && owners.get(String(parent));
    if (inherited && !inherited.isScheduled && agent.session.header.origin === "subagent") {
      const sessionId = String(agent.session.id);
      const existing = owners.get(sessionId);
      if (!existing || (!existing.isScheduled && existing.userId === inherited.userId)) {
        owners.set(sessionId, { ...(existing ?? inherited), sessionId, parentSessionId: String(parent), child: true });
      }
    }
    syncAgentAccess(agent);
    await syncTeamMode(agent);
    syncAgentAccess(agent);
  }, { global: true });
  const disposeTaskAgent = ctx.on("agent/disposed", ({ agent }) => {
    if (agent) taskControl.detach(agent);
  }, { global: true });
  ctx.inject(["agentTeams"], () => {
    for (const agent of ctx.agents.list()) void syncTeamMode(agent).catch(() => console.warn("协作模式初始化失败"));
  });
  ctx.inject(["permissionPresets"], () => {
    for (const agent of ctx.agents.list()) syncAgentAccess(agent);
  });
  ctx.inject(["tools"], (toolCtx) => {
    if (typeof toolCtx.tools.execute === "function") {
      const origExecute = toolCtx.tools.execute;
      toolCtx.tools.execute = function wrappedToolsExecute(input, ...rest) {
        const scope = { admin: isAdminSession(input?.agent), attachments: new Set() };
        return searchContext.run(scope, () => origExecute.call(this, input, ...rest));
      };
      toolCtx.effect(() => () => { toolCtx.tools.execute = origExecute; });
    }
    const senderFor = (sessionId) => {
      const owner = owners.get(sessionId);
      const actor = actors.get(owner?.userId);
      if (!owner?.isScheduled && !actor?.codeReview && canAccessSession(actor, owner, "session/prompt")) return owner.userId;
    };
    toolCtx.effect(() => registerTeamReportTool(toolCtx, cfg, senderFor));
    toolCtx.effect(() => registerReviewTool(toolCtx, cfg, senderFor));
    toolCtx.effect(() => registerNoteTools(toolCtx, cfg, senderFor));
    toolCtx.effect(() => registerUserFileTool(toolCtx, userFiles, (id) => owners.get(id), userWorkspaces));
    toolCtx.effect(() => registerUserWorkspaceTools(toolCtx, userWorkspaces, (id) => owners.get(id)));
    toolCtx.effect(() => registerGitBranchTools(toolCtx, gitBranches, (exec) => {
      const sessionId = String(exec.agent?.session.id);
      const owner = owners.get(sessionId);
      const environment = cfg.environments[owner?.envCode];
      const actor = actors.get(owner?.userId);
      const root = environment?.path ?? (actor?.isOwner && !owner?.isScheduled ? exec.agent?.session?.header?.cwd : undefined);
      if (root && (owner.isScheduled || canAccessSession(actor, owner, "session/prompt"))) {
        return { sessionId, root };
      }
    }));
    toolCtx.effect(() => registerDiagnosticsTools(toolCtx, diagnostics, (exec, name, args) => {
      const sessionId = String(exec.agent?.session.id);
      const owner = owners.get(sessionId);
      const environment = cfg.environments[owner?.envCode];
      const actor = actors.get(owner?.userId);
      const root = environment?.path ?? (actor?.isOwner && !owner?.isScheduled ? exec.agent?.session?.header?.cwd : undefined);
      const isDbTool = name.endsWith("_db");
      if (!root) return;
      if (owner?.isScheduled) {
        if (!isDbTool) return;
      } else if (!canAccessSession(actor, owner, "session/prompt")) {
        return;
      }
      if (!isToolAllowedForAgent(exec.agent, name)) return;
      if (usageAudit.restricted.has(sessionId) && !usageAudit.restricted.get(sessionId).has(name)) return;
      if ((!actor?.isOwner || owner?.isScheduled) && isDbTool) {
        const allowed = cfg.diagnostics.database_environments_by_env?.[owner.envCode];
        if (Array.isArray(allowed) && allowed.length && !allowed.some(code => String(code).toLowerCase() === args.environment?.toLowerCase())) {
          usageAudit.deny(sessionId, "database-environment");
          logAuthzDeny({ ...(actor ?? owner), layer: "tool", action: name, reason: "database-environment" });
          throw new Error("数据库环境未授权，请联系管理员核对当前工作区的数据库映射。");
        }
      }
      return { sessionId, envCode: owner.envCode, root };
    }));
    toolCtx.effect(() => toolCtx.tools.guard((exec) => {
      const { name, agent, arguments: args } = exec;
      const sessionId = String(agent?.session.id);
      const owner = owners.get(sessionId);
      const actor = actors.get(owner?.userId);
      const deny = (reason, message, target) => {
        usageAudit.deny(sessionId, reason, target);
        logAuthzDeny({ ...(actor ?? owner), layer: target ? "file" : "tool", action: name, target, reason });
        return message;
      };
      if (owner && !owner.isScheduled && !canAccessSession(actor, owner, "session/prompt")) {
        return deny("workspace-revoked", "当前工作区权限已变更。");
      }
      if (agent?.[runKey] && !/^[\w.-]+$/u.test(name)) {
        agent[runKey].stop("工具调用格式异常");
        return deny("invalid-tool", "工具调用格式异常。");
      }
      if (usageAudit.restricted.has(sessionId) && !usageAudit.restricted.get(sessionId).has(name)) {
        return deny("audit-only", "该任务只能使用对应的专用工具。");
      }
      if (!owner || !isToolAllowedForAgent(agent, name)) {
        agent?.[runKey]?.fail("工具不可用");
        return deny("tool-not-allowed", "该会话不能执行此工具。");
      }
      // System administrators have unrestricted host file read/write access in their own sessions.
      if (isAdminSession(agent, owner)) return;
      if (!["read", "glob", "grep", "present"].includes(name)) return;
      const key = name === "read" ? "file_path" : "path";
      const files = name === "present" ? args?.files : [{ path: args?.[key] ?? "." }];
      if (!Array.isArray(files) || !files.length) return deny("invalid-path", "请提供文件路径。");
      const normalized = [];
      for (const file of files) {
        const target = fileFence.readTarget(owner, file?.path);
        if (!target && name === "read" && fileFence.missingCodeFile(owner, file?.path)) {
          usageAudit.read(sessionId, file.path, null);
          return "FS_NOT_FOUND";
        }
        if (target && name === "read") usageAudit.read(sessionId, file.path, target.path);
        if (!target) return deny("file-scope", "只能读取当前环境、允许的技能目录和本人的文件。", file?.path);
        if (cfg.environments[owner.envCode]?.normalizedPath === normalizePath(target.root)) {
          const blocked = gitBranches.blockedWorkingTree(sessionId, target.root, target.path);
          if (blocked) return deny("branch-bound", blocked, file.path);
        }
        if (name === "grep" && target.attachment) searchContext.getStore()?.attachments.add(target.path);
        normalized.push(Object.freeze({ ...file, path: target.path }));
      }
      // Alpha.3 freezes the argument tree. Pass a detached, validated tree to execute.
      exec.arguments = Object.freeze(name === "present"
        ? { ...args, files: Object.freeze(normalized) } : { ...args, [key]: normalized[0].path });
    }));
  });
  ctx.inject(["subprocess"], (scope) => {
    scope.effect(() => protectSearchProcess(
      scope.subprocess,
      (cwd, singleFile) => searchContext.getStore()?.attachments.has(singleFile) ? [] : fileFence.searchExclusions(cwd),
      () => {
        if (searchContext.getStore()?.admin) return true;
        const reqActor = requestContext.getStore();
        return reqActor?.isOwner === true && reqActor?.action === "workspaceFiles/search";
      },
    ));
  });

  ctx.inject(["skills"], (scope) => {
    const service = scope.skills;
    const { snapshot, get } = service;
    const skillAllowed = (skill, options) => {
      const owner = owners.get(String(options?.scope?.session?.id));
      if (owner && isAdminSession(undefined, owner)) return Boolean(skill.path);
      // The host catalog has no current session, so only configured skill roots apply.
      return skill.path && fileFence.resolveRead(owner ?? { isScheduled: true }, skill.path, cfg.home);
    };
    service.snapshot = async function (options) {
      const result = await snapshot.call(this, options);
      return { ...result, skills: result.skills.filter((skill) => skillAllowed(skill, options)) };
    };
    service.get = async function (name, options) {
      const catalog = await this.snapshot(options);
      if (!catalog.skills.some((skill) => skill.name === name)) return undefined;
      const skill = await get.call(this, name, options);
      return skill && skillAllowed(skill, options) ? skill : undefined;
    };
    scope.effect(() => () => { service.snapshot = snapshot; service.get = get; });
  });

  ctx.inject(["sessionReferenceResolver"], (scope) => {
    const service = scope.sessionReferenceResolver;
    const { prepare } = service;
    service.prepare = function (agent, content, references, ...rest) {
      const record = owners.get(String(agent.session.id));
      const actor = actors.get(record?.userId);
      if (!record || references.some(({ sessionId }) => {
        const source = owners.get(sessionId);
        return source?.isScheduled || !canAccessSession(actor, source, "session/inspect");
      })) {
        logAuthzDeny({ ...actor, layer: "rpc", action: "session/reference", reason: "session-owner" });
        throw new Error("只能引用本人有权查看的对话。");
      }
      return prepare.call(this, agent, content, references, ...rest);
    };
    scope.effect(() => () => { service.prepare = prepare; });
  });

  ctx.inject(["sessionQuery"], (scope) => {
    const service = scope.sessionQuery;
    const { searchSessions } = service;
    service.searchSessions = function (request, ...rest) {
      const actor = requestContext.getStore();
      if (actor?.action !== "session/search") return searchSessions.call(this, request, ...rest);
      const ids = [...owners].filter(([, record]) => canAccessSession(actor, record, "session/search")).map(([id]) => id);
      if (!ids.length) return Promise.resolve({ items: [], hasMore: false });
      return searchSessions.call(this, {
        ...request, sessionFilters: [...(request.sessionFilters ?? []), { kind: "id", values: ids }],
      }, ...rest);
    };
    scope.effect(() => () => { service.searchSessions = searchSessions; });
  });

  ctx.inject(["schedule"], (scheduleCtx) => {
    const service = scheduleCtx.schedule;
    const create = service.create;
    const edit = service.edit;
    function scheduleAdmin(sessionId) {
      const record = owners.get(sessionId);
      const actor = sessionId ? actors.get(record?.userId) : requestContext.getStore();
      if (!actor?.isOwner || record?.isScheduled) throw new Error("只有系统管理员可以管理定时任务。");
      return actor;
    }

    function patrolTarget(target, prompt) {
      if (!["new", "new_once"].includes(target?.kind) ||
          (target.kind === "new" && target.create?.agentPreset === PATROL_PRESET) ||
          ![undefined, STANDARD_PRESET, PATROL_PRESET].includes(target.create?.agentPreset) ||
          planFor(prompt ?? "").kind === "other") return target;
      return { kind: "new", create: { ...target.create, agentPreset: PATROL_PRESET } };
    }

    function scheduleTarget(target, actor) {
      if (target?.kind === "session") {
        if (canAccessSession(actor, owners.get(target.sessionId), "session/inspect")) return target;
        logAuthzDeny({ ...actor, layer: "rpc", action: "schedule/target", reason: "session-owner" });
        throw new Error("请选择自己的会话或已有的定时任务会话。");
      }
      const envCode = findEnvByPath(target?.create?.cwd);
      const preset = target?.create?.agentPreset ?? (target?.kind === "new" ? PATROL_PRESET : STANDARD_PRESET);
      if (!envCode || !actor.allowedEnvs.has(envCode) || ![STANDARD_PRESET, PATROL_PRESET].includes(preset)) {
        throw new Error("请选择已配置的工作区和可用的会话模式。");
      }
      return { ...target, create: { ...target.create, agentPreset: preset } };
    }
    service.create = function (request, sessionId, ...args) {
      const actor = scheduleAdmin(sessionId);
      const target = sessionId ? patrolTarget(request.target, request.prompt) : request.target;
      return create.call(this, { ...request, target: scheduleTarget(target, actor) }, sessionId, ...args);
    };
    service.edit = async function (request, sessionId, ...args) {
      const actor = scheduleAdmin(sessionId);
      const patch = request.patch;
      let target = patch?.target;
      if (sessionId && target?.kind !== "session" && (target || patch?.prompt !== undefined)) {
        const current = target && patch.prompt !== undefined ? undefined : await service.view({ id: request.id });
        const original = target ?? current?.target;
        const normalized = patrolTarget(original, patch.prompt ?? current?.prompt);
        if (normalized !== original) {
          target = normalized;
          if (current && request.expectedUpdatedAt === undefined) {
            request = { ...request, expectedUpdatedAt: current.updatedAt ?? null };
          }
        }
      }
      if (target) {
        request = { ...request, patch: { ...patch, target: scheduleTarget(target, actor) } };
      }
      return edit.call(this, request, sessionId, ...args);
    };
    scheduleCtx.effect(() => () => { service.create = create; service.edit = edit; });
  });
  const disposeScheduledAgentGuard = ctx.on("schedule/resolve-agent", async (_id, next) => {
    const agent = await next();
    const sessionId = String(agent.session.id);
    const existing = owners.get(sessionId);
    const cwd = agent.session.header?.cwd;
    if (!findEnvByPath(cwd)) throw new Error("定时任务只能运行于已配置的工作区。");
    if (existing && !existing.isScheduled) {
      const actor = actors.get(existing.userId);
      if (actor ? !actor.isOwner : existing.role !== "ROOT") throw new Error("定时任务只能复用管理员自己的会话。");
      return agent;
    }
    if (![STANDARD_PRESET, PATROL_PRESET].includes(agentPreset(agent))) throw new Error("定时任务的会话模式不可用。");
    recordOwnedSession(sessionId, cwd, { userId: SCHEDULE_USER, role: "SYSTEM", isScheduled: true });
    ctx.get("permissionPresets")?.set(agent.session, "scheduled-read-only");
    // Standard scheduled sessions acquire ownership only after agent/created.
    syncAgentAccess(agent);
    if (!agent.ctx.tools.getAll(agent).some(t => t.name === "wf_sync_and_diff")) {
      installPatrolTools({ tools: agent.ctx.tools, sessionQuery: ctx.get("sessionQuery") });
    }
    taskControl.attach(agent, owners.get(sessionId).envCode);
    return agent;
  }, { global: true });

  // 3. Wrap synchronous sessions.enter(session) to persist session ownership
  //    BEFORE workspace.attachSession() emits the workspace/follow upsert frame.
  const origSessionEnter = ctx.sessions.enter.bind(ctx.sessions);

  function recordOwnedSession(sessionId, cwd, auth) {
    if (!isSafeId(sessionId) || !auth) return;
    const sid = String(sessionId);
    const existing = owners.get(sid);
    if (existing) return;
    let envCode = findEnvByPath(cwd);
    let matchedWorkspace = null;
    if (!envCode) {
      matchedWorkspace = ctx.workspaceRegistry.list().find(
        (w) => w.sessionIds?.includes(sid) || (cwd && normalizePath(w.path) === normalizePath(cwd)),
      );
      if (matchedWorkspace) envCode = envByWorkspaceId.get(String(matchedWorkspace.id));
    }
    if (!envCode && auth.isOwner && !auth.isScheduled) {
      envCode = "__admin__";
    }
    if (!envCode || (!auth.isScheduled && !auth.isOwner && !auth.allowedEnvs.has(envCode))) return;
    owners.set(sid, {
      sessionId: sid,
      userId: auth.userId,
      role: auth.role,
      envCode,
      workspaceId: workspaceIdByEnv.get(envCode) || (matchedWorkspace ? String(matchedWorkspace.id) : null),
      isScheduled: auth.isScheduled === true,
      createdAt: new Date().toISOString(),
    });
    try {
      writeOwnersFile(cfg.ownersFile, owners);
    } catch (error) {
      owners.delete(sid);
      throw error;
    }
    if (auth.principal) ctx.remoteAccess.invalidate(auth.principal);
  }

  ctx.sessions.enter = function wrappedSessionEnter(session, ...rest) {
    const auth = requestContext.getStore();
    if (session && (auth?.action === "session/create" || auth?.action === "session/fork")) {
      const cwd = session.cwd ?? session.header?.cwd;
      recordOwnedSession(session.id, cwd, auth);
    }
    return origSessionEnter(session, ...rest);
  };

  // Authentication returns a separate owner peer for each admin. Scoped peers
  // are used inside the gateway for conversation reads and writes.
  ctx.inject(["connection.authentication"], (scope) => {
    scope.effect(() => scope["connection.authentication"].register({
      authenticate(request) {
        if (!privacyReady) return undefined;
        const actor = authenticateRequest(request);
        if ("rejection" in actor) return undefined;
        return getOrCreatePeer(actor, actor.isOwner);
      },
    }));
  });
  const disposeIpGuardHttp = ctx.on("webserver/request", async (req, res, next) => {
    const actor = authenticateRequest(req);
    if ("rejection" in actor || !privacyReady) {
      res.writeHead(actor.rejection || 503, { "content-type": "text/plain; charset=utf-8" });
      res.end("DSH authorization unavailable");
      return;
    }
    await next();
  }, { global: true });
  const disposeIpGuardWs = ctx.on("webserver/upgrade", async (req, socket, _head, peer, next) => {
    const actor = authenticateRequest(req);
    if ("rejection" in actor || !privacyReady || peerIdentities.get(peer)?.userId !== actor.userId) {
      socket.end("HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 9\r\n\r\nforbidden");
      return;
    }
    await next();
  }, { global: true });

  function attachmentIdOf(part) {
    if (part.type === "file" || part.type === "image") return part.attachment?.attachmentId;
  }

  function readAttachment(userId, attachmentId, sessionId) {
    if (!attachmentId || typeof attachmentId !== "string") return false;
    const allowed = attachmentOwners.get(attachmentId);
    if (Array.isArray(allowed) && allowed.includes(userId)) return true;
    const owner = owners.get(sessionId);
    if (!owner || owner.isScheduled || owner.userId !== userId) return false;
    for (const id of [sessionId, owner.parentSessionId]) {
      const source = owners.get(id);
      if (!source || source.isScheduled || source.userId !== userId || source.envCode !== owner.envCode) continue;
      const events = ctx.sessions.get(id)?.snapshotEvents() ?? [];
      if (events.some(event => {
        if (event.type !== "user/message") return false;
        const content = event.data?.content ?? event.data?.message?.content;
        return Array.isArray(content) && content.some(part => attachmentIdOf(part) === attachmentId);
      })) return true;
    }
    return false;
  }

  function recordAttachments(userId, parts) {
    const changed = new Map();
    for (const part of parts) {
      const id = attachmentIdOf(part);
      if (!id || typeof id !== "string") continue;
      const previous = attachmentOwners.get(id);
      const users = Array.isArray(previous) ? previous : [];
      if (users.includes(userId)) continue;
      changed.set(id, previous);
      attachmentOwners.set(id, [...users, userId]);
    }
    if (!changed.size) return;
    try {
      writeOwnersFile(cfg.attachmentsFile, attachmentOwners);
    } catch (error) {
      for (const [id, previous] of changed) {
        if (previous === undefined) attachmentOwners.delete(id);
        else attachmentOwners.set(id, previous);
      }
      throw error;
    }
  }

  ctx.inject(["fileUploads", "attachments"], (scope) => {
    const uploads = scope.fileUploads;
    const attachments = scope.attachments;
    const { stage } = uploads;
    const { admitPromptContent } = attachments;
    uploads.stage = function (agent, staged) {
      const receipt = stage.call(this, agent, staged);
      const actor = requestContext.getStore();
      const record = owners.get(String(agent.session.id));
      if (canAccessSession(actor, record, "fileUploads/upload")) {
        recordAttachments(actor.userId, [staged]);
      }
      return receipt;
    };
    attachments.admitPromptContent = async function (input, ...args) {
      const output = await admitPromptContent.call(this, input, ...args);
      const actor = requestContext.getStore();
      // DSH resolves receipts against the prompt's agent before admission.
      if (actor?.action === "session/prompt" && canAccessSession(actor, owners.get(actor.sessionId), actor.action)) {
        recordAttachments(actor.userId, output);
      }
      return output;
    };
    scope.effect(() => () => { uploads.stage = stage; attachments.admitPromptContent = admitPromptContent; });
    // DSH reserves anonymous exact Fetch handlers for native owner use.
    // Give the WorkFollow carrier its own secured entry to the same storage.
    scope.effect(() => scope.webServer.register({
      kind: "exact", path: "/api/session/uploadFileBinary",
      async handler(req, res) {
        const actor = authenticateRequest(req);
        if ("rejection" in actor) { res.writeHead(actor.rejection).end(); return; }
        if (req.method !== "POST") { res.writeHead(405, { allow: "POST" }).end(); return; }
        if (headerValue(req.headers, "content-type")?.split(";")[0].trim().toLowerCase() !== "application/octet-stream") {
          res.writeHead(415).end();
          return;
        }
        const query = new URL(req.url, "http://localhost").searchParams;
        const sessionId = query.get("sessionId");
        if (!canAccessSession(actor, owners.get(sessionId), "fileUploads/upload")) {
          logAuthzDeny({ ...actor, layer: "http", action: "upload", reason: "session-owner" });
          res.writeHead(403).end();
          return;
        }
        const control = new AbortController();
        res.once("close", () => control.abort());
        const input = { sessionId, data: req, signal: control.signal, name: query.get("name") ?? undefined };
        const mediaType = query.get("mediaType");
        let result;
        try {
          const value = await requestContext.run(actor, () => mediaType === null
            ? uploads.uploadStream(input) : uploads.uploadImageStream({ ...input, mediaType }));
          result = { ok: true, value };
        } catch (error) {
          const known = error.isDSHRemoteError === true;
          result = { ok: false, error: known
            ? { code: error.code, message: error.message, details: error.details }
            : { code: "gateway/internal", message: "文件上传失败。", details: {} } };
        }
        if (!res.destroyed) {
          res.writeHead(200, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" });
          res.end(JSON.stringify(result));
        }
      },
    }));
  });

  // 5. Source-level UI control on index.html:
  //    - For non-admin users: remove Settings / Directory-Picker / Permission-Preset plugins
  //      directly from __DSH_BOOT__ so the browser never mounts Settings UI at all.
  //    - For ROOT admins: keep full native DSH UI so admin configures models & global settings
  //      in one shared DSH_HOME for all users.
  const isHiddenForNonAdmin = (plugin) => {
    const id = typeof plugin === "string" ? plugin : (plugin?.id || plugin?.name || "");
    if (typeof id !== "string" || !id) return false;
    // Keep base `@deepseek-ai/dsh-client-ui-settings` because `dsh-client-locale` and
    // `dsh-client-ui-theme` depend on its `configForms` service; strip every settings
    // sub-page (`dsh-client-ui-settings-*`), directory pickers, and permission preset switchers.
    return (
      id === "ui-schedule" || id === "ui-permission" || id.includes("ui-connector-account") ||
      id.includes("ui-plugin-manager") || id.includes("ui-plugin-market") ||
      id.includes("dsh-client-ui-schedule") ||
      id.startsWith("ui-settings-") ||
      id.includes("dsh-client-ui-settings-") ||
      id.includes("dsh-client-ui-directory-picker") ||
      id.includes("dsh-client-ui-permission-presets")
    );
  };

  const origCollectIndexInjections = ctx.webServer.collectIndexInjections.bind(ctx.webServer);
  ctx.webServer.collectIndexInjections = function wrappedCollectIndexInjections(peer, ...rest) {
    const table = origCollectIndexInjections(peer, ...rest);
    const auth = actors.get(peerIdentities.get(peer)?.userId) ?? requestContext.getStore();
    if (!auth) return table;

    for (let i = 0; i < table.length; i += 1) {
      const row = table[i];
      if (row?.kind === "global" && row.name === REMOTE_ACCESS_SNAPSHOT_KEY) {
        // Match the principal used by remoteAccess/follow from the first paint.
        table[i] = { ...row, value: ctx.remoteAccess.snapshotFor(auth.principal) };
      } else if (!auth.isOwner && row?.kind === "global" && row.name === "__DSH_BOOT__" && row.value && typeof row.value === "object") {
        const nextValue = { ...row.value };
        const keptIds = new Set();
        if (Array.isArray(nextValue.entries)) {
          nextValue.entries = nextValue.entries.filter((entry) => {
            if (isHiddenForNonAdmin(entry)) return false;
            if (entry?.id) keptIds.add(entry.id);
            return true;
          });
        }
        if (Array.isArray(nextValue.batches)) {
          nextValue.batches = nextValue.batches
            .map((batch) => ({
              ...batch,
              entries: Array.isArray(batch?.entries)
                ? batch.entries.filter((id) => !isHiddenForNonAdmin(id) && (keptIds.size === 0 || keptIds.has(id)))
                : batch?.entries,
            }))
            .filter((batch) => !Array.isArray(batch.entries) || batch.entries.length > 0);
        }
        if (Array.isArray(nextValue.plugins)) {
          nextValue.plugins = nextValue.plugins.filter((entry) => !isHiddenForNonAdmin(entry));
        }
        table[i] = { ...row, value: nextValue };
      }
    }
    if (auth.isOwner) return table;
    table.push({
      kind: "style",
      text: '[class*="settingsArea"], [aria-label="添加工作区"], [aria-label="Add workspace"] { display: none !important; }',
    });
    return table;
  };

  const isRunning = (id) => ctx.agents.get(id)?.status === "running";
  const concurrency = createConcurrencyPools({
    limits: cfg.limits,
    isRunning,
    *runningSessions() {
      for (const session of ctx.sessions.list()) {
        if (session.header?.parentSession) continue;
        const id = String(session.id);
        if (isRunning(id)) yield [id, owners.get(id)];
      }
    },
    onEvent(event, details) {
      console.log(`[workfollow-dsh-bridge] queue ${event} ${JSON.stringify(details)}`);
    },
  });
  const disposeAgentStatus = ctx.on("agent/status", ({ agent, status }) => {
    if (!agent.session.header?.parentSession) concurrency.agentStatus(String(agent.session.id), status);
  }, { global: true });
  const pollTimer = setInterval(concurrency.wakeWaiters, 300);
  pollTimer.unref?.();

  ctx.inject(["typertGateway"], (scope) => {
    const restore = protectGateway(scope.typertGateway, {
      onFeedback: usageAudit.feedback,
      actorForPeer(peer) {
        const identity = peerIdentities.get(peer);
        const actor = actors.get(identity?.userId);
        if (actor && identity.asOwner && !actor.isOwner) return { ...actor, isOwner: false };
        return actor;
      },
      membersCanCollaborate: () => taskControl.members,
      scopedPeer: getOrCreatePeer,
      scopedAction: action => globalAdminRole.scoped.has(action),
      requestContext,
      owners,
      readAttachment,
      fileFence,
      branchBlocked: (id, target) => {
        const env = cfg.environments[owners.get(id)?.envCode];
        return env?.normalizedPath === normalizePath(target.root) &&
          Boolean(gitBranches.blockedWorkingTree(id, target.root, target.path));
      },
      acquire: concurrency.acquire,
      async onSessionCreated(sessionId, actor) {
        // Reusing a live blank session skips sessions.enter and agent/created.
        const agent = ctx.agents.get(sessionId);
        const session = agent?.session ?? ctx.sessions.get(sessionId);
        if (!session) return;
        recordOwnedSession(sessionId, session.cwd ?? session.header?.cwd, actor);
        if (!agent || !canAccessSession(actor, owners.get(sessionId), "session/prompt")) return;
        syncAgentAccess(agent);
        await syncTeamMode(agent);
        syncAgentAccess(agent);
      },
      beforePrompt: (sessionId) => {
        const agent = ctx.agents.get(sessionId);
        if (agent) syncAgentAccess(agent);
      },
      onWorkspaceChanged: (actor) => {
        syncRegisteredWorkspaces();
        if (actor?.principal) ctx.remoteAccess.invalidate(actor.principal);
        for (const other of actors.values()) {
          if (other.principal && other.principal !== actor?.principal) {
            ctx.remoteAccess.invalidate(other.principal);
          }
        }
      },
    });
    privacyReady = true;
    console.log("[workfollow-dsh-bridge] session isolation ready");
    scope.effect(() => () => { privacyReady = false; restore(); });
  });

  ctx.inject(["clientModules", "typertGateway"], (scope) => {
    scope.effect(() => connectScheduleHistory(scope.clientModules));
    scope.effect(() => registerScheduleHistory(scope.webServer, {
      authenticateRequest, owners,
      readPage(actor, sessionId, beforeSeq, signal) {
        const request = { address: { kind: "session", sessionId }, maxMessages: 30 };
        if (beforeSeq !== undefined) request.beforeSeq = beforeSeq;
        return scope.typertGateway.invoke({
          namespace: "session", method: "page", args: { request }, peer: getOrCreatePeer(actor), signal,
        });
      },
    }));
  });

  const disposeWaterfall = ctx.on("connection/request", async (req, res, next) => {
    const actor = authenticateRequest(req);
    if ("rejection" in actor || !privacyReady) {
      res.writeHead(actor.rejection || 503, { "content-type": "text/plain; charset=utf-8" });
      res.end("DSH authorization unavailable");
      return;
    }

    const url = new URL(req.url || "/", "http://localhost");
    // The native metadata endpoint is owner-only. Members can preview inline,
    // but have no desktop on the bridge host and must never get a native opener.
    if (!actor.isOwner && req.method === "GET" && url.pathname === "/api/present.host") {
      res.writeHead(200, { "content-type": "application/json; charset=utf-8", "cache-control": "private, no-store" });
      res.end(JSON.stringify({ name: "WorkFollow", available: false, fileManager: null }));
      return;
    }
    // Native file, change and export handlers bypass Typert. Bind their URL
    // parameters too, including handlers which interpret repeated keys differently.
    const sessionIds = url.searchParams.getAll("sessionId");
    if (sessionIds.some(id => !canAccessSession(actor, owners.get(id), "session/attachment"))) {
      logAuthzDeny({ ...actor, layer: "http", action: "session-resource", reason: "session-owner" });
      res.writeHead(403).end();
      return;
    }
    if (url.pathname === "/api/file") {
      if (!["GET", "HEAD"].includes(req.method)) return res.writeHead(405).end();
      const filePath = url.searchParams.get("path");
      const sessionId = url.searchParams.get("sessionId");
      let target;
      const record = sessionId ? owners.get(sessionId) : undefined;
      if (actor.isOwner && (!record || !record.isScheduled)) {
        if (typeof filePath === "string" && filePath && !filePath.includes("\0")) {
          const base = record
            ? (cfg.environments[record.envCode]?.path
              ?? ctx.workspaceRegistry.list().find((w) => String(w.id) === String(record.workspaceId))?.path
              ?? ctx.agents.get(sessionId)?.session?.header?.cwd)
            : Object.values(cfg.environments)[0]?.path;
          const candidate = isAbsolute(filePath) ? resolve(filePath) : (base ? resolve(base, filePath) : undefined);
          if (candidate) {
            try {
              target = { path: realpathSync.native(candidate) };
            } catch {
              target = { path: candidate };
            }
          }
        }
      } else if (sessionId) {
        target = fileFence.readTarget(record, filePath);
        if (target && cfg.environments[record.envCode]?.normalizedPath === normalizePath(target.root) &&
            gitBranches.blockedWorkingTree(sessionId, target.root, target.path)) target = undefined;
      } else if (filePath) {
        // The version redirect omits sessionId. Revalidate against the same user's grants.
        for (const envCode of actor.allowedEnvs) {
          target = fileFence.readTarget({ userId: actor.userId, envCode }, filePath);
          if (target) break;
        }
      }
      if (!target) {
        logAuthzDeny({ ...actor, layer: "http", action: "file", target: filePath, reason: "file-scope" });
        res.writeHead(403, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" });
        res.end(JSON.stringify({ ok: false, error: { code: "remote-access/denied", message: "无法访问该文件。" } }));
        return;
      }
      let file;
      try {
        file = openPreview(target.path, ctx.get("attachments")?.imageLimits?.maxImageBytes);
      } catch {
        // A file can disappear between validation and opening.
      }
      if (!file) return res.writeHead(404).end();
      res.writeHead(200, {
        "content-type": file.type, "content-length": file.size, "cache-control": "private, no-store",
        "x-content-type-options": "nosniff", "content-security-policy": "sandbox; default-src 'none'",
      });
      if (req.method === "HEAD") {
        closeSync(file.fd);
        res.end();
      } else {
        await pipeline(createReadStream(null, { fd: file.fd }), res);
      }
      return;
    }
    await requestContext.run(actor, () => next());
  }, { global: true });

  // Only ROOT can change the shared default. Member choices stay session-local.
  ctx.inject(["agentDefaultModel"], (modelCtx) => {
    const service = modelCtx.agentDefaultModel;
    const saveSelection = service.saveSelection;
    service.saveSelection = function (selection, ...args) {
      if (requestContext.getStore()?.isOwner === false) return Promise.resolve();
      return saveSelection.call(this, selection, ...args);
    };
    modelCtx.effect(() => () => { service.saveSelection = saveSelection; });
  });

  // 7. Internal management API for live global concurrency limits (hot-reload, persisted).
  function serializeLimits(limits) {
    return {
      max_concurrent: limits.maxConcurrent,
      admin_reserved_concurrent: limits.adminReservedConcurrent,
      max_per_user: limits.maxPerUser,
      max_queue_size: limits.maxQueueSize,
      queue_wait_timeout_seconds: Math.round(limits.queueWaitTimeoutMs / 1000),
    };
  }

  function limitsPayload() {
    return { limits: serializeLimits(cfg.limits), load: concurrency.load() };
  }

  function readJsonBody(req) {
    return new Promise((resolveBody, rejectBody) => {
      const chunks = [];
      let total = 0;
      req.on("data", (chunk) => {
        total += chunk.length;
        if (total > 65536) {
          rejectBody(new Error("body too large"));
          req.destroy();
          return;
        }
        chunks.push(chunk);
      });
      req.on("end", () => {
        try {
          resolveBody(JSON.parse(Buffer.concat(chunks).toString("utf8") || "{}"));
        } catch (err) {
          rejectBody(err);
        }
      });
      req.on("error", rejectBody);
    });
  }

  const disposeInspectRoute = ctx.webServer.register({
    kind: "exact", path: "/internal/workfollow/access-inspect", auth: "anonymous",
    handler(req, res) {
      const actor = authenticateRequest(req);
      if ("rejection" in actor) return res.writeHead(actor.rejection).end();
      if (actor.role !== "ROOT") {
        logAuthzDeny({ ...actor, layer: "http", action: "access-inspect", reason: "root-required" });
        return res.writeHead(403).end();
      }
      if (req.method !== "GET") return res.writeHead(405).end();
      const query = new URL(req.url, "http://localhost").searchParams;
      const userId = query.get("user_id");
      if (!isSafeId(userId)) return res.writeHead(400).end();
      const admin = query.get("role") === "ROOT" && cfg.rootAsOwner;
      const active = query.get("status") !== "DISABLED";
      const codes = admin ? Object.keys(cfg.environments) : (query.get("allowed_envs") || "").split(",").filter(Boolean);
      const reasons = [];
      if (!active) reasons.push("账号已停用");
      if (!privacyReady) reasons.push("会话隔离服务未就绪");
      if (!codes.length) reasons.push(admin ? "桥接未配置工作区" : "未加入授权团队");
      syncRegisteredWorkspaces();
      const workspaces = codes.map(code => {
        const name = canonicalEnvCode(code);
        const env = cfg.environments[name];
        const workspace_id = workspaceIdByEnv.get(name) ?? null;
        let path_exists = false;
        try { path_exists = !!env && statSync(env.path).isDirectory(); } catch { /* inaccessible */ }
        if (!env) reasons.push(code + " 未在 bridge.json 配置");
        else if (!path_exists) reasons.push(code + " 工作区目录不存在或不可访问");
        else if (!workspace_id) reasons.push(code + " 工作区未注册");
        return { env_code: code, workspace_id, path_exists };
      });
      const can_create_session = active && privacyReady && workspaces.some(row => row.path_exists && row.workspace_id);
      const canonicalCodes = new Set(codes.map(canonicalEnvCode).filter(Boolean));
      // Agent-local tools are registered by the preset. Never create a probe session or impersonate the target.
      const live = ctx.agents.list().find(agent => {
        const record = owners.get(String(agent.session.id));
        return record?.userId === userId && !record.isScheduled &&
          (admin || canonicalCodes.has(record.envCode)) &&
          agentPreset(agent) === STANDARD_PRESET;
      });
      const allowed = admin ? ADMIN_CHAT_TOOLS : MEMBER_CHAT_TOOLS;
      const tools = live
        ? live.ctx.tools.getAll(live).filter(tool => (admin ? isAdminToolAllowed(tool.name) : allowed.has(tool.name)))
        : null;
      res.writeHead(200, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" });
      res.end(JSON.stringify({ workspaces, can_create_session, reasons,
        tool_count: can_create_session ? (tools?.length ?? allowed.size) : 0,
        tool_source: tools ? "session" : "policy",
      }));
    },
  });

  const disposeTaskRoute = ctx.webServer.register({
    kind: "exact", path: "/internal/workfollow/task-control", auth: "anonymous",
    handler: async (req,res) => {
      const auth = authenticateRequest(req);
      const reply = (status,data) => {
        res.writeHead(status, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" });
        res.end(JSON.stringify(data));
      };
      if (auth.rejection || !auth.isOwner) return reply(auth.rejection ?? 403,{detail:"仅系统管理员可管理任务"});
      if (req.method !== "POST") return reply(405,{detail:"POST required"});
      try {
        const body = await readJsonBody(req);
        const result = await taskControl.manage(ctx.get("schedule"),body);
        reply(200,result);
      } catch (error) {
        const detail = /^(?:[\u4e00-\u9fff]|Git 分支)/u.test(error?.message) && error.message.length < 60 ? error.message : "任务操作失败，请检查设置和任务状态";
        reply(400,{detail});
      }
    }
  });

  const disposeCodeSnippetRoute = ctx.webServer.register({
    kind: "exact",
    path: "/internal/workfollow/code-snippet",
    auth: "anonymous",
    handler: async (req, res) => {
      const reply = (status, data) => {
        res.writeHead(status, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" });
        res.end(JSON.stringify(data));
      };
      const auth = authenticateRequest(req);
      if ("rejection" in auth) {
        return reply(auth.rejection, { detail: auth.rejection === 401 ? "unauthorized" : "forbidden" });
      }
      if (req.method !== "POST") return reply(405, { detail: "POST required" });
      let body;
      try {
        body = await readJsonBody(req);
      } catch {
        return reply(400, { detail: "invalid JSON body" });
      }
      const envCode = canonicalEnvCode(body.env_code);
      const env = envCode ? cfg.environments[envCode] : null;
      if (!env) return reply(404, { detail: "当前环境未配置代码目录" });
      if (auth.role !== "ROOT" && !(auth.allowedEnvs || []).map(canonicalEnvCode).includes(envCode)) {
        logAuthzDeny({ ...auth, layer: "http", action: "code-snippet", reason: "env-not-allowed" });
        return reply(403, { detail: "无权查看该环境代码" });
      }
      try {
        const snippet = await gitBranches.readSnippet(env.path, body);
        return reply(200, snippet);
      } catch (err) {
        const detail = typeof err?.message === "string" && err.message.length < 120
          ? err.message
          : "无法读取对应分支的代码片段";
        return reply(404, { detail });
      }
    },
  });

  const disposeLimitsRoute = ctx.webServer.register({
    kind: "exact",
    path: "/internal/workfollow/limits",
    auth: "anonymous",
    handler: async (req, res) => {
      const auth = authenticateRequest(req);
      if ("rejection" in auth) {
        res.writeHead(auth.rejection, { "content-type": "application/json; charset=utf-8" });
        res.end(JSON.stringify({ detail: auth.rejection === 401 ? "unauthorized" : "forbidden" }));
        return;
      }
      if (req.method === "GET") {
        res.writeHead(200, { "content-type": "application/json; charset=utf-8" });
        res.end(JSON.stringify(limitsPayload()));
        return;
      }
      if (req.method === "PUT") {
        if (auth.role !== "ROOT") {
          logAuthzDeny({ ...auth, layer: "http", action: "limits", reason: "root-required" });
          res.writeHead(403, { "content-type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ detail: "ROOT role required" }));
          return;
        }
        let body;
        try {
          body = await readJsonBody(req);
        } catch {
          res.writeHead(400, { "content-type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ detail: "invalid JSON body" }));
          return;
        }
        const nextMaxConcurrent = Number(body.max_concurrent ?? cfg.limits.maxConcurrent);
        const nextAdminReserved = body.admin_reserved_concurrent ?? cfg.limits.adminReservedConcurrent;
        const nextMaxPerUser = Number(body.max_per_user ?? cfg.limits.maxPerUser);
        const nextMaxQueueSize = Number(body.max_queue_size ?? cfg.limits.maxQueueSize);
        const nextTimeoutSec = Number(body.queue_wait_timeout_seconds ?? Math.round(cfg.limits.queueWaitTimeoutMs / 1000));
        if (
          !Number.isInteger(nextMaxConcurrent) || nextMaxConcurrent < 1 || nextMaxConcurrent > 50 ||
          !Number.isInteger(nextAdminReserved) || nextAdminReserved < 0 || nextAdminReserved > 10 ||
          !Number.isInteger(nextMaxPerUser) || nextMaxPerUser < 1 || nextMaxPerUser > 10 ||
          !Number.isInteger(nextMaxQueueSize) || nextMaxQueueSize < 0 || nextMaxQueueSize > 200 ||
          !Number.isInteger(nextTimeoutSec) || nextTimeoutSec < 5 || nextTimeoutSec > 3600
        ) {
          res.writeHead(400, { "content-type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ detail: "concurrency limit values out of range" }));
          return;
        }
        const nextLimits = {
          maxConcurrent: nextMaxConcurrent,
          adminReservedConcurrent: nextAdminReserved,
          maxPerUser: nextMaxPerUser,
          maxQueueSize: nextMaxQueueSize,
          queueWaitTimeoutMs: nextTimeoutSec * 1000,
        };
        try {
          writeStateFile(cfg.limitsFile, serializeLimits(nextLimits));
        } catch (err) {
          console.error("[workfollow-dsh-bridge] failed to persist limits:", err);
          res.writeHead(500, { "content-type": "application/json; charset=utf-8" });
          res.end(JSON.stringify({ detail: "保存并发配置失败" }));
          return;
        }
        Object.assign(cfg.limits, nextLimits);
        concurrency.wakeWaiters();
        res.writeHead(200, { "content-type": "application/json; charset=utf-8" });
        res.end(JSON.stringify(limitsPayload()));
        return;
      }
      res.writeHead(405, { "content-type": "application/json; charset=utf-8" });
      res.end(JSON.stringify({ detail: "method not allowed" }));
    },
  });

  function sweepUserFiles() {
    try {
      void usageAudit.sweep();
      userFiles.sweep();
    } catch (error) {
      console.warn("[workfollow-dsh-bridge] failed to clean expired user files:", error.message);
    }
  }

  sweepUserFiles();
  const sweepTimer = setInterval(sweepUserFiles, 6 * 60 * 60 * 1000);
  sweepTimer.unref?.();
  const disposePersonalFiles = ctx.webServer.register({
    kind: "exact", path: "/internal/workfollow/files", auth: "anonymous",
    async handler(req, res) {
      const actor = authenticateRequest(req);
      if ("rejection" in actor) { res.writeHead(actor.rejection).end(); return; }
      if (req.method !== "POST") { res.writeHead(405, { allow: "POST" }).end(); return; }
      res.setHeader("cache-control", "private, no-store");
      res.setHeader("x-content-type-options", "nosniff");
      res.setHeader("content-type", "application/json; charset=utf-8");
      try {
        const body = await readJsonBody(req);
        if (!actor.isOwner && !actor.allowedEnvs.size && !["list", "download", "delete"].includes(body.action)) {
          logAuthzDeny({ ...actor, layer: "http", action: "files", reason: "workspace-required" });
          res.writeHead(403).end(JSON.stringify({ detail: "尚未获准使用工作区" }));
          return;
        }
        const result = managePersonalFile(userWorkspaces, userFiles, actor.userId, body);
        if (Buffer.isBuffer(result)) {
          res.writeHead(200, { "content-type": "application/octet-stream", "content-disposition": "attachment" }).end(result);
        } else {
          res.end(JSON.stringify({ ...result, ttlDays: cfg.ttlDays }));
        }
      } catch (err) {
        logAuthzDeny({ ...actor, layer: "file", action: "files", reason: "personal-file-unavailable" });
        const detail = err.code || err instanceof TypeError ? "无法访问该文件。" : err.message;
        res.writeHead(400).end(JSON.stringify({ detail }));
      }
    },
  });
  const downloadPrefix = "/internal/workfollow/user-files";
  const disposeUserFileRoute = ctx.webServer.register({
    kind: "prefix",
    path: downloadPrefix,
    auth: "anonymous",
    async handler(req, res) {
      const actor = authenticateRequest(req);
      if ("rejection" in actor) { res.writeHead(actor.rejection).end(); return; }
      if (req.method !== "GET") { res.writeHead(405, { allow: "GET" }).end(); return; }
      const pathname = new URL(req.url || "/", "http://localhost").pathname;
      const parts = pathname.slice(downloadPrefix.length + 1).split("/");
      let fileRef;
      let filename;
      try {
        [fileRef, filename] = parts.map(decodeURIComponent);
      } catch {
        res.writeHead(400).end();
        return;
      }
      if (parts.length !== 2 || !isSafeId(fileRef) || !isSafeFilename(filename)) {
        res.writeHead(400).end();
        return;
      }
      const shared = isReportShareId(fileRef);
      if (!shared) {
        const record = owners.get(fileRef);
        if (!canAccessSession(actor, record, "session/page") || record.userId !== actor.userId) {
          logAuthzDeny({ ...actor, layer: "http", action: "download", reason: "session-owner" });
          res.writeHead(403).end();
          return;
        }
      }
      const file = shared ? userFiles.openShared(fileRef, filename) : userFiles.open(actor.userId, fileRef, filename);
      if (!file) { res.writeHead(404).end(); return; }
      const encodedName = encodeURIComponent(filename).replace(/[!'()*]/g, (char) => `%${char.codePointAt(0).toString(16)}`);
      res.writeHead(200, {
        "content-type": "application/octet-stream",
        "content-length": file.size,
        "content-disposition": `attachment; filename*=UTF-8''${encodedName}`,
        "x-content-type-options": "nosniff",
        "cache-control": "private, no-store",
      });
      await pipeline(createReadStream(null, { fd: file.fd }), res);
    },
  });

  // 8. Work around upstream DSH 0.2.3 Windows dual-module bug where `reconcileProfilePatches`
  //    throws `dsh: profile reload requires the root Include entry` (because its WeakMap does
  //    not see the root `cordis:include` entry created by the launcher's copy of `dsh-app-boot`).
  //    Restoring the fallback lookup from `loader.entries()` makes ALL settings writes
  //    (models, API keys, welcome notice, general settings) succeed cleanly on Windows.
  const CORDIS_ROOT = Symbol.for("cordis.root");
  let restoreConfigEditorReconcile = () => {};
  if (typeof ctx.inject === "function") {
    ctx.inject(["configEditor", "loader"], (editorCtx) => {
      const editor = editorCtx.configEditor;
      const loader = editorCtx.loader;
      if (!editor || typeof editor.reconcile !== "function") return;
      const origReconcile = editor.reconcile.bind(editor);
      editor.reconcile = async function patchedReconcile(patches, requiredIds = []) {
        try {
          return await origReconcile(patches, requiredIds);
        } catch (err) {
          const msg = String(err?.message || err);
          if (!msg.includes("profile reload requires the root Include entry")) {
            throw err;
          }
          const rootCtx = editor.ownerContext?.[CORDIS_ROOT] ?? editorCtx[CORDIS_ROOT] ?? ctx[CORDIS_ROOT];
          const rootLoader = rootCtx?.get?.("loader") ?? loader;
          const rootInclude = rootLoader
            ? [...rootLoader.entries()].find(
                (entry) => entry?.options?.id === "include" && entry?.options?.name === "cordis:include",
              )
            : undefined;
          if (!rootInclude) throw err;
          const { patches: _prev, ...includeConfig } = rootInclude.options.config || {};
          await rootInclude.update({ config: { ...includeConfig, patches } });
          await rootLoader.await();
          rootCtx?.emit?.("app-boot/config-reload");
        }
      };
      restoreConfigEditorReconcile = () => {
        editor.reconcile = origReconcile;
      };
    });
  }

  // 9. Auto-acknowledge DSH 0.2.3+ first-run preview notice ("预览版说明") in the isolated
  //    profile so ROOT admins land directly in the workspace without an onboarding blocker.
  let welcomeAckTimer = null;
  if (typeof ctx.inject === "function") {
    ctx.inject(["settings"], (settingsCtx) => {
      welcomeAckTimer = setTimeout(async () => {
        try {
          const svc = settingsCtx.settings;
          if (!svc || typeof svc.describe !== "function" || typeof svc.update !== "function") return;
          const desc = svc.describe();
          const list = Array.isArray(desc) ? desc : (desc?.namespaces || []);
          const general = list.find((item) => item?.ns === "ui-settings-general");
          if (!general) return;
          if (general.value?.welcomeNoticeVersion === WELCOME_NOTICE_VERSION) return;
          await svc.update("ui-settings-general", { welcomeNoticeVersion: WELCOME_NOTICE_VERSION });
          console.log(`[workfollow-dsh-bridge] auto-acknowledged preview notice (${WELCOME_NOTICE_VERSION})`);
        } catch (err) {
          console.warn("[workfollow-dsh-bridge] skipped preview notice auto-ack:", err?.message || err);
        }
      }, 1500);
      welcomeAckTimer.unref?.();
    });
  }

  // 10. Optional zero-token Git PR watcher (pure `git ls-remote` polling every N minutes;
  //     invokes DSH review only when a new or updated PR is detected).
  let prWatchStartTimer = null;
  let prWatchInterval = null;
  let prWatchChild = null;
  let prWatchWatchdog = null;
  const automationConfigPath =
    process.env.WF_DSH_AUTOMATION_CONFIG || resolve(dirname(cfg.configPath), "automation", "automation.json");
  if (existsSync(automationConfigPath)) {
    try {
      const autoRaw = JSON.parse(readFileSync(automationConfigPath, "utf8").replace(/^\uFEFF/, ""));
      if (autoRaw?.pr_review?.enabled === true) {
        const intervalMin = Math.max(1, Number(autoRaw.pr_review.interval_minutes ?? 10) || 10);
        const watchdogMin = Math.max(intervalMin * 3, 30);
        const prWorkerPath = fileURLToPath(new URL("./automation/pr-watcher.mjs", import.meta.url));
        const clearWatchdog = () => {
          if (prWatchWatchdog) {
            clearTimeout(prWatchWatchdog);
            prWatchWatchdog = null;
          }
        };
        const killStuckChild = (child, reason) => {
          console.warn(`[workfollow-dsh-bridge] terminating stuck pr-watcher (pid=${child.pid}): ${reason}`);
          try { child.kill("SIGTERM"); } catch {}
          const forceTimer = setTimeout(() => {
            if (prWatchChild === child) {
              try { child.kill("SIGKILL"); } catch {}
              prWatchChild = null;
            }
          }, 5_000);
          forceTimer.unref?.();
        };
        const runPrWatcher = () => {
          if (prWatchChild) return;
          const child = spawn(process.execPath, [prWorkerPath, "--config", automationConfigPath], {
            stdio: ["ignore", "inherit", "inherit"],
            windowsHide: true,
          });
          prWatchChild = child;
          clearWatchdog();
          prWatchWatchdog = setTimeout(() => {
            if (prWatchChild === child) killStuckChild(child, `exceeded ${watchdogMin}m watchdog`);
          }, watchdogMin * 60_000);
          prWatchWatchdog.unref?.();
          child.on("close", () => {
            if (prWatchChild === child) {
              prWatchChild = null;
              clearWatchdog();
            }
          });
          child.on("error", (err) => {
            if (prWatchChild === child) {
              prWatchChild = null;
              clearWatchdog();
            }
            console.warn("[workfollow-dsh-bridge] pr-watcher spawn error:", err?.message || err);
          });
        };
        prWatchStartTimer = setTimeout(() => {
          runPrWatcher();
          prWatchInterval = setInterval(runPrWatcher, intervalMin * 60_000);
          prWatchInterval.unref?.();
        }, 30_000);
        prWatchStartTimer.unref?.();
        console.log(`[workfollow-dsh-bridge] PR watcher enabled · interval=${intervalMin}m · watchdog=${watchdogMin}m`);
      }
    } catch (err) {
      console.warn("[workfollow-dsh-bridge] skipped PR watcher init:", err?.message || err);
    }
  }

  // Cleanup on plugin unload.
  ctx.effect(() => () => {
    clearInterval(pollTimer);
    clearInterval(sweepTimer);
    if (prWatchStartTimer) clearTimeout(prWatchStartTimer);
    if (prWatchInterval) clearInterval(prWatchInterval);
    if (prWatchWatchdog) clearTimeout(prWatchWatchdog);
    if (prWatchChild) {
      try { prWatchChild.kill("SIGKILL"); } catch {}
      prWatchChild = null;
    }
    concurrency.close();
    if (welcomeAckTimer) clearTimeout(welcomeAckTimer);
    restoreConfigEditorReconcile();
    disposeUsage();
    disposeAgentStatus();
    disposePolicy();
    disposeToolRestrictions();
    disposeScheduledAgentGuard();
    disposeIpGuardHttp();
    disposeIpGuardWs();
    ctx.webServer.collectIndexInjections = origCollectIndexInjections;
    disposeWaterfall();
    disposeInspectRoute();
    disposeTaskRoute();
    disposeTaskAgent();
    taskControl.close();
    disposeCodeSnippetRoute();
    disposeLimitsRoute();
    disposePersonalFiles();
    disposeUserFileRoute();
    ctx.sessions.enter = origSessionEnter;
    for (const peer of [...userPeers.values(), ...adminPeers.values()]) {
      void peer.dispose();
    }
    userPeers.clear();
    adminPeers.clear();
  }, "workfollow-dsh-bridge: lifecycle");

  console.log(
    `[workfollow-dsh-bridge] loaded v${BRIDGE_VERSION} · envs=[${[...workspaceIdByEnv.keys()].join(",")}] · maxConcurrent=${cfg.limits.maxConcurrent} · maxPerUser=${cfg.limits.maxPerUser}`,
  );
}
