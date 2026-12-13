import { AsyncLocalStorage } from "node:async_hooks";
import { timingSafeEqual } from "node:crypto";
import { createReadStream, existsSync, mkdirSync, readFileSync, realpathSync, renameSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { pipeline } from "node:stream/promises";
import {
  createFileFence, createUserFiles, createUserWorkspaces, isReportShareId, isSafeFilename, isSafeId,
  registerUserFileTool, registerUserWorkspaceTools, managePersonalFile,
} from "./workfollow-user-files.mjs";
import { canAccessSession, protectGateway, protectSearchProcess, ROOT_ACTIONS, SCHEDULE_HISTORY_ACTIONS, SCHEDULE_USER } from "./workfollow-dsh-privacy.mjs";
import { connectScheduleHistory, registerScheduleHistory } from "./workfollow-schedule-history.mjs";
import { createConcurrencyPools } from "./workfollow-concurrency.mjs";
import { createGitBranchService, GIT_QUERY_TOOLS, GIT_USE_BRANCH, registerGitBranchTools } from "./workfollow-git-branch.mjs";
import { registerTeamReportTool, TEAM_REPORT_TOOL } from "./workfollow-team-reports.mjs";
import { createDiagnosticsService, DIAGNOSTIC_TOOLS, registerDiagnosticsTools } from "./workfollow-diagnostics.mjs";

export const name = "workfollow-dsh-bridge";
export const inject = ["webServer", "connection", "remoteAccess", "workspaceRegistry", "sessions", "agents"];
const BRIDGE_VERSION = "0.1.16";

const WORKFOLLOW_PRINCIPAL_KIND = "workfollow-user";
const REMOTE_ACCESS_SNAPSHOT_KEY = "__DSH_REMOTE_ACCESS__";
const WELCOME_NOTICE_VERSION = "2026-09-28.1";
const STANDARD_PRESET = "standard";
const PATROL_PRESET = "workfollow-code-review";
const ADMIN_PERMISSION_PRESET = "danger-full-access";
const PATROL_TOOLS = ["wf_sync_and_diff", "wf_publish_patrol_report"];
const PATROL_ALLOWED_TOOLS = new Set(["read", "skill", ...PATROL_TOOLS, ...GIT_QUERY_TOOLS]);
const CHAT_READ_TOOLS = new Set(["read", "glob", "grep", "skill", "todo_write", "ask_user_question", ...GIT_QUERY_TOOLS]);
const CHAT_TOOLS = new Set([...CHAT_READ_TOOLS, TEAM_REPORT_TOOL, GIT_USE_BRANCH, "wf_write_file", "wf_edit_file", "wf_save_user_file"]);
const MEMBER_TOOL_SETS = [0, 1, 2, 3].map(mask => new Set([
  ...CHAT_TOOLS, ...DIAGNOSTIC_TOOLS.filter(name => mask & (name.endsWith("_db") ? 2 : 1)),
]));
const ADMIN_CHAT_TOOLS = new Set([
  ...CHAT_TOOLS, ...DIAGNOSTIC_TOOLS, "write", "edit", "apply_patch", "bash", "pwsh", "job_list", "job_output", "job_kill",
  "schedule_create", "schedule_list", "schedule_view", "schedule_edit",
]);

const GLOBAL_USER_ACTIONS = Object.freeze([
  "workspace/follow",
  "session/list",
  "session/search",
  "session/create",
  "session/canOpenWorkspacePath",
  "session/modelCatalog",
  "session/projections",
  "session/control",
  "sessionStatus/follow",
  "skills/list",
  "commands/list",
  "agentPresets/list",
  "agentPresets/read",
  "llm/listProviders",
  "llm/listConfigurableProviders",
  "llm/discoverModels",
  "pluginEvents/follow",
  "productAnalytics/enabled",
  "productAnalytics/report",
  "productAnalytics/watchPolicy",
  "fileUploads/upload",
  "session/initializeDefaultModel",
  "remoteAccess/follow",
]);

const WORKSPACE_USER_ACTIONS = Object.freeze([
  "workspace/follow",
  "session/create",
  "workspace/insertSessionBefore",
]);

const WORKSPACE_ADMIN_ACTIONS = Object.freeze([
  ...WORKSPACE_USER_ACTIONS,
  "workspace/rename",
  "workspace/delete",
  "workspace/insertBefore",
]);

const SESSION_USER_ACTIONS = Object.freeze([
  "session/create",
  "session/inspect",
  "session/state",
  "session/list",
  "session/search",
  "session/rename",
  "session/fork",
  "session/prompt",
  "session/attachment",
  "fileUploads/upload",
  "session/updateQueue",
  "session/cancel",
  "session/page",
  "session/events",
  "session/observeEvent",
  "session/observeProjections",
  "session/observeState",
  "session/wait",
  "session/follow",
  "session/projections",
  "session/control",
  // The event stream uses a scoped peer even for ROOT. DSH checks these
  // notifications against the target session separately from RPC access.
  "event:api-session/added",
  "event:api-session/removed",
  "event:api-session/activity",
  "event:api-session/status",
  "event:api-session/error",
  "sessionStatus/follow",
  "sessionStatus/mark",
  "session/selectModel",
  "toolResults/watch",
  "job/list",
  "job/follow",
  "goals/get",
  "goals/create",
  "goals/edit",
  "goals/clear",
  "goals/complete",
  "goals/pause",
  "goals/resume",
  "subagents/interruptByUser",
  "subagents/prompt",
  "subagents/selectModelByUser",
  "skills/list",
  "commands/list",
  "commands/execute",
  "workspace/follow",
  "workspace/archiveSession",
  "workspace/unarchiveSession",
  "workspace/pinSession",
  "workspace/unpinSession",
  "workspace/insertSessionBefore",
  "workspaceFiles/list",
  "workspaceFiles/read",
  "workspaceFiles/readBytes",
  "workspaceFiles/stat",
  "workspaceFiles/changes",
  "workspaceFiles/search",
  "userQuestions/answer",
  "userQuestions/attachWait",
  "messageFeedback/list",
  "messageFeedback/put",
  "messageFeedback/delete",
  "sessionFeedback/record",
]);

const SESSION_ADMIN_ACTIONS = Object.freeze([
  ...SESSION_USER_ACTIONS,
  "permissionPresets/set",
  "agentPresets/select",
  "job/kill",
]);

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
    queueWaitTimeoutMs: Math.max(5000, Number(raw.limits?.queue_wait_timeout_ms ?? 120000)),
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

  return {
    configPath: resolve(configPath),
    internalToken,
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
  const owners = readOwnersFile(cfg.ownersFile);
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
  const userFiles = createUserFiles(cfg.home, { ttlDays: cfg.ttlDays });
  const userWorkspaces = createUserWorkspaces(cfg.home, { quotaBytes: cfg.quotaBytes });
  const diagnostics = createDiagnosticsService({
    configPath: cfg.configPath,
    skillDirs: cfg.skillDirs,
    diagnostics: cfg.diagnostics,
  });
  const fileFence = createFileFence(cfg);
  let privacyReady = false;
  const envByWorkspaceId = new Map(); // workspaceId -> envCode
  const workspaceIdByEnv = new Map(); // envCode -> workspaceId
  const envByNormalizedPath = new Map(); // normalizedPath -> envCode

  // 1. Register configured environments in workspaceRegistry.
  for (const env of Object.values(cfg.environments)) {
    envByNormalizedPath.set(env.normalizedPath, env.code);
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
    if (req?.socket?.remoteAddress && !isIpAllowed(req)) {
      return { rejection: 403 };
    }
    const token = headerValue(req?.headers, "x-wf-internal-token");
    if (!safeEqual(token, cfg.internalToken)) {
      return { rejection: 401 };
    }
    const userId = headerValue(req?.headers, "x-wf-user-id")?.trim();
    if (!isSafeId(userId) || userId === SCHEDULE_USER) {
      return { rejection: 401 };
    }
    const role = (headerValue(req?.headers, "x-wf-user-role") || "USER").trim().toUpperCase();
    const codeReview = role === "USER" && headerValue(req?.headers, "x-wf-automation") === "code-review";
    const rawEnvs = headerValue(req?.headers, "x-wf-allowed-envs") || "";
    const isOwner = role === "ROOT" && cfg.rootAsOwner;
    const allowedEnvs = new Set(isOwner ? Object.keys(cfg.environments) :
      rawEnvs
        .split(",")
        .map((s) => s.trim())
        .filter((code) => code && Object.hasOwn(cfg.environments, code)),
    );

    const principal = { kind: WORKFOLLOW_PRINCIPAL_KIND, id: userId };
    const prev = actors.get(userId);
    const scopedEnvs = (header) => new Set((headerValue(req.headers, header) || "").split(",")
      .map(code => code.trim()).filter(code => allowedEnvs.has(code)));
    const logEnvs = scopedEnvs("x-wf-log-envs");
    const dbEnvs = scopedEnvs("x-wf-database-envs");
    const actor = { userId, role, allowedEnvs, logEnvs, dbEnvs, codeReview, principal, isOwner };
    actors.set(userId, actor);
    if (!prev || prev.isOwner !== isOwner || !sameStringSet(prev.allowedEnvs, allowedEnvs) ||
        !sameStringSet(prev.logEnvs, logEnvs) || !sameStringSet(prev.dbEnvs, dbEnvs)) {
      if (prev) ctx.remoteAccess.invalidate(principal);
      for (const agent of ctx.agents.list()) {
        if (owners.get(String(agent.session.id))?.userId === userId) syncAgentAccess(agent);
      }
    }
    return actor;
  }

  // 2. Register official RemoteAccess policy for WorkFollow users.
  const globalRole = Object.freeze({ actions: GLOBAL_USER_ACTIONS });
  const globalAdminRole = Object.freeze({
    actions: [
      ...GLOBAL_USER_ACTIONS, ...ROOT_ACTIONS,
      "permissionPresets/catalog", "event:permission-presets/catalog-changed",
    ],
  });
  const workspaceRole = Object.freeze({ actions: WORKSPACE_USER_ACTIONS });
  const workspaceAdminRole = Object.freeze({ actions: WORKSPACE_ADMIN_ACTIONS });
  const sessionRole = Object.freeze({ actions: SESSION_USER_ACTIONS });
  const sessionAdminRole = Object.freeze({ actions: SESSION_ADMIN_ACTIONS });
  const scheduleHistoryRole = Object.freeze({ actions: SCHEDULE_HISTORY_ACTIONS });

  const disposePolicy = ctx.remoteAccess.registerPolicy(WORKFOLLOW_PRINCIPAL_KIND, {
    bindings(principal) {
      const actor = actors.get(principal.id);
      if (!actor) return [];
      const { userId, allowedEnvs, isOwner } = actor;
      function condition({ action, resource, args }) {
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
          role: record.isScheduled ? scheduleHistoryRole : (isOwner ? sessionAdminRole : sessionRole),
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

  function allowedTools(agent) {
    if (agent && agentPreset(agent) === PATROL_PRESET) return PATROL_ALLOWED_TOOLS;
    const record = owners.get(String(agent?.session.id));
    if (!record || record.isScheduled) return CHAT_READ_TOOLS;
    const actor = actors.get(record.userId);
    if (actor?.isOwner) return ADMIN_CHAT_TOOLS;
    if (!actor?.allowedEnvs.has(record.envCode)) return CHAT_READ_TOOLS;
    const mask = (actor.logEnvs.has(record.envCode) ? 1 : 0) | (actor.dbEnvs.has(record.envCode) ? 2 : 0);
    return MEMBER_TOOL_SETS[mask];
  }

  function syncAgentAccess(agent) {
    const tools = agent.ctx?.tools;
    if (!tools) return;
    const allowed = allowedTools(agent);
    const previous = toolRestrictions.get(agent);
    if (previous?.allowed !== allowed) {
      previous?.dispose();
      const offered = previous?.offered ?? tools.getAll(agent).map(({ name }) => name);
      const dispose = tools.restrict({ allow: offered.filter((name) => allowed.has(name)) });
      toolRestrictions.set(agent, { allowed, offered, dispose });
    }

    const sessionId = String(agent.session.id);
    const owner = owners.get(sessionId);
    const admin = allowed === ADMIN_CHAT_TOOLS;
    if (!owner || owner.isScheduled || Boolean(owner.adminPermissionInitialized) === admin) return;
    const permissions = agent.ctx?.get("permissionPresets") ?? ctx.get("permissionPresets");
    if (!permissions) return;
    if (admin) {
      if (permissions.current(agent.session) === "read-only") permissions.set(agent.session, ADMIN_PERMISSION_PRESET);
    } else {
      permissions.set(agent.session, "read-only");
    }
    const updated = { ...owner, adminPermissionInitialized: admin };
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
  const disposeToolRestrictions = ctx.on("agent/created", ({ agent }) => {
    syncAgentAccess(agent);
  }, { global: true });
  ctx.inject(["tools"], (toolCtx) => {
    toolCtx.effect(() => registerTeamReportTool(toolCtx, cfg, (sessionId) => {
      const owner = owners.get(sessionId);
      const actor = actors.get(owner?.userId);
      if (!owner?.isScheduled && !actor?.codeReview && canAccessSession(actor, owner, "session/prompt")) return owner.userId;
    }));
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
      if (!root || owner.isScheduled || !canAccessSession(actor, owner, "session/prompt")) return;
      if (!allowedTools(exec.agent).has(name)) return;
      if (!actor.isOwner && name.endsWith("_db")) {
        const allowed = cfg.diagnostics.database_environments_by_env?.[owner.envCode] ?? [owner.envCode];
        if (!Array.isArray(allowed) || !allowed.some(code => String(code).toLowerCase() === args.environment?.toLowerCase())) {
          throw new Error("数据库环境未授权，请联系管理员核对当前工作区的数据库映射。");
        }
      }
      return { sessionId, envCode: owner.envCode, root };
    }));
    toolCtx.effect(() => toolCtx.tools.guard(({ name, agent, arguments: args }) => {
      const sessionId = String(agent?.session.id);
      const owner = owners.get(sessionId);
      const allowed = allowedTools(agent);
      if (owner && !owner.isScheduled && !canAccessSession(actors.get(owner.userId), owner, "session/prompt")) {
        return "当前工作区权限已变更。";
      }
      if (!owner || !allowed.has(name)) return "该会话不能执行此工具。";
      const path = name === "read" ? args?.file_path : args?.path ?? ".";
      if (["read", "glob", "grep"].includes(name)) {
        const target = fileFence.readTarget(owner, path);
        if (!target) return allowed === ADMIN_CHAT_TOOLS ? undefined : "只能读取当前环境、允许的技能目录和本人的文件。";
        const workspace = cfg.environments[owner.envCode]?.path;
        if (workspace && normalizePath(workspace) === normalizePath(target.root)) {
          return gitBranches.blockedWorkingTree(sessionId, target.root, target.path);
        }
      }
    }));
  });
  ctx.inject(["subprocess"], (scope) => {
    scope.effect(() => protectSearchProcess(scope.subprocess, fileFence.searchExclusions));
  });

  ctx.inject(["skills"], (scope) => {
    const service = scope.skills;
    const { snapshot, get } = service;
    const skillAllowed = (skill, options) => {
      const owner = owners.get(String(options?.scope?.session?.id));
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

    function scheduleTarget(target, actor) {
      if (target?.kind === "session") {
        if (canAccessSession(actor, owners.get(target.sessionId), "session/inspect")) return target;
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
      return create.call(this, { ...request, target: scheduleTarget(request.target, actor) }, sessionId, ...args);
    };
    service.edit = function (request, sessionId, ...args) {
      const actor = scheduleAdmin(sessionId);
      if (request.patch?.target) {
        request = { ...request, patch: { ...request.patch, target: scheduleTarget(request.patch.target, actor) } };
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

  function readAttachment(userId, attachmentId) {
    const allowed = attachmentOwners.get(attachmentId);
    return Array.isArray(allowed) && allowed.includes(userId);
  }

  function recordAttachment(userId, attachmentId) {
    if (typeof attachmentId !== "string" || readAttachment(userId, attachmentId)) return;
    const previous = attachmentOwners.get(attachmentId);
    attachmentOwners.set(attachmentId, [...(Array.isArray(previous) ? previous : []), userId]);
    try {
      writeOwnersFile(cfg.attachmentsFile, attachmentOwners);
    } catch (error) {
      if (previous === undefined) attachmentOwners.delete(attachmentId);
      else attachmentOwners.set(attachmentId, previous);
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
        recordAttachment(actor.userId, staged.attachment.attachmentId);
      }
      return receipt;
    };
    attachments.admitPromptContent = async function (input, ...args) {
      const output = await admitPromptContent.call(this, input, ...args);
      const actor = requestContext.getStore();
      if (actor?.action === "session/prompt") {
        // Staged receipts are Session-bound by DSH and were registered during
        // upload. For inline images, register only references minted from bytes.
        const containsInlineImage = input.some((part) => part.type === "image" && typeof part.data === "string");
        if (containsInlineImage) {
          const staged = new Set(input.flatMap((part) => part.attachment ? [part.attachment.attachmentId] : []));
          for (const part of output) {
            if (part.type === "image" && !staged.has(part.attachment.attachmentId)) {
              recordAttachment(actor.userId, part.attachment.attachmentId);
            }
          }
        }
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
      id === "ui-schedule" ||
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
  });
  const disposeAgentStatus = ctx.on("agent/status", ({ agent, status }) => {
    if (!agent.session.header?.parentSession) concurrency.agentStatus(String(agent.session.id), status);
  }, { global: true });
  const pollTimer = setInterval(concurrency.wakeWaiters, 300);
  pollTimer.unref?.();

  ctx.inject(["typertGateway"], (scope) => {
    const restore = protectGateway(scope.typertGateway, {
      actorForPeer(peer) {
        const identity = peerIdentities.get(peer);
        const actor = actors.get(identity?.userId);
        if (actor && identity.asOwner && !actor.isOwner) return { ...actor, isOwner: false };
        return actor;
      },
      scopedPeer: getOrCreatePeer,
      requestContext,
      owners,
      readAttachment,
      fileFence,
      acquire: concurrency.acquire,
      onWorkspaceChanged: (actor) => {
        if (actor?.principal) ctx.remoteAccess.invalidate(actor.principal);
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
    if (url.pathname === "/api/file") {
      const record = owners.get(url.searchParams.get("sessionId"));
      const permitted = canAccessSession(actor, record, "session/attachment");
      if (!permitted || !fileFence.resolveRead(record, url.searchParams.get("path"))) {
        res.writeHead(403, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" });
        res.end(JSON.stringify({ ok: false, error: { code: "remote-access/denied", message: "无法访问该文件。" } }));
        return;
      }
    }
    await requestContext.run(actor, () => next());
  }, { global: true });

  // DSH's selectModel RPC also saves the shared default. Scheduled reviews
  // can choose a model for their own Session without changing that default.
  ctx.inject(["agentDefaultModel"], (modelCtx) => {
    const service = modelCtx.agentDefaultModel;
    const saveSelection = service.saveSelection;
    service.saveSelection = function (selection, ...args) {
      if (requestContext.getStore()?.codeReview) return Promise.resolve();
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
          !Number.isInteger(nextTimeoutSec) || nextTimeoutSec < 5 || nextTimeoutSec > 600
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
        const result = managePersonalFile(userWorkspaces, userFiles, actor.userId, body);
        if (Buffer.isBuffer(result)) {
          res.writeHead(200, { "content-type": "application/octet-stream", "content-disposition": "attachment" }).end(result);
        } else {
          res.end(JSON.stringify({ ...result, ttlDays: cfg.ttlDays }));
        }
      } catch (err) {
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

  // Cleanup on plugin unload.
  ctx.effect(() => () => {
    clearInterval(pollTimer);
    clearInterval(sweepTimer);
    concurrency.close();
    if (welcomeAckTimer) clearTimeout(welcomeAckTimer);
    restoreConfigEditorReconcile();
    disposeAgentStatus();
    disposePolicy();
    disposeToolRestrictions();
    disposeScheduledAgentGuard();
    disposeIpGuardHttp();
    disposeIpGuardWs();
    ctx.webServer.collectIndexInjections = origCollectIndexInjections;
    disposeWaterfall();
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
