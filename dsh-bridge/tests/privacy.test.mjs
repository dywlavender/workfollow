import assert from 'node:assert/strict';
import { closeSync, existsSync, statSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { AsyncLocalStorage } from 'node:async_hooks';
import { canAccessSession, protectGateway } from '../workfollow-dsh-privacy.mjs';
import { createFileFence, createUserFiles, createUserWorkspaces, managePersonalFile, openPreview, registerUserFileTool } from '../workfollow-user-files.mjs';

test('personal sessions always require their owner and schedule history is read-only for admins', () => {
  const first = { userId: 'first', isOwner: true, allowedEnvs: new Set(['SITA']) };
  const second = { ...first, userId: 'second' };
  const member = { ...second, isOwner: false };
  const ordinary = { userId: 'first', envCode: 'SITA', isScheduled: false };
  const scheduled = { userId: '__schedule__', envCode: 'SITA', isScheduled: true };
  assert(canAccessSession(first, ordinary, 'session/list'));
  assert(!canAccessSession(second, ordinary, 'session/page'));
  assert(!canAccessSession(member, { ...ordinary, userId: second.userId, envCode: 'UAT' }, 'session/page'));
  assert(!canAccessSession(first, undefined, 'session/page'));
  assert(canAccessSession(first, scheduled, 'session/page'));
  assert(!canAccessSession(first, scheduled, 'workspace/follow'));
  assert(!canAccessSession(first, scheduled, 'session/prompt'));
  assert(!canAccessSession(member, scheduled, 'session/page'));
});

test('legacy exports remain readable and expire on their original deadline', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'workfollow-file-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const files = createUserFiles(root);
  const dir = join(root, 'user-files', 'alice', 's1');
  const shares = join(root, 'workfollow-user-file-shares');
  mkdirSync(dir, { recursive: true });
  mkdirSync(shares);
  const filename = 'old.md';
  const id = 'share-00000000-0000-0000-0000-000000000001';
  const old = join(dir, filename);
  writeFileSync(old, 'legacy');
  const { dev, ino, size, mtimeMs } = statSync(old);
  writeFileSync(join(shares, id + '.json'), JSON.stringify({ userId: 'alice', sessionId: 's1', filename, dev, ino, size, mtimeMs }));
  const download = files.openShared(id, filename);
  assert.equal(readFileSync(download.fd, 'utf8'), 'legacy');
  closeSync(download.fd);
  assert.equal(files.open('bob', 's1', filename), undefined);
  files.sweep(Date.now() + 8 * 86400000);
  assert(!existsSync(old));
  assert(!files.openShared(id, filename));
});

test('report links survive restart and only open the saved file version', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'workfollow-report-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const files = createUserFiles(root, { ttlDays: 1 });
  const report = { filename: '巡检报告.md', content: '第一版报告' };
  const workspaces = createUserWorkspaces(root);
  const save = args => registerUserFileTool({ tools: { register: tool => tool } }, files,
    () => ({ userId: 'alice' }), workspaces).execute(args, { agent: { session: { id: 's1' } } });
  const oldLink = (await save(report)).url.split('/').at(-2);
  assert(!existsSync(join(root, 'user-files')));
  await assert.rejects(save(report), /已存在/);
  await assert.rejects(save({ ...report, filename: '../report.txt' }), /文件名/);
  await assert.rejects(save({ ...report, filename: 'test.cmd' }), /文件名/);
  await assert.rejects(save({ ...report, filename: 'large.txt', content: '0'.repeat(10 * 1024 * 1024 + 1) }), /10 MiB/);
  const restarted = createUserFiles(root, { ttlDays: 1 });
  const readLink = (link) => {
    const file = restarted.openShared(link, report.filename);
    assert(file);
    try {
      return readFileSync(file.fd, 'utf8');
    } finally {
      closeSync(file.fd);
    }
  };
  assert.equal(readLink(oldLink), report.content);
  assert.equal(restarted.openShared(oldLink, 'other.md'), undefined);
  const updated = (await save({ ...report, content: '第二版报告', overwrite: true })).url.split('/').at(-2);
  assert.equal(restarted.openShared(oldLink, report.filename), undefined);
  assert.equal(readLink(updated), '第二版报告');

  const expired = Date.now() + 2 * 24 * 60 * 60 * 1000;
  assert.equal(restarted.openShared(updated, report.filename, expired), undefined);
  restarted.sweep(expired);
  assert(!existsSync(join(root, 'workfollow-user-file-shares', `${updated}.json`)));
});

test('file reads honor the session environment and refuse real paths that leave it', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'workfollow-fence-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const home = join(root, '.dsh-home');
  const sita = join(root, 'SITA');
  const uat = join(sita, 'UAT');
  const skills = join(root, 'skills');
  for (const path of [home, sita, uat, skills]) mkdirSync(path);
  for (const path of [join(sita, 'source.txt'), join(uat, 'other.txt'), join(home, '.credentials.yaml'), join(skills, 'skill.txt')]) {
    writeFileSync(path, 'fixture');
  }
  symlinkSync(join(uat, 'other.txt'), join(sita, 'shortcut.txt'));
  const read = createFileFence({ home, stateDir: home, skillDirs: [skills], configPath: join(root, 'bridge.json'),
    environments: { SITA: { code: 'SITA', path: sita }, UAT: { code: 'UAT', path: uat } } }).resolveRead;
  const alice = { userId: 'alice', envCode: 'SITA', isScheduled: false };
  const files = createUserWorkspaces(home);
  const mine = files.write('alice', 'mine.txt', 'one').path;
  const theirs = files.write('bob', 'theirs.txt', 'two').path;
  assert.equal(read(alice, 'source.txt'), realpathSync.native(join(sita, 'source.txt')));
  assert.equal(read(alice, join(skills, 'skill.txt')), realpathSync.native(join(skills, 'skill.txt')));
  assert.equal(read(alice, mine), realpathSync.native(mine));
  for (const path of ['UAT/other.txt', 'shortcut.txt', join(home, '.credentials.yaml'), theirs]) {
    assert.equal(read(alice, path), undefined);
  }
  assert.equal(read({ ...alice, isScheduled: true }, mine), undefined);
});

test('personal files can be written and edited by their owner while configured workspaces stay read-only', (t) => {
  const home = mkdtempSync(join(tmpdir(), 'workfollow-personal-workspace-'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const workspaces = createUserWorkspaces(home);
  const first = workspaces.write('alice', 'notes/draft.md', '旧版本\n');
  assert.equal(first.operation, 'create');
  assert.equal(workspaces.edit('alice', first.path, { old_string: '旧版本', new_string: '新版本' }).operation, 'update');
  assert.equal(readFileSync(first.path, 'utf8'), '新版本\n');
  const second = workspaces.write('bob', 'notes/draft.md', '另一位用户的文件\n');
  const source = join(home, 'source.txt');
  writeFileSync(source, '工作区原文');
  assert.throws(() => workspaces.write('alice', source, '写入被拒绝'), /个人工作目录/);
  assert.throws(() => workspaces.edit('alice', second.path, { old_string: '另一位用户', new_string: '无法改写' }), /个人工作目录/);
  assert.equal(readFileSync(source, 'utf8'), '工作区原文');
  const read = createFileFence({ home, stateDir: home, skillDirs: [], configPath: join(home, 'bridge.json'),
    environments: { SITA: { code: 'SITA', path: home } } }).resolveRead;
  assert.equal(read({ userId: 'alice', envCode: 'SITA' }, first.path), first.path);
  assert.equal(read({ userId: 'alice', envCode: 'SITA' }, second.path), undefined);
});

test('personal originals persist when links expire, with per-user file management and quota', async (t) => {
  const home = mkdtempSync(join(tmpdir(), 'workfollow-personal-files-'));
  t.after(() => rmSync(home, { recursive: true, force: true }));
  const workspaces = createUserWorkspaces(home, { quotaBytes: 32 });
  const shares = createUserFiles(home);
  const act = (action, path, name) => managePersonalFile(workspaces, shares, 'alice', { action, path, name });
  const exporter = registerUserFileTool({ tools: { register: tool => tool } }, shares,
    () => ({ userId: 'alice' }), workspaces);
  const exported = await exporter.execute({ filename: 'old.md', content: '原文' }, { agent: { session: { id: 's1' } } });
  const old = act('list').files[0];
  assert.equal(old.path, '报告/old.md');
  assert.equal(old.size, 6);
  assert.equal(act('list').usedBytes, 6);
  const path = join(home, 'user-workspaces', 'alice', '报告', 'old.md');
  utimesSync(path, new Date(0), new Date(0));
  shares.sweep(Date.now() + 8 * 86400000);
  assert.equal(shares.openShared(exported.url.split('/').at(-2), 'old.md'), undefined);
  assert.equal(act('download', old.path).toString(), '原文');
  assert.throws(() => workspaces.write('alice', 'big.txt', 'x'.repeat(32)), /容量/);
  const other = workspaces.write('bob', 'x.txt', 'private');
  symlinkSync(other.path, join(home, 'user-workspaces', 'alice', 'link.txt'));
  assert.throws(() => act('download', 'link.txt'));
  assert.throws(() => act('delete', other.path));
  assert.throws(() => act('rename', old.path, '../escape.md'));
  act('rename', old.path, 'new.md');
  const next = act('list').files[0].path;
  assert.equal(next, '报告/new.md');
  const copy = act('share', next);
  const download = shares.openShared(copy.url.split('/').at(-2), 'new.md');
  assert.equal(readFileSync(download.fd, 'utf8'), '原文');
  closeSync(download.fd);
  act('delete', next);
  assert.equal(act('list').files.length, 0);
  const snapshot = shares.openShared(copy.url.split('/').at(-2), 'new.md');
  assert.equal(snapshot, undefined);
  assert.equal(readFileSync(other.path, 'utf8'), 'private');
});

test('user-question popups route only to the session owner and accept owner results', async () => {
  const alice = { userId: 'alice', role: 'USER', isOwner: false, allowedEnvs: new Set(['MASTER']) };
  const bob = { userId: 'bob', role: 'USER', isOwner: false, allowedEnvs: new Set(['MASTER']) };
  const root = { userId: 'root-1', role: 'ROOT', isOwner: true, allowedEnvs: new Set(['MASTER']) };
  const peers = new Map();
  const peerActors = new WeakMap();
  const makePeer = (actor, asOwner = false) => {
    const key = `${actor.userId}:${asOwner}`;
    if (!peers.has(key)) {
      const peer = { principal: asOwner ? { kind: 'owner' } : { kind: 'workfollow-user', id: actor.userId } };
      peers.set(key, peer);
      peerActors.set(peer, actor);
    }
    return peers.get(key);
  };
  const owners = new Map([
    ['s-alice', { userId: 'alice', envCode: 'MASTER', isScheduled: false }],
    ['s-root', { userId: 'root-1', envCode: 'MASTER', isScheduled: false }],
    ['s-sched', { userId: '__schedule__', envCode: 'MASTER', isScheduled: true }],
  ]);

  let nextClient = 0;
  let nextEvent = 0;
  const settled = [];
  const gateway = {
    remoteEventClients: new Map(),
    pendingRemoteEvents: new Map(),
    claimsEndpoint: () => false,
    prepareInvocation: async (req) => req,
    dispatchRpc: async () => ({ ok: true, value: undefined }),
    deliverRemoteEvent(pending, client) {
      pending.deliveries.add(client);
      client.deliveries.set(pending.id, pending);
      client.frames.push(pending.frame);
    },
    receiveRemoteEventResult(client, result) {
      const pending = this.pendingRemoteEvents.get(result.eventId);
      if (!pending || !pending.deliveries.has(client)) return;
      this.pendingRemoteEvents.delete(pending.id);
      settled.push({ clientId: client.id, eventId: result.eventId, outcome: result.outcome });
    },
    startRemoteEvent(source) {
      const id = `ev-${++nextEvent}`;
      const pending = {
        id,
        frame: { type: 'waterfall', event: source.event, eventId: id, agentId: source.agentId, request: source.request },
        deliveries: new Set(),
      };
      this.pendingRemoteEvents.set(id, pending);
      for (const client of this.remoteEventClients.values()) {
        if (client.answers) this.deliverRemoteEvent(pending, client);
      }
    },
    async *openWireStream(action, _payload, _uplink, peer) {
      assert.equal(action, '$events');
      const client = {
        id: `c-${++nextClient}`,
        peer,
        answers: peer.principal.kind === 'owner',
        deliveries: new Map(),
        frames: [],
      };
      this.remoteEventClients.set(client.id, client);
      yield { type: 'ready', clientId: client.id, host: { home: '/tmp' } };
      for (const frame of client.frames) yield frame;
    },
  };

  protectGateway(gateway, {
    actorForPeer: (peer) => peerActors.get(peer),
    scopedPeer: (actor) => makePeer(actor, false),
    requestContext: new AsyncLocalStorage(),
    owners,
    readAttachment: () => false,
    fileFence: { resolveRead: () => undefined, readTarget: () => undefined },
    acquire: async () => ({ ok: true, release() {} }),
  });

  const alicePeer = makePeer(alice, false);
  const bobPeer = makePeer(bob, false);
  const rootOwnerPeer = makePeer(root, true);

  const invoke = (peer, namespace, method, args) => gateway.prepareInvocation({ peer, namespace, method, args });
  const otherAdmin = makePeer({ ...root, userId: 'root-2' }, true);
  assert.equal((await invoke(rootOwnerPeer, 'futureSettings', 'configure')).peer, rootOwnerPeer);
  assert.equal((await invoke(rootOwnerPeer, 'remoteAccess', 'follow')).peer.principal.kind, 'workfollow-user');
  const readSession = { request: { address: { sessionId: 's-root' } } };
  assert.equal((await invoke(rootOwnerPeer, 'session', 'page', readSession)).peer.principal.id, 'root-1');
  await assert.rejects(invoke(otherAdmin, 'session', 'page', readSession), { code: 'remote-access/denied' });
  await assert.rejects(invoke(otherAdmin, 'workspaceFiles', 'read', { workspaceFileScopeId: 's-root', path: 'a.txt' }),
    { code: 'remote-access/denied' });

  // Open $events streams for alice, bob and root.
  const openReady = async (peer) => {
    const stream = await gateway.openWireStream('$events', { args: {} }, undefined, peer);
    const first = await stream.next();
    assert.equal(first.value.type, 'ready');
    return { clientId: first.value.clientId, client: gateway.remoteEventClients.get(first.value.clientId), stream };
  };
  const aliceStream = await openReady(alicePeer);
  const bobStream = await openReady(bobPeer);
  const rootStream = await openReady(rootOwnerPeer);

  // Alice's question routes ONLY to Alice.
  gateway.startRemoteEvent({ event: 'user-questions/request', agentId: 's-alice', request: { questions: [{ id: 'q1' }] } });
  assert.equal(aliceStream.client.frames.length, 1);
  assert.equal(bobStream.client.frames.length, 0);
  assert.equal(rootStream.client.frames.length, 0);
  const aliceEventId = aliceStream.client.frames[0].eventId;

  // Scheduled waterfall routes to nobody; approval for Alice routes to nobody.
  gateway.startRemoteEvent({ event: 'user-questions/request', agentId: 's-sched', request: { questions: [{ id: 'q2' }] } });
  gateway.startRemoteEvent({ event: 'approval/request', agentId: 's-alice', request: { toolName: 'bash' } });
  assert.equal(aliceStream.client.frames.length, 1);
  assert.equal(rootStream.client.frames.length, 0);

  // Reconnect replay delivers Alice's pending question to Alice's new tab, never to Bob.
  const aliceTab2 = await openReady(alicePeer);
  assert.equal(aliceTab2.client.frames.length, 1);
  assert.equal(aliceTab2.client.frames[0].eventId, aliceEventId);
  const bobTab2 = await openReady(bobPeer);
  assert.equal(bobTab2.client.frames.length, 0);

  // Cross-user and admin forgery on $events/result are rejected.
  const forgedByBob = await gateway.dispatchRpc('$events/result', {
    args: { clientId: aliceStream.clientId, eventId: aliceEventId, outcome: { kind: 'result', value: { answers: [] } } },
  }, undefined, bobPeer);
  assert.equal(forgedByBob.ok, false);
  const forgedByRoot = await gateway.dispatchRpc('$events/result', {
    args: { clientId: aliceStream.clientId, eventId: aliceEventId, outcome: { kind: 'result', value: { answers: [] } } },
  }, undefined, rootOwnerPeer);
  assert.equal(forgedByRoot.ok, false);

  // Alice submits her own answer cleanly.
  const aliceReply = await gateway.dispatchRpc('$events/result', {
    args: { clientId: aliceStream.clientId, eventId: aliceEventId, outcome: { kind: 'result', value: { answers: [{ id: 'q1', selected: ['A'] }] } } },
  }, undefined, alicePeer);
  assert.equal(aliceReply.ok, true);
  assert.equal(settled.length, 1);
  assert.deepEqual(settled[0].outcome.value, { answers: [{ id: 'q1', selected: ['A'] }] });

  // Root receives and answers Root's own approval/question even when HTTP RPC uses owner peer.
  gateway.startRemoteEvent({ event: 'approval/request', agentId: 's-root', request: { toolName: 'bash' } });
  assert.equal(rootStream.client.frames.length, 1);
  assert.equal(aliceStream.client.frames.length, 1);
  const rootEventId = rootStream.client.frames[0].eventId;
  const rootReply = await gateway.dispatchRpc('$events/result', {
    args: { clientId: rootStream.clientId, eventId: rootEventId, outcome: { kind: 'result', value: 'allowed-once' } },
  }, undefined, rootOwnerPeer);
  assert.equal(rootReply.ok, true);
  assert.equal(settled.length, 2);
});

test('remoteAccess snapshots preserve session/create for allowed users and workspace tools for ROOT', async (t) => {
  const { apply } = await import('../workfollow-bridge.mjs');
  const dir = mkdtempSync(join(tmpdir(), 'workfollow-policy-snapshot-'));
  const prevCfg = process.env.WF_DSH_BRIDGE_CONFIG;
  const prevHome = process.env.DSH_HOME;
  t.after(() => {
    if (prevCfg === undefined) delete process.env.WF_DSH_BRIDGE_CONFIG;
    else process.env.WF_DSH_BRIDGE_CONFIG = prevCfg;
    if (prevHome === undefined) delete process.env.DSH_HOME;
    else process.env.DSH_HOME = prevHome;
    rmSync(dir, { recursive: true, force: true });
  });
  const ws = join(dir, 'MASTER');
  mkdirSync(ws);
  const cfgPath = join(dir, 'bridge.json');
  writeFileSync(cfgPath, JSON.stringify({
    internal_token: '12345678901234567890',
    allowed_client_ips: ['127.0.0.1'],
    environments: { MASTER: { label: 'MASTER', path: ws } },
  }));
  writeFileSync(join(dir, 'workfollow-session-owners.json'), JSON.stringify({
    'sess-alice': { userId: 'alice', role: 'USER', envCode: 'MASTER', isScheduled: false },
    'sess-root': { userId: 'root-1', role: 'ROOT', envCode: 'MASTER', isScheduled: false },
  }));
  process.env.WF_DSH_BRIDGE_CONFIG = cfgPath;
  process.env.DSH_HOME = dir;

  let policy;
  const routes = new Map();
  const invalidated = [];
  let refresh;
  const endpoints = [];
  let httpHook;
  const disposers = [];
  const wsList = [{ id: 'ws-master', path: ws, label: 'MASTER', sessionIds: [] }];
  await apply({
    workspaceRegistry: { list: () => wsList, create: async () => wsList[0] },
    remoteAccess: { registerPolicy: (_kind, p) => { policy = p; return () => {}; }, invalidate(principal) { invalidated.push(principal.id); }, snapshotFor: () => ({}) },
    connection: { createPeer: ({ principal }) => ({ principal }) },
    sessions: { enter() {}, list: () => [] },
    agents: { get: () => undefined, list: () => [] },
    webServer: { collectIndexInjections: () => [], register: def => { routes.set(def.path, def.handler); return () => {}; } },
    on: (name, fn) => { if (name === 'webserver/request') httpHook = fn; return () => {}; },
    inject([key], init) {
      if (key === 'typert') init({ typert: { local: { list: () => endpoints, subscribe: fn => { refresh = fn; } } } });
    },
    get: () => undefined,
    effect: (fn) => { disposers.push(fn()); },
  });
  t.after(() => { for (const fn of disposers) fn?.(); });

  const auth = (id, role, envs) => httpHook(
    { socket: { remoteAddress: '127.0.0.1' }, headers: { 'x-wf-internal-token': '12345678901234567890', 'x-wf-user-id': id, 'x-wf-user-role': role, 'x-wf-allowed-envs': envs } },
    { writeHead() {}, end() {} },
    async () => {},
  );
  await auth('alice', 'USER', 'MASTER');
  await auth('new-member', 'USER', 'master');
  await auth('empty', 'USER', '');
  await auth('root-1', 'ROOT', '');

  const snapshotActions = (id, resource) => {
    const out = new Set();
    for (const b of policy.bindings({ kind: 'workfollow-user', id })) {
      if (b.resource.kind !== resource.kind || b.resource.id !== resource.id) continue;
      for (const action of b.role.actions) {
        if (!b.condition || b.condition({ action, resource }).kind === 'allow') out.add(action);
      }
    }
    return out;
  };

  assert(snapshotActions('alice', { kind: 'global' }).has('session/create'));
  assert(snapshotActions('alice', { kind: 'global' }).has('llm/listConfigurableProviders'));
  assert(snapshotActions('alice', { kind: 'workspace', id: 'ws-master' }).has('session/create'));
  assert(snapshotActions('new-member', { kind: 'workspace', id: 'ws-master' }).has('session/create'));
  assert(snapshotActions('new-member', { kind: 'global' }).has('session/create'));
  assert(!snapshotActions('alice', { kind: 'global' }).has('workspace/create'));
  assert(!snapshotActions('alice', { kind: 'global' }).has('directoryPicker/pick'));
  assert(!snapshotActions('alice', { kind: 'global' }).has('settings/openSettingsDocument'));
  assert(!snapshotActions('alice', { kind: 'global' }).has('permissionPresets/catalog'));
  assert(!snapshotActions('alice', { kind: 'session', id: 'sess-alice' }).has('permissionPresets/set'));
  assert(!snapshotActions('empty', { kind: 'global' }).has('session/create'));

  assert(snapshotActions('root-1', { kind: 'global' }).has('session/create'));
  assert(snapshotActions('root-1', { kind: 'global' }).has('directoryPicker/pick'));
  assert(snapshotActions('root-1', { kind: 'global' }).has('workspace/create'));
  assert(snapshotActions('root-1', { kind: 'global' }).has('llm/listConfigurableProviders'));
  assert(snapshotActions('root-1', { kind: 'global' }).has('settings/openSettingsDocument'));
  assert(snapshotActions('root-1', { kind: 'global' }).has('permissionPresets/catalog'));
  assert(snapshotActions('root-1', { kind: 'global' }).has('web/listProviders'));
  assert(snapshotActions('root-1', { kind: 'global' }).has('mcpManager/watch'));
  assert(snapshotActions('root-1', { kind: 'global' }).has('connectors/watchServers'));
  assert(snapshotActions('root-1', { kind: 'workspace', id: 'ws-master' }).has('session/create'));
  assert(snapshotActions('root-1', { kind: 'workspace', id: 'ws-master' }).has('workspace/rename'));
  assert(snapshotActions('root-1', { kind: 'session', id: 'sess-root' }).has('permissionPresets/set'));
  assert(!snapshotActions('root-1', { kind: 'session', id: 'sess-alice' }).has('permissionPresets/set'));
  assert(!snapshotActions('root-1', { kind: 'session', id: 'sess-alice' }).has('session/page'));

  // A client may open the status stream globally, but each item, live event
  // and read acknowledgement is authorized against its own session.
  const updates = [
    'event:api-session/added', 'event:api-session/removed', 'event:api-session/activity',
    'event:api-session/status', 'event:api-session/error', 'sessionStatus/follow', 'sessionStatus/mark',
  ];
  for (const [id, own, other] of [['alice', 'sess-alice', 'sess-root'], ['root-1', 'sess-root', 'sess-alice']]) {
    const global = snapshotActions(id, { kind: 'global' });
    const ownActions = snapshotActions(id, { kind: 'session', id: own });
    const otherActions = snapshotActions(id, { kind: 'session', id: other });
    assert(global.has('sessionStatus/follow'));
    assert(!global.has('event:api-session/status'));
    for (const action of updates) {
      assert(ownActions.has(action), action);
      assert(!otherActions.has(action), action);
    }
  }

  endpoints.push({ namespace: 'futureSettings', method: 'open' },
    { namespace: 'futurePlugin', method: 'lookup', parameters: [{ name: 'sessionId' }] });
  refresh();
  assert.deepEqual(invalidated, ['root-1']);
  assert(snapshotActions('root-1', { kind: 'global' }).has('futureSettings/open'));
  assert(!snapshotActions('root-1', { kind: 'global' }).has('futurePlugin/lookup'));
  assert(!snapshotActions('alice', { kind: 'global' }).has('futureSettings/open'));
  endpoints.length = 0;
  refresh();
  assert(!snapshotActions('root-1', { kind: 'global' }).has('futureSettings/open'));

  const inspect = (role, codes) => {
    let status, body;
    routes.get('/internal/workfollow/access-inspect')({
      method: 'GET', url: '/internal/workfollow/access-inspect?user_id=alice&allowed_envs=' + codes,
      headers: { 'x-wf-internal-token': '12345678901234567890', 'x-wf-user-id': 'inspector', 'x-wf-user-role': role },
    }, { writeHead(value) { status = value; return this; }, end(value) { body = value && JSON.parse(value); } });
    return { status, body };
  };
  assert.equal(inspect('USER', 'MASTER').status, 403);
  const checked = inspect('ROOT', 'master,UNKNOWN').body;
  assert.deepEqual(checked.workspaces[0], { env_code: 'master', workspace_id: 'ws-master', path_exists: true });
  assert(checked.reasons.some(reason => reason.includes('UNKNOWN')));
  assert(inspect('ROOT', '').body.reasons.includes('未加入授权团队'));
  const aliceGlobal = policy.bindings({ kind: 'workfollow-user', id: 'alice' }).find((b) => b.resource.kind === 'global');
  assert.equal(aliceGlobal.condition({ action: 'session/create', resource: { kind: 'global' }, args: { request: { cwd: '/etc' } } }).kind, 'deny');
  assert.equal(aliceGlobal.condition({ action: 'session/create', resource: { kind: 'global' }, args: { request: { workspaceId: 'ws-master' } } }).kind, 'allow');
});

test('personal download links use absolute publicOrigin and fileFence resolves own workspace paths cleanly', async (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'wf-download-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const ws = join(dir, 'MASTER');
  mkdirSync(ws);

  const workspaces = createUserWorkspaces(dir);
  const files = createUserFiles(dir, { publicOrigin: 'http://12.99.57.109:8123' });
  const saved = workspaces.write('alice', '报告/评审报告.md', '# ok');
  workspaces.write('bob', '报告/秘密.md', '# secret');

  const link = files.share('alice', '报告/评审报告.md');
  assert.match(link.url, /^http:\/\/12\.99\.57\.109:8123\/api\/dsh\/user-files\/share-[a-f0-9-]+\/%E8%AF%84%E5%AE%A1%E6%8A%A5%E5%91%8A\.md$/);

  const fence = createFileFence({
    environments: { MASTER: { code: 'MASTER', path: ws } },
    skillDirs: [],
    home: dir,
    stateDir: dir,
    configPath: join(dir, 'bridge.json'),
  });
  const alice = { userId: 'alice', envCode: 'MASTER', isScheduled: false };
  const bob = { userId: 'bob', envCode: 'MASTER', isScheduled: false };

  // Owner can access both absolute and relative paths under own user-workspaces,
  // including when DSH client joins a relative personal path onto the workspace cwd.
  assert.equal(fence.resolveRead(alice, saved.path), realpathSync.native(saved.path));
  assert.equal(fence.resolveRead(alice, '报告/评审报告.md'), realpathSync.native(saved.path));
  assert.equal(fence.resolveRead(alice, join(ws, '报告/评审报告.md')), realpathSync.native(saved.path));
  // Owner can also resolve without envCode (e.g., /api/file after 302 redirect drops sessionId).
  assert.equal(fence.resolveRead({ userId: 'alice', isScheduled: false }, saved.path), realpathSync.native(saved.path));
  // Path traversal and other users' files remain blocked.
  assert.equal(fence.resolveRead(alice, '../bob/报告/秘密.md'), undefined);
  assert.equal(fence.resolveRead(bob, saved.path), undefined);
  assert.equal(fence.resolveRead(bob, '报告/评审报告.md'), undefined);
  assert.equal(fence.resolveRead(bob, join(ws, '报告/评审报告.md')), undefined);

  // wf_save_user_file returns both absolute file_path (for DSH preview/present) and absolute download url.
  let saveTool;
  const disposeSave = registerUserFileTool(
    { tools: { register: (def) => { saveTool = def; return () => {}; } } },
    files,
    () => alice,
    workspaces,
  );
  t.after(() => disposeSave());
  const toolOut = await saveTool.execute({ filename: '预览测试.md', content: '# preview', overwrite: true }, { agent: { session: { id: 'sess-1' } } });
  assert.equal(toolOut.path, '报告/预览测试.md');
  assert.equal(realpathSync.native(toolOut.file_path), realpathSync.native(join(dir, 'user-workspaces/alice/报告/预览测试.md')));
  assert.match(toolOut.url, /^http:\/\/12\.99\.57\.109:8123\/api\/dsh\/user-files\/share-/);
});

test('fileFence allows reading own uploaded chat attachments while blocking other users and directory listings', (t) => {
  const dir = mkdtempSync(join(tmpdir(), 'wf-attach-fence-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const home = join(dir, '.dsh-home');
  const ws = join(dir, 'MASTER');
  mkdirSync(ws, { recursive: true });

  const shaAlice = 'a'.repeat(64);
  const shaBob = 'b'.repeat(64);
  const aliceFileDir = join(home, 'attachments', 'v1', 'files', 'aa', shaAlice);
  const bobFileDir = join(home, 'attachments', 'v1', 'files', 'bb', shaBob);
  const aliceObjDir = join(home, 'attachments', 'v1', 'objects', 'aa');
  const fileObjDir = join(home, 'attachments', 'v1', 'file-objects', 'aa');
  for (const d of [aliceFileDir, bobFileDir, aliceObjDir, fileObjDir]) mkdirSync(d, { recursive: true });

  const aliceFile = join(aliceFileDir, '蔚能设计.txt');
  const bobFile = join(bobFileDir, '他人文档.txt');
  const aliceObj = join(aliceObjDir, shaAlice);
  const rawFileObj = join(fileObjDir, shaAlice);
  const secretFile = join(home, 'workfollow-attachment-owners.json');
  writeFileSync(aliceFile, 'alice doc');
  writeFileSync(bobFile, 'bob doc');
  writeFileSync(aliceObj, 'alice img');
  writeFileSync(rawFileObj, 'raw obj');
  writeFileSync(secretFile, '{}');
  const symlinkEscape = join(aliceFileDir, 'escape.txt');
  symlinkSync(bobFile, symlinkEscape);

  const owned = new Map([
    [`sha256:${shaAlice}`, ['alice']],
    [`sha256:${shaBob}`, ['bob']],
  ]);
  const fence = createFileFence({
    environments: { MASTER: { code: 'MASTER', path: ws } },
    skillDirs: [],
    home,
    stateDir: home,
    configPath: join(dir, 'bridge.json'),
    readAttachment: (userId, attachmentId) => owned.get(attachmentId)?.includes(userId) === true,
  });

  const alice = { userId: 'alice', envCode: 'MASTER', isScheduled: false };
  const bob = { userId: 'bob', envCode: 'MASTER', isScheduled: false };

  // Owner can read own uploaded file & image attachments.
  assert.equal(fence.resolveRead(alice, aliceFile), realpathSync.native(aliceFile));
  assert.equal(fence.resolveRead(alice, aliceObj), realpathSync.native(aliceObj));
  // Cross-user access, symlinks, internal file-objects, metadata files, directories, and scheduled runs are blocked.
  assert.equal(fence.resolveRead(alice, bobFile), undefined);
  assert.equal(fence.resolveRead(bob, aliceFile), undefined);
  assert.equal(fence.resolveRead(alice, symlinkEscape), undefined);
  assert.equal(fence.resolveRead(alice, rawFileObj), undefined);
  assert.equal(fence.resolveRead(alice, secretFile), undefined);
  assert.equal(fence.resolveRead(alice, aliceFileDir), undefined);
  assert.equal(fence.resolveRead(alice, join(home, 'attachments', 'v1', 'files')), undefined);
  assert.equal(fence.resolveRead({ ...alice, isScheduled: true }, aliceFile), undefined);
});

test('explicit config and user data below checkout stay out of public reads and search', t => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), 'workfollow-partitions-')));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const home = join(root, 'private');
  const configDir = join(root, 'config');
  const userDataDir = join(root, 'people');
  for (const dir of [home, configDir]) mkdirSync(dir);
  writeFileSync(join(configDir, 'private.txt'), 'fixture');
  const files = createUserWorkspaces(home, { userDataDir });
  const mine = files.write('a', 'mine.md', 'test').path;
  const fence = createFileFence({ home, configDir, userDataDir, configPath: join(configDir, 'bridge.json'),
    environments: { MASTER: { code: 'MASTER', path: root } } });
  assert.equal(fence.resolveRead({ userId: 'a', envCode: 'MASTER' }, 'mine.md'), mine);
  const preview = openPreview(mine);
  assert.equal(readFileSync(preview.fd, 'utf8'), 'test');
  closeSync(preview.fd);
  assert.equal(preview.type, 'text/plain; charset=utf-8');
  assert.equal(openPreview(mine, 2), undefined);
  const links = createUserFiles(home, { workspaces: files });
  const id = links.share('a', 'mine.md').url.split('/').at(-2);
  const shared = links.openShared(id, 'mine.md');
  assert.equal(readFileSync(shared.fd, 'utf8'), 'test');
  closeSync(shared.fd);
  files.rename('a', 'mine.md', 'new.md');
  assert(!links.openShared(id, 'mine.md'));
  assert(!fence.resolveRead({ userId: 'b', envCode: 'MASTER' }, join(userDataDir, 'a', 'new.md')));
  assert(!fence.resolveRead({ userId: 'a', envCode: 'MASTER' }, 'config/private.txt'));
  assert(fence.searchExclusions(root).includes('--glob=!/config/**'));
  assert(fence.searchExclusions(root).includes('--glob=!/people/**'));
});

test('denial audit includes the decision but no raw path, query or full account id', async t => {
  const { logAuthzDeny } = await import('../workfollow-authz.mjs');
  const output = [];
  t.mock.method(console, 'warn', line => output.push(line));
  logAuthzDeny({ layer: 'file', userId: 'abc123456789', role: 'NORMAL', action: 'read',
    target: 'D:/data/attachments/private.txt?key=secret', reason: 'attachment-not-owned' });
  assert.deepEqual(output, ['[workfollow-dsh-bridge] [authz-deny] layer=file user=abc12345 role=NORMAL action=read target=attachments/... reason=attachment-not-owned']);
});
