import assert from 'node:assert/strict';
import test from 'node:test';
import { createConcurrencyPools } from '../workfollow-concurrency.mjs';

const member = (userId) => ({ userId, role: 'NORMAL', envCode: 'SITA' });
const admin = (userId) => ({ userId, role: 'ROOT', envCode: 'SITA' });

function fixture(t, overrides = {}) {
  const limits = { maxConcurrent: 2, adminReservedConcurrent: 1, maxPerUser: 1, maxQueueSize: 2, queueWaitTimeoutMs: 1000, ...overrides };
  const running = new Map();
  const pools = createConcurrencyPools({ limits, runningSessions: () => running, isRunning: (id) => running.has(id) });
  t.after(() => pools.close());

  function ask(record, id = record.userId, signal = new AbortController().signal, isAdmin = () => record.role === 'ROOT') {
    return pools.acquire(record, id, signal, isAdmin);
  }

  function start(record, id = record.userId, slot = ask(record, id)) {
    assert.equal(slot.ok, true);
    running.set(id, record);
    pools.agentStatus(id, 'running');
    slot.release(true);
  }

  function end(id) {
    running.delete(id);
    pools.agentStatus(id, 'idle');
  }

  return { ask, start, end, limits, pools, load: pools.load };
}

test('an administrator prefers the standard pool and a pending admission counts once', (t) => {
  const { ask, start, end, load } = fixture(t);
  const owner = admin('owner');
  const slot = ask(owner);
  assert.equal(load().standard_running, 1);
  assert.equal(load().admin_running, 0);
  start(owner, owner.userId, slot);
  assert.equal(load().running, 1);
  assert.equal(load().active_users[0].pool, 'standard');
  end(owner.userId);
  assert.equal(load().running, 0);
});

test('the standard queue advances in FIFO order while the reserved pool stays occupied', async (t) => {
  const { ask, start, end, load } = fixture(t);
  const [first, second, third, fourth] = ['a', 'b', 'c', 'd'].map(member);
  start(first);
  start(second);
  const cSlot = ask(third);
  const dSlot = ask(fourth);
  assert.equal(load().queued, 2);
  assert.deepEqual(load().queued_users.map((user) => user.user_id), ['c', 'd']);
  const owner = admin('owner');
  start(owner);
  assert.equal(load().admin_running, 1);
  assert.equal(load().standard_running, 2);
  end(first.userId);
  const granted = await cSlot;
  assert.equal(load().queued, 1);
  assert.equal(load().standard_running, 2);
  assert.equal(load().active_users.find((user) => user.user_id === 'c').pool, 'standard');
  assert.equal(load().active_users.find((user) => user.user_id === owner.userId).pool, 'admin');
  start(third, third.userId, granted);
  end(second.userId);
  start(fourth, fourth.userId, await dSlot);
  assert.equal(load().queued, 0);
});

test('hot changes drain occupied seats and wake administrators ahead of the ordinary queue', async (t) => {
  const { ask, start, end, load, limits, pools } = fixture(t, { maxConcurrent: 1 });
  const owner = admin('first-root');
  const secondRoot = admin('second-root');
  const thirdRoot = admin('third-root');
  start(member('active'));
  start(owner);
  limits.adminReservedConcurrent = 0;
  pools.wakeWaiters();
  const standard = ask(member('waiting'));
  const root = ask(secondRoot);
  assert.equal(load().admin_running, 1);
  assert.equal(load().admin_queued, 1);
  end('active');
  start(secondRoot, secondRoot.userId, await root);
  assert.equal(load().standard_queued, 1);
  assert.equal(load().active_users.find((user) => user.user_id === secondRoot.userId).pool, 'standard');
  const another = ask(thirdRoot);
  limits.adminReservedConcurrent = 2;
  pools.wakeWaiters();
  start(thirdRoot, thirdRoot.userId, await another);
  assert.equal(load().admin_running, 2);
  end(secondRoot.userId);
  start(member('waiting'), 'waiting', await standard);
  assert.equal(load().standard_queued, 0);
});

test('per-user limits count both pools and cancelled entrants release their queue slot', async (t) => {
  const { ask, start, end, load } = fixture(t, { maxConcurrent: 1, maxPerUser: 2, maxQueueSize: 1 });
  const owner = admin('owner');
  start(owner, 'shared');
  start(owner, 'reserved');
  assert.equal(ask(owner, 'extra').error.code, 'workfollow/user-busy');
  assert.equal(ask(owner, 'reserved').ok, true);
  const controller = new AbortController();
  const waiting = ask(member('cancelled'), 'cancelled', controller.signal);
  const nextAdmin = ask(admin('waiting-admin'));
  assert.equal(load().standard_queued, 1);
  assert.equal(load().admin_queued, 1);
  controller.abort();
  assert.equal((await waiting).error.code, 'workfollow/cancelled');
  assert.equal(load().standard_queued, 0);
  end('reserved');
  start(admin('waiting-admin'), 'waiting-admin', await nextAdmin);
  assert.equal(load().admin_running, 1);
});

test('a rejected prompt returns the reserved seat and the current role controls admission', async (t) => {
  const { ask, start, load } = fixture(t, { maxConcurrent: 1 });
  start(member('active'));
  const slot = ask(admin('rejected'));
  assert.equal(load().admin_running, 1);
  slot.release(false);
  assert.equal(load().admin_running, 0);
  const controller = new AbortController();
  const former = ask(admin('former-root'), 'former', controller.signal, () => false);
  assert.equal(load().standard_queued, 1);
  assert.equal(load().admin_queued, 0);
  assert.equal(load().admin_running, 0);
  controller.abort();
  assert.equal((await former).error.code, 'workfollow/cancelled');
});

test('queued tasks preserve earlier waiters when new tasks arrive, cancel, or skip ineligible heads', async (t) => {
  const events = [];
  const limits = { maxConcurrent: 1, adminReservedConcurrent: 0, maxPerUser: 1, maxQueueSize: 5, queueWaitTimeoutMs: 5000 };
  const running = new Map();
  const pools = createConcurrencyPools({
    limits,
    runningSessions: () => running,
    isRunning: (id) => running.has(id),
    onEvent: (event, details) => events.push({ event, ...details }),
  });
  t.after(() => pools.close());

  const start = (record, id, slot) => {
    assert.equal(slot.ok, true);
    running.set(id, record);
    pools.agentStatus(id, 'running');
    slot.release(true);
  };
  const end = (id) => {
    running.delete(id);
    pools.agentStatus(id, 'idle');
  };

  // A running, B queues, then C queues, then D queues — B must stay at head and run first.
  const a = member('a');
  const b = member('b');
  const c = member('c');
  const d = member('d');
  start(a, 's-a', pools.acquire(a, 's-a', new AbortController().signal, () => false));
  const cB = new AbortController();
  const cC = new AbortController();
  const cD = new AbortController();
  const pB = pools.acquire(b, 's-b', cB.signal, () => false);
  const pC = pools.acquire(c, 's-c', cC.signal, () => false);
  const pD = pools.acquire(d, 's-d', cD.signal, () => false);
  assert.deepEqual(pools.load().queued_users.map((u) => u.user_id), ['b', 'c', 'd']);

  // Cancelling C removes only C; B and D remain intact.
  cC.abort();
  assert.equal((await pC).error.code, 'workfollow/cancelled');
  assert.deepEqual(pools.load().queued_users.map((u) => u.user_id), ['b', 'd']);

  // A finishes -> B runs; aborting B's controller after admission must NOT evict D.
  end('s-a');
  const slotB = await pB;
  cB.abort();
  assert.deepEqual(pools.load().queued_users.map((u) => u.user_id), ['d']);
  start(b, 's-b', slotB);
  end('s-b');
  const slotD = await pD;
  assert.equal(slotD.ok, true);
  start(d, 's-d', slotD);
  end('s-d');
  assert.equal(pools.load().queued, 0);
  assert(events.some((e) => e.event === 'enqueue' && e.userId === 'b'));
  assert(events.some((e) => e.event === 'admit' && e.userId === 'b'));
  assert(events.some((e) => e.event === 'cancelled' && e.userId === 'c'));
  assert(events.some((e) => e.event === 'admit' && e.userId === 'd'));
});
