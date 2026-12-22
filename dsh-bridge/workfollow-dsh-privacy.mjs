import { basename, dirname, isAbsolute, resolve } from 'node:path';

import { isPrivacyScoped, logAuthzDeny } from './workfollow-authz.mjs';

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

function denied(actor, action, reason) {
  logAuthzDeny({ ...actor, layer: reason === 'file-scope' ? 'file' : 'rpc', action, reason });
  // DSH's remoteErrorOf uses this structural marker across module copies.
  const message = reason === 'teams-disabled' ? '管理员尚未向普通成员开放智能体团队协作。' : '当前账号无权执行此操作。';
  return Object.assign(new Error(message), {
    isDSHRemoteError: true, code: 'remote-access/denied', details: { action, reason },
  });
}

function failure({ code, message, details }) {
  return { ok: false, error: { code, message, details } };
}

function isPlainRecord(value) {
  if (typeof value !== 'object' || value === null || Array.isArray(value)) return false;
  const proto = Object.getPrototypeOf(value);
  return proto === Object.prototype || proto === null;
}

function exactKeys(value, expected) {
  const keys = Reflect.ownKeys(value);
  return keys.length === expected.length && expected.every((key) => Object.hasOwn(value, key));
}

function parseEventRejection(value) {
  if (!isPlainRecord(value) || typeof value.name !== 'string' || !value.name || typeof value.message !== 'string') {
    return undefined;
  }
  const keys = Reflect.ownKeys(value);
  if (keys.some((key) => typeof key !== 'string' || !['name', 'message', 'code', 'details'].includes(key))) {
    return undefined;
  }
  if (Object.hasOwn(value, 'code') && typeof value.code !== 'string') return undefined;
  return {
    name: value.name,
    message: value.message,
    ...(typeof value.code === 'string' ? { code: value.code } : {}),
    ...(Object.hasOwn(value, 'details') ? { details: value.details } : {}),
  };
}

function parseEventResultPayload(payload) {
  if (!isPlainRecord(payload) || !exactKeys(payload, ['args'])) return undefined;
  const args = payload.args;
  if (!isPlainRecord(args) || !exactKeys(args, ['clientId', 'eventId', 'outcome'])) return undefined;
  if (typeof args.clientId !== 'string' || !args.clientId || typeof args.eventId !== 'string' || !args.eventId) {
    return undefined;
  }
  const outcome = args.outcome;
  if (!isPlainRecord(outcome)) return undefined;
  if (outcome.kind === 'next' && exactKeys(outcome, ['kind'])) {
    return { clientId: args.clientId, eventId: args.eventId, outcome: { kind: 'next' } };
  }
  if (outcome.kind === 'result' && (exactKeys(outcome, ['kind']) || exactKeys(outcome, ['kind', 'value']))) {
    return {
      clientId: args.clientId,
      eventId: args.eventId,
      outcome: Object.hasOwn(outcome, 'value') ? { kind: 'result', value: outcome.value } : { kind: 'result' },
    };
  }
  if (outcome.kind === 'rejected' && exactKeys(outcome, ['kind', 'error'])) {
    const error = parseEventRejection(outcome.error);
    if (!error) return undefined;
    return { clientId: args.clientId, eventId: args.eventId, outcome: { kind: 'rejected', error } };
  }
  return undefined;
}

// Alpha.3 dispatches HTTP and multiplexed WebSocket RPC through this Gateway.
// The real admin peer still owns the page and vetted management calls. All
// other work uses the scoped peer so DSH also filters list and stream results.
export function protectGateway(gateway, {
  actorForPeer, scopedPeer, scopedAction, requestContext, owners, membersCanCollaborate, readAttachment, fileFence, branchBlocked, acquire, onWorkspaceChanged, onSessionCreated, beforePrompt, onFeedback,
}) {
  const { prepareInvocation, dispatchRpc, openWireStream, claimsEndpoint, startRemoteEvent } = gateway;
  if ([prepareInvocation, dispatchRpc, openWireStream, claimsEndpoint].some((method) => typeof method !== 'function')) {
    throw new Error('WorkFollow 需要支持会话隔离的 DSH Gateway（0.2.3-alpha.3）。');
  }

  function canAnswerWaterfall(actor, pending) {
    if (!actor || !pending?.frame) return false;
    const { event, agentId } = pending.frame;
    const record = owners.get(agentId);
    if (!record || record.isScheduled) return false;
    if (record.userId !== actor.userId) return false;
    if (!actor.isOwner && !actor.allowedEnvs.has(record.envCode)) return false;
    if (event === 'user-questions/request') return true;
    if (event === 'approval/request') return actor.isOwner;
    return false;
  }

  function deliverScopedWaterfalls(client, onlyEventIds) {
    if (!client || client.answers || !gateway.pendingRemoteEvents || typeof gateway.deliverRemoteEvent !== 'function') {
      return;
    }
    const actor = actorForPeer(client.peer);
    if (!actor) return;
    for (const [id, pending] of gateway.pendingRemoteEvents) {
      if (onlyEventIds && !onlyEventIds.has(id)) continue;
      if (pending.deliveries?.has(client)) continue;
      if (canAnswerWaterfall(actor, pending)) gateway.deliverRemoteEvent(pending, client);
    }
  }

  if (typeof startRemoteEvent === 'function' && gateway.pendingRemoteEvents instanceof Map && gateway.remoteEventClients instanceof Map) {
    gateway.startRemoteEvent = function (source) {
      const before = new Set(gateway.pendingRemoteEvents.keys());
      const out = startRemoteEvent.call(this, source);
      const added = new Set([...gateway.pendingRemoteEvents.keys()].filter((id) => !before.has(id)));
      if (added.size > 0) {
        for (const client of gateway.remoteEventClients.values()) {
          deliverScopedWaterfalls(client, added);
        }
      }
      return out;
    };
  }

  gateway.claimsEndpoint = function (endpoint) {
    return endpoint === 'session/inspect' || claimsEndpoint.call(this, endpoint);
  };

  gateway.prepareInvocation = async function (request, control) {
    const actor = actorForPeer(request.peer);
    if (!actor) return prepareInvocation.call(this, request, control);
    const action = `${request.namespace}/${request.method}`;
    if (actor.isOwner && !isPrivacyScoped(request.namespace, request.method) && !scopedAction?.(action)) {
      return prepareInvocation.call(this, request, control);
    }

    let args = request.args;
    let fileTarget;
    const targetId = args?.workspaceFileScopeId ?? args?.agentId ?? args?.sessionId ??
      args?.request?.sessionId ?? args?.request?.address?.sessionId;
    if ((targetId || request.namespace === 'commands') && !canAccessSession(actor, owners.get(targetId), action)) {
      throw denied(actor, action, 'session-owner');
    }
    if (action === 'agentTeams/setEnabled' && !actor.isOwner && !membersCanCollaborate?.()) {
      throw denied(actor, action, 'teams-disabled');
    }
    if (action === 'commands/execute' && !actor.isOwner && /^\s*\/permission(?:\s|$)/u.test(args?.line)) {
      throw denied(actor, action, 'admin-permission-command');
    }
    const beforeSessionId = args?.request?.beforeSessionId;
    if (action === 'workspace/insertSessionBefore' && beforeSessionId !== undefined &&
        !canAccessSession(actor, owners.get(beforeSessionId), action)) {
      throw denied(actor, action, 'session-owner');
    }
    const addressedSession = args?.request?.address?.sessionId;
    if (addressedSession && owners.get(addressedSession)?.isScheduled && action === 'session/follow') {
      args = { ...args, request: { ...args.request, activate: false } };
    }
    if (action === 'session/attachment') {
      if (!readAttachment(actor.userId, args?.request?.attachment?.attachmentId, targetId)) {
        throw denied(actor, action, 'attachment-owner');
      }
    }
    if (request.namespace === 'workspaceFiles' || action === 'officeKit/render') {
      const record = owners.get(args?.workspaceFileScopeId);
      if (!canAccessSession(actor, record, action)) throw denied(actor, action, 'session-owner');
      const unrestrictedAdmin = actor.isOwner && !record.isScheduled;
      if (!unrestrictedAdmin) {
        if (action === 'workspaceFiles/search') {
          if (!fileFence.resolveRead(record, '.')) throw denied(actor, action, 'file-scope');
        } else {
          const { path, options } = args;
          const baseFile = options?.baseFile;
          let base;
          if (baseFile !== undefined) {
            const allowedBase = fileFence.resolveRead(record, baseFile);
            if (!allowedBase || typeof path !== 'string' || isAbsolute(path)) throw denied(actor, action, 'file-scope');
            base = dirname(allowedBase);
          }
          fileTarget = fileFence.readTarget(record, path, base);
          if (!fileTarget) throw denied(actor, action, 'file-scope');
          if (action !== 'workspaceFiles/list' && branchBlocked?.(args.workspaceFileScopeId, fileTarget)) {
            throw denied(actor, action, 'branch-bound');
          }
          args = { ...args, path: fileTarget.path };
          if (baseFile !== undefined) {
            const { baseFile: _, ...remaining } = options;
            args.options = remaining;
          }
        }
      }
    }
    let prepared;
    try {
      prepared = await prepareInvocation.call(this, { ...request, args, peer: scopedPeer(actor) }, control);
    } catch (error) {
      if (error?.code === 'remote-access/denied') logAuthzDeny({ ...actor, layer: 'rpc', action, reason: 'remote-access' });
      throw error;
    }
    if (action === 'workspaceFiles/search') {
      const { method } = prepared;
      const record = owners.get(args.workspaceFileScopeId);
      if (!(actor.isOwner && !record?.isScheduled)) {
        prepared.method = async function (...parameters) {
          const result = await method.apply(this, parameters);
          return { ...result, matches: result.matches.filter(({ path }) => fileFence.resolveRead(record, path)) };
        };
      }
    }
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
    if (!actor) return failure(denied(actor, action, 'workfollow-peer'));
    if (action === '$events/result') {
      const parsed = parseEventResultPayload(payload);
      if (!parsed) return failure(denied(actor, action, 'invalid-event-result'));
      const client = gateway.remoteEventClients?.get(parsed.clientId);
      if (!client || actorForPeer(client.peer)?.userId !== actor.userId) {
        return failure(denied(actor, action, 'event-client-owner'));
      }
      const pending = gateway.pendingRemoteEvents?.get(parsed.eventId);
      if (pending) {
        if (!pending.deliveries?.has(client) || !canAnswerWaterfall(actor, pending)) {
          return failure(denied(actor, action, 'session-owner'));
        }
        if (typeof gateway.receiveRemoteEventResult !== 'function') {
          return failure(denied(actor, action, 'host-events'));
        }
        gateway.receiveRemoteEventResult(client, parsed);
      }
      return { ok: true, value: undefined };
    }
    if (action === 'session/inspect') {
      const sessionId = payload?.args?.request?.sessionId;
      if (!canAccessSession(actor, owners.get(sessionId), action)) return failure(denied(actor, action, 'session-owner'));
      // The passive inspect RPC is named state in Alpha.3.
      action = 'session/state';
      payload = { args: { request: { sessionId } } };
    }
    const sessionId = payload?.args?.request?.sessionId;
    const record = owners.get(sessionId);
    let release;
    if (action === 'session/prompt') {
      if (!canAccessSession(actor, record, action)) return failure(denied(actor, action, 'session-owner'));
      beforePrompt?.(sessionId, actor, record);
      const slot = await acquire(record, sessionId, signal, () => actorForPeer(peer)?.role === 'ROOT');
      if (!slot.ok) return failure(slot.error);
      release = slot.release;
    }
    let result;
    try {
      result = await requestContext.run({ ...actor, action, sessionId }, () => dispatchRpc.call(this, action, payload, signal, peer));
      if (result.ok) {
        if ((action === 'session/create' || action === 'session/fork') && result.value?.sessionId) {
          const id = result.value.sessionId;
          if (owners.has(id) && !canAccessSession(actor, owners.get(id), action)) {
            return failure(denied(actor, action, 'session-owner'));
          }
          await onSessionCreated?.(id, actor);
        }
        if (result.value?.ok && !actor.isOwner && record?.userId === actor.userId && !record.isScheduled &&
            (action === 'messageFeedback/put' || action === 'messageFeedback/delete')) {
          try { onFeedback?.(actor,payload.args.request,action.endsWith('/delete')) } catch { console.warn('反馈采集失败') }
        }
        if ((action === 'workspace/create' || action === 'workspace/delete') && actor.isOwner) {
          onWorkspaceChanged?.(actor);
        }
        if (action === 'commands/list' && !actor.isOwner) {
          return { ...result, value: result.value.filter(({ name }) => name !== 'permission') };
        }
        const visible = (id) => canAccessSession(actor, owners.get(id), 'session/list');
        const field = WORKSPACE_SESSION_SETS.get(action);
        if (field) return { ...result, value: { ...result.value, [field]: result.value[field].filter(visible) } };
        if (action.startsWith('workspace/') && Array.isArray(result.value?.workspace?.sessionIds)) {
          const { workspace } = result.value;
          return { ...result, value: { ...result.value, workspace: { ...workspace, sessionIds: workspace.sessionIds.filter(visible) } } };
        }
      }
      return result;
    } finally {
      release?.(result?.ok);
    }
  };

  gateway.openWireStream = async function (action, payload, uplink, peer, ...rest) {
    const actor = actorForPeer(peer);
    if (!actor) throw denied(actor, action, 'workfollow-peer');
    const eventPeer = action === '$events' ? scopedPeer(actor) : peer;
    const iterable = await requestContext.run({ ...actor, action }, () => openWireStream.call(this, action, payload, uplink, eventPeer, ...rest));
    if (action !== '$events') return iterable;
    return (async function* () {
      for await (const item of iterable) {
        if (item?.type === 'ready' && typeof item.clientId === 'string') {
          deliverScopedWaterfalls(gateway.remoteEventClients?.get(item.clientId));
        }
        yield item;
      }
    })();
  };

  return () => Object.assign(gateway, {
    prepareInvocation, dispatchRpc, openWireStream, claimsEndpoint,
    ...(typeof startRemoteEvent === 'function' ? { startRemoteEvent } : {}),
  });
}

export function protectSearchProcess(subprocess, searchExclusions, bypassExclusions = () => false) {
  const { spawn } = subprocess;
  subprocess.spawn = function (spec) {
    if (bypassExclusions()) return spawn.call(this, spec);
    const [program, first] = spec.argv;
    if (!/^rg(?:\.exe)?$/iu.test(basename(program)) || first !== '--no-config') return spawn.call(this, spec);
    const index = spec.argv.indexOf('--');
    const flags = index < 0 ? spec.argv : spec.argv.slice(0, index);
    const target = index < 0 ? [] : spec.argv.slice(index);
    const singleFile = target.length === 2 ? target[1] : undefined;
    const exclusions = searchExclusions(resolve(spec.cwd), singleFile);
    const argv = [...flags, '--no-follow', '--glob-case-insensitive', ...exclusions, ...target];
    return spawn.call(this, { ...spec, argv });
  };
  return () => { subprocess.spawn = spawn; };
}
