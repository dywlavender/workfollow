import assert from 'node:assert/strict';
import { closeSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { AsyncLocalStorage } from 'node:async_hooks';
import { canAccessSession, protectGateway } from '../workfollow-dsh-privacy.mjs';
import { createFileFence, createUserFiles, createUserWorkspaces, managePersonalFile, registerUserFileTool } from '../workfollow-user-files.mjs';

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

test('private exports keep safe names, require explicit overwrite and remove expired files only', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'workfollow-file-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const files = createUserFiles(root);
  const report = { filename: '巡检报告.html', content: '<p>合成报告</p>' };
  const url = files.save('alice', 's1', report).url;
  assert.match(decodeURIComponent(url), /^\/api\/dsh\/user-files\/share-[0-9a-f-]+\/巡检报告\.html$/u);
  assert.throws(() => files.save('alice', 's1', report), /文件已存在/);
  assert.throws(() => files.save('alice', 's1', { filename: '../report.txt', content: '' }), /文件名/);
  assert.throws(() => files.save('alice', 's1', { filename: 'report.cmd', content: '' }), /文件名/);
  assert.throws(() => files.save('alice', 's1', { filename: 'large.txt', content: '0'.repeat(10 * 1024 * 1024 + 1) }), /10 MiB/);
  files.save('alice', 's1', { ...report, overwrite: true });
  files.save('alice', 's2', { filename: 'recent.txt', content: '合成测试' });
  const old = join(root, 'user-files', 'alice', 's1', report.filename);
  utimesSync(old, new Date(0), new Date(0));
  assert.equal(files.open('alice', 's1', report.filename), undefined);
  files.sweep();
  assert(!existsSync(old));
  assert(!existsSync(join(root, 'user-files', 'alice', 's1')));
  const recent = files.open('alice', 's2', 'recent.txt');
  assert(recent);
  closeSync(recent.fd);
  assert.equal(files.open('bob', 's2', 'recent.txt'), undefined);
});

test('report links survive restart and only open the saved file version', (t) => {
  const root = mkdtempSync(join(tmpdir(), 'workfollow-report-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const files = createUserFiles(root, { ttlDays: 1 });
  const report = { filename: '巡检报告.md', content: '第一版报告' };
  const oldLink = files.save('alice', 's1', report).url.split('/').at(-2);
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
  const updated = restarted.save('alice', 's1', { ...report, content: '第二版报告', overwrite: true }).url.split('/').at(-2);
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
  const files = createUserFiles(home);
  files.save('alice', 's1', { filename: 'mine.txt', content: 'one' });
  files.save('bob', 's2', { filename: 'theirs.txt', content: 'two' });
  const mine = join(home, 'user-files', 'alice', 's1', 'mine.txt');
  const theirs = join(home, 'user-files', 'bob', 's2', 'theirs.txt');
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
  act('delete', next);
  assert.equal(act('list').files.length, 0);
  const snapshot = shares.openShared(copy.url.split('/').at(-2), 'new.md');
  assert.equal(readFileSync(snapshot.fd, 'utf8'), '原文');
  closeSync(snapshot.fd);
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
  let httpHook;
  const disposers = [];
  const wsList = [{ id: 'ws-master', path: ws, label: 'MASTER', sessionIds: [] }];
  await apply({
    workspaceRegistry: { list: () => wsList, create: async () => wsList[0] },
    remoteAccess: { registerPolicy: (_kind, p) => { policy = p; return () => {}; }, invalidate() {}, snapshotFor: () => ({}) },
    connection: { createPeer: ({ principal }) => ({ principal }) },
    sessions: { enter() {}, list: () => [] },
    agents: { get: () => undefined, list: () => [] },
    webServer: { collectIndexInjections: () => [], register: () => () => {} },
    on: (name, fn) => { if (name === 'webserver/request') httpHook = fn; return () => {}; },
    inject() {},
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

  const aliceGlobal = policy.bindings({ kind: 'workfollow-user', id: 'alice' }).find((b) => b.resource.kind === 'global');
  assert.equal(aliceGlobal.condition({ action: 'session/create', resource: { kind: 'global' }, args: { request: { cwd: '/etc' } } }).kind, 'deny');
  assert.equal(aliceGlobal.condition({ action: 'session/create', resource: { kind: 'global' }, args: { request: { workspaceId: 'ws-master' } } }).kind, 'allow');
});
