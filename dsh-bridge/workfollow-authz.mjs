import { kbEvalTools } from './workfollow-kb-eval.mjs'
import { auditTools } from "./workfollow-usage-audit.mjs";
import { GIT_QUERY_TOOLS, GIT_USE_BRANCH } from "./workfollow-git-branch.mjs";
import { TEAM_REPORT_TOOL } from "./workfollow-team-reports.mjs";
import { DIAGNOSTIC_DB_TOOLS, DIAGNOSTIC_TOOLS } from "./workfollow-diagnostics.mjs";
import { NOTE_QUERY_TOOLS, kbSyncTools } from "./workfollow-notes-tools.mjs";

export const PATROL_ALLOWED_TOOLS = new Set([
  "read", "skill", "todo_write", "wf_sync_and_diff", "wf_publish_patrol_report", ...auditTools, ...kbEvalTools, ...kbSyncTools, ...GIT_QUERY_TOOLS, ...DIAGNOSTIC_DB_TOOLS,
]);
export const MEMBER_CHAT_TOOLS = new Set([
  "read", "glob", "grep", "skill", "todo_write", "ask_user_question", "present",
  ...GIT_QUERY_TOOLS, GIT_USE_BRANCH, ...DIAGNOSTIC_TOOLS, ...NOTE_QUERY_TOOLS,
  "wf_write_file", "wf_edit_file", "wf_save_user_file", TEAM_REPORT_TOOL, "wf_record_review",
]);
export const TEAM_TOOLS = new Set([
  "team_task_create", "team_task_list", "team_task_get", "team_task_update",
  "subagent", "list_agents", "wait_agent", "send_message", "interrupt_agent", "list_subagent_models",
]);
export const MEMBER_TEAM_TOOLS = new Set([...MEMBER_CHAT_TOOLS, ...TEAM_TOOLS]);
export const ADMIN_CHAT_TOOLS = new Set([
  ...MEMBER_CHAT_TOOLS, "write", "edit", "apply_patch", "str_replace_editor", "read_image",
  "document_convert", "document_recalculate", "document_render",
  "bash", "pwsh",
  "job_list", "job_output", "job_kill", "schedule_create", "schedule_list", "schedule_view", "schedule_edit",
]);
// System admins get full host file read/write/shell tools, while cross-user session
// inspection tools remain blocked to preserve multi-admin conversation privacy.
export const ADMIN_BLOCKED_SESSION_TOOLS = new Set([
  "session_search", "session_trace", "session_event_read", "session_event_search",
  "session_event_trace", "session_send_message",
]);
export function isAdminToolAllowed(name) {
  return typeof name === "string" && !auditTools.has(name) && !kbEvalTools.has(name) && !kbSyncTools.has(name) && !ADMIN_BLOCKED_SESSION_TOOLS.has(name);
}

export const GLOBAL_USER_ACTIONS = Object.freeze([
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
  "pluginEvents/follow",
  "productAnalytics/enabled",
  "productAnalytics/report",
  "productAnalytics/watchPolicy",
  "fileUploads/upload",
  "remoteAccess/follow",
]);

export const WORKSPACE_USER_ACTIONS = Object.freeze([
  "workspace/follow",
  "session/create",
  "workspace/insertSessionBefore",
]);

export const WORKSPACE_ADMIN_ACTIONS = Object.freeze([
  ...WORKSPACE_USER_ACTIONS,
  "workspace/rename",
  "workspace/delete",
  "workspace/insertBefore",
]);

export const SESSION_USER_ACTIONS = Object.freeze([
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

export const SESSION_ADMIN_ACTIONS = Object.freeze([
  ...SESSION_USER_ACTIONS,
  "agentTeams/setEnabled",
  "permissionPresets/set",
  "agentPresets/select",
  "job/kill",
]);

export const PRIVACY_SCOPED_NAMESPACES = new Set([
  "session", "sessionStatus", "workspaceFiles", "commands", "fileUploads", "userQuestions",
  "toolResults", "job", "goals", "subagents", "messageFeedback", "sessionFeedback",
  "actionCards", "agentTeams", "fileReferences", "sessionReferenceResolver", "terminal",
  "dynamicCordisRunner", "forgePanel", "officePreview",
]);
export const PRIVACY_SCOPED_ACTIONS = new Set([
  "workspace/follow", "workspace/archiveSession", "workspace/unarchiveSession",
  "workspace/pinSession", "workspace/unpinSession", "workspace/insertSessionBefore",
  "permissionPresets/set", "agentPresets/select", "remoteAccess/follow", "skills/list",
  "officeKit/render", "pluginRecommendations/describe",
  "cotTranslation/translate", "readAloud/plan", "readAloud/synthesize",
  "liveshareShares/create", "liveshareShares/testPublish", "schedule/create", "schedule/edit",
]);

export function isPrivacyScoped(namespace, method) {
  if (namespace === "officePreview" && method === "availability") return false;
  return PRIVACY_SCOPED_NAMESPACES.has(namespace) || PRIVACY_SCOPED_ACTIONS.has(namespace + "/" + method);
}

// Also fail closed for new plugins whose wire schema refers to private resources.
export function referencesPrivateResource(definition) {
  return /"(?:sessionId|agentId|workspaceFileScopeId|attachmentId|targetSessionId)"/u.test(
    JSON.stringify([definition.parameters, definition.scope]),
  );
}

const memberActions = new Set([...GLOBAL_USER_ACTIONS, ...WORKSPACE_USER_ACTIONS, ...SESSION_USER_ACTIONS]);
export function classifyRpc(definition) {
  const { namespace, method } = definition;
  if (isPrivacyScoped(namespace, method) || referencesPrivateResource(definition)) return "private";
  return memberActions.has(namespace + "/" + method) ? "member" : "system";
}

const fallback = [
  "settings/openSettingsDocument", "workspace/create", "directoryPicker/pick",
  "web/listProviders", "mcpManager/watch", "connectors/watchServers", "permissionPresets/catalog",
];

export function adminPolicy(definitions = []) {
  const scoped = new Set();
  const actions = new Set([...GLOBAL_USER_ACTIONS, "event:permission-presets/catalog-changed",
    // These have separate target ownership checks in the schedule service.
    "session/initializeDefaultModel", "schedule/create", "schedule/edit", ...(!definitions.length ? fallback : [])]);
  for (const definition of definitions) {
    const action = definition.namespace + "/" + definition.method;
    if (classifyRpc(definition) === "private") scoped.add(action);
    else actions.add(action);
  }
  return { scoped, actions: [...actions] };
}

export function logAuthzDeny({ layer, userId, role, action, target, reason }) {
  const token = value => String(value || "-").replace(/[^a-z0-9_./:$-]/giu, "_").slice(0, 80);
  // Never log a raw request, query, filename, disk path, prompt or credential.
  const category = /(?:^|[\\/])attachments[\\/]/iu.test(target ?? "") ? "attachments/..."
    : target ? "redacted" : "-";
  console.warn("[workfollow-dsh-bridge] [authz-deny] layer=" + token(layer) +
    " user=" + token(userId).slice(0, 8) + " role=" + token(role) + " action=" + token(action) +
    " target=" + category + " reason=" + token(reason));
}
