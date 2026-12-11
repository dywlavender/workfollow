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
