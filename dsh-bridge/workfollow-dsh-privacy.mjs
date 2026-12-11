import { basename, dirname, isAbsolute, resolve } from 'node:path';

export const ROOT_ACTIONS = Object.freeze([
  'settings/describe', 'settings/update', 'settings/replace', 'settings/mutate',
  'credentials/describe', 'credentials/set', 'credentials/unset',
  'schedule/deliveryLimits', 'schedule/create', 'schedule/list', 'schedule/catalog',
  'schedule/view', 'schedule/history', 'schedule/run', 'schedule/deleteInactive', 'schedule/edit',
]);

export const SCHEDULE_USER = '__schedule__';
export const SCHEDULE_HISTORY_ACTIONS = Object.freeze(['session/inspect', 'session/state', 'session/page', 'session/follow']);
const WORKSPACE_SESSION_SETS = new Map([
  ['workspace/archiveSession', 'archivedSessionIds'], ['workspace/unarchiveSession', 'archivedSessionIds'],
  ['workspace/pinSession', 'pinnedSessionIds'], ['workspace/unpinSession', 'pinnedSessionIds'],
]);

export function canAccessSession(actor, record, action) {
  if (!actor || !record) return false;
  if (record.isScheduled) return actor.isOwner && SCHEDULE_HISTORY_ACTIONS.includes(action);
  return record.userId === actor.userId && (actor.isOwner || actor.allowedEnvs.has(record.envCode));
}

function denied(action, reason) {
  // DSH's remoteErrorOf uses this structural marker across module copies.
  return Object.assign(new Error('当前账号无权执行此操作。'), {
    isDSHRemoteError: true, code: 'remote-access/denied', details: { action, reason },
  });
}

function failure({ code, message, details }) {
  return { ok: false, error: { code, message, details } };
}

// Alpha.3 dispatches HTTP and multiplexed WebSocket RPC through this Gateway.
// The real admin peer still owns the page and vetted management calls. All
// other work uses the scoped peer so DSH also filters list and stream results.
export function protectGateway(gateway, {
  actorForPeer, scopedPeer, requestContext, owners, readAttachment, fileFence, acquire,
}) {
  const { prepareInvocation, dispatchRpc, openWireStream, claimsEndpoint } = gateway;
  if ([prepareInvocation, dispatchRpc, openWireStream, claimsEndpoint].some((method) => typeof method !== 'function')) {
    throw new Error('WorkFollow 需要支持会话隔离的 DSH Gateway（0.2.3-alpha.3）。');
  }

  gateway.claimsEndpoint = function (endpoint) {
    return endpoint === 'session/inspect' || claimsEndpoint.call(this, endpoint);
  };

  gateway.prepareInvocation = async function (request, control) {
    const actor = actorForPeer(request.peer);
    if (!actor) return prepareInvocation.call(this, request, control);
    const action = `${request.namespace}/${request.method}`;
    if (actor.isOwner && ROOT_ACTIONS.includes(action)) return prepareInvocation.call(this, request, control);

    let args = request.args;
    let fileTarget;
    const beforeSessionId = args?.request?.beforeSessionId;
    if (action === 'workspace/insertSessionBefore' && beforeSessionId !== undefined &&
        !canAccessSession(actor, owners.get(beforeSessionId), action)) {
      throw denied(action, 'session-owner');
    }
    const addressedSession = args?.request?.address?.sessionId;
    if (addressedSession && owners.get(addressedSession)?.isScheduled && action === 'session/follow') {
      args = { ...args, request: { ...args.request, activate: false } };
    }
    if (action === 'session/attachment') {
      if (!readAttachment(actor.userId, args?.request?.attachment?.attachmentId)) {
        throw denied(action, 'attachment-owner');
      }
    }
    if (request.namespace === 'workspaceFiles') {
      const record = owners.get(args?.workspaceFileScopeId);
      if (!canAccessSession(actor, record, action)) throw denied(action, 'session-owner');
      if (action !== 'workspaceFiles/search') {
        const { path, options } = args;
        const baseFile = options?.baseFile;
        let base;
        if (baseFile !== undefined) {
          const allowedBase = fileFence.resolveRead(record, baseFile);
          if (!allowedBase || typeof path !== 'string' || isAbsolute(path)) throw denied(action, 'file-scope');
          base = dirname(allowedBase);
        }
        fileTarget = fileFence.readTarget(record, path, base);
        if (!fileTarget) throw denied(action, 'file-scope');
        args = { ...args, path: fileTarget.path };
        if (baseFile !== undefined) {
          const { baseFile: _, ...remaining } = options;
          args.options = remaining;
        }
      }
    }
    const prepared = await prepareInvocation.call(this, { ...request, args, peer: scopedPeer(actor) }, control);
    if (fileTarget && (action === 'workspaceFiles/list' || action === 'workspaceFiles/changes')) {
      prepared.args[0] = { ...prepared.args[0], workspaceRoot: fileTarget.root };
      if (action === 'workspaceFiles/list') {
        const { method } = prepared;
        const record = owners.get(args.workspaceFileScopeId);
        prepared.method = async function (...parameters) {
          const result = await method.apply(this, parameters);
          return { ...result, entries: result.entries.filter(({ name }) => fileFence.resolveRead(record, resolve(fileTarget.path, name))) };
        };
      }
    }
    return prepared;
  };

  gateway.dispatchRpc = async function (action, payload, signal, peer) {
    const actor = actorForPeer(peer);
    if (!actor) return failure(denied(action, 'workfollow-peer'));
    if (action === '$events/result') return failure(denied(action, 'host-events'));
    if (action === 'session/inspect') {
      const sessionId = payload?.args?.request?.sessionId;
      if (!canAccessSession(actor, owners.get(sessionId), action)) return failure(denied(action, 'session-owner'));
      // The passive inspect RPC is named state in Alpha.3.
      action = 'session/state';
      payload = { args: { request: { sessionId } } };
    }
    const sessionId = payload?.args?.request?.sessionId;
    const record = owners.get(sessionId);
    let release;
    if (action === 'session/prompt') {
      if (!canAccessSession(actor, record, action)) return failure(denied(action, 'session-owner'));
      const slot = await acquire(record, sessionId, signal, () => actorForPeer(peer)?.role === 'ROOT');
      if (!slot.ok) return failure(slot.error);
      release = slot.release;
    }
    let result;
    try {
      result = await requestContext.run({ ...actor, action }, () => dispatchRpc.call(this, action, payload, signal, peer));
      if (result.ok) {
        const visible = (id) => canAccessSession(actor, owners.get(id), 'session/list');
        const field = WORKSPACE_SESSION_SETS.get(action);
        if (field) return { ...result, value: { ...result.value, [field]: result.value[field].filter(visible) } };
        if (action === 'workspace/insertSessionBefore') {
          const { workspace } = result.value;
          return { ...result, value: { ...result.value, workspace: { ...workspace, sessionIds: workspace.sessionIds.filter(visible) } } };
        }
      }
      return result;
    } finally {
      release?.(result?.ok);
    }
  };

  gateway.openWireStream = function (action, payload, uplink, peer, ...rest) {
    const actor = actorForPeer(peer);
    if (!actor) throw denied(action, 'workfollow-peer');
    const eventPeer = action === '$events' ? scopedPeer(actor) : peer;
    return requestContext.run({ ...actor, action }, () => openWireStream.call(this, action, payload, uplink, eventPeer, ...rest));
  };

  return () => Object.assign(gateway, { prepareInvocation, dispatchRpc, openWireStream, claimsEndpoint });
}

export function protectSearchProcess(subprocess, searchExclusions) {
  const { spawn } = subprocess;
  subprocess.spawn = function (spec) {
    const [program, first] = spec.argv;
    if (!/^rg(?:\.exe)?$/iu.test(basename(program)) || first !== '--no-config') return spawn.call(this, spec);
    const index = spec.argv.indexOf('--');
    const flags = index < 0 ? spec.argv : spec.argv.slice(0, index);
    const target = index < 0 ? [] : spec.argv.slice(index);
    const argv = [...flags, '--no-follow', '--glob-case-insensitive', ...searchExclusions(resolve(spec.cwd)), ...target];
    return spawn.call(this, { ...spec, argv });
  };
  return () => { subprocess.spawn = spawn; };
}
