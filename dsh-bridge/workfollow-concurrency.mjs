function unavailable(code, message) {
  return { ok: false, error: { code: `workfollow/${code}`, message, details: {} } };
}

function cancelled() {
  return unavailable('cancelled', '请求已取消。');
}

function participant(record, pool) {
  return {
    user_id: record?.userId ?? '__unassigned__',
    env_code: record?.envCode ?? null,
    kind: record?.isScheduled ? 'schedule' : 'user',
    pool,
  };
}

function summarizeParticipants(participants) {
  const groups = new Map();
  for (const item of participants) {
    const key = JSON.stringify([item.pool, item.user_id, item.kind === 'schedule' ? item.env_code : null]);
    if (!groups.has(key)) groups.set(key, { ...item, environments: new Set(), count: 0 });
    const group = groups.get(key);
    group.count++;
    if (item.env_code) group.environments.add(item.env_code);
  }
  return [...groups.values()].map(({ environments, ...item }) => ({
    ...item, env_code: [...environments].join(' / ') || null,
  }));
}

export function createConcurrencyPools({ limits, runningSessions, isRunning, onEvent }) {
  const sessionPools = new Map();
  const pendingAdmissions = new Map();
  const queues = { standard: [], admin: [] };

  function emit(event, details) {
    try {
      onEvent?.(event, details);
    } catch {
      // Never let diagnostics logging disrupt queue scheduling.
    }
  }

  function snapshot() {
    const active = new Map();
    for (const [id, record] of runningSessions()) {
      // Native patrol sessions start outside the chat RPC and count in the standard pool.
      if (!sessionPools.has(id)) sessionPools.set(id, 'standard');
      active.set(id, participant(record, sessionPools.get(id)));
    }
    for (const [id, { record, pool }] of pendingAdmissions) {
      if (!active.has(id)) active.set(id, participant(record, pool));
    }
    for (const id of sessionPools.keys()) {
      if (!active.has(id)) sessionPools.delete(id);
    }
    const occupancy = { standard: 0, admin: 0 };
    const byUser = new Map();
    for (const { pool, user_id } of active.values()) {
      occupancy[pool]++;
      byUser.set(user_id, (byUser.get(user_id) ?? 0) + 1);
    }
    return { active, occupancy, byUser };
  }

  function clearPending(id) {
    clearTimeout(pendingAdmissions.get(id)?.timer);
    pendingAdmissions.delete(id);
  }

  function reserve(record, id, pool) {
    const admission = { record, pool, timer: undefined };
    sessionPools.set(id, pool);
    pendingAdmissions.set(id, admission);
    return { ok: true, release(accepted) {
      const settle = () => {
        // A late RPC response may refer to work that has already run and finished.
        if (pendingAdmissions.get(id) !== admission) return;
        clearPending(id);
        if (!isRunning(id)) sessionPools.delete(id);
        wakeWaiters();
      };
      if (pendingAdmissions.get(id) !== admission) return;
      if (accepted && !isRunning(id)) admission.timer = setTimeout(settle, 5000).unref();
      else settle();
    } };
  }

  function wakeWaiters() {
    if (!queues.standard.length && !queues.admin.length) return;
    const { occupancy, byUser } = snapshot();

    function nextEligible(queue) {
      for (let i = 0; i < queue.length; ) {
        const entry = queue[i];
        if (queue === queues.admin && !entry.isAdmin()) {
          queue.splice(i, 1);
          emit('role-changed', { userId: entry.record.userId, sessionId: entry.id, pool: 'admin', waitedMs: Date.now() - entry.enqueuedAt });
          entry.finish(unavailable('role-changed', '账号权限已更新，请重新发送。'));
          continue;
        }
        if ((byUser.get(entry.record.userId) ?? 0) < limits.maxPerUser) {
          return { entry, index: i };
        }
        i += 1;
      }
      return undefined;
    }

    function admit(candidate, queue, pool) {
      const { entry, index } = candidate;
      queue.splice(index, 1);
      occupancy[pool]++;
      const user = entry.record.userId;
      byUser.set(user, (byUser.get(user) ?? 0) + 1);
      emit('admit', {
        userId: user,
        sessionId: entry.id,
        pool,
        waitedMs: Date.now() - entry.enqueuedAt,
        remaining: queue.length,
      });
      entry.finish(reserve(entry.record, entry.id, pool));
    }

    while (occupancy.admin < limits.adminReservedConcurrent) {
      const candidate = nextEligible(queues.admin);
      if (!candidate) break;
      admit(candidate, queues.admin, 'admin');
    }
    while (occupancy.standard < limits.maxConcurrent) {
      const admin = nextEligible(queues.admin);
      const queue = admin ? queues.admin : queues.standard;
      const candidate = admin ?? nextEligible(queue);
      if (!candidate) break;
      admit(candidate, queue, 'standard');
    }
  }

  function acquire(record, id, signal, isAdmin) {
    if (signal.aborted) return cancelled();
    wakeWaiters();
    const { active, occupancy, byUser } = snapshot();
    if (active.has(id) && isRunning(id)) return { ok: true };

    const queued = [...queues.standard, ...queues.admin].filter((entry) => entry.record.userId === record.userId);
    if (active.has(id) || queued.some((entry) => entry.id === id) ||
        (byUser.get(record.userId) ?? 0) + queued.length >= limits.maxPerUser) {
      return unavailable('user-busy', '你当前已有进行中的提问，请等待完成或先停止后再发送。');
    }

    const admin = isAdmin();
    const poolName = admin ? 'admin' : 'standard';
    const queue = queues[poolName];
    if (!queue.length && occupancy.standard < limits.maxConcurrent) return reserve(record, id, 'standard');
    if (!queue.length && admin && occupancy.admin < limits.adminReservedConcurrent) return reserve(record, id, 'admin');
    if (queue.length >= limits.maxQueueSize) return unavailable('queue-full', '当前问答队列已满，请稍后再试。');

    return new Promise((resolveSlot) => {
      const enqueuedAt = Date.now();
      let settled = false;
      function remove(event, result) {
        if (settled) return;
        const index = queue.indexOf(entry);
        if (index >= 0) queue.splice(index, 1);
        emit(event, {
          userId: record.userId,
          sessionId: id,
          pool: poolName,
          waitedMs: Date.now() - enqueuedAt,
          remaining: queue.length,
        });
        entry.finish(result);
        wakeWaiters();
      }
      const cancel = () => remove('cancelled', cancelled());
      const timer = setTimeout(
        () => remove('timeout', unavailable('queue-timeout', '排队等待超时，请稍后重试。')),
        limits.queueWaitTimeoutMs,
      );
      const entry = {
        id,
        record,
        isAdmin,
        enqueuedAt,
        finish(result) {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          signal.removeEventListener('abort', cancel);
          resolveSlot(result);
        },
      };
      signal.addEventListener('abort', cancel, { once: true });
      queue.push(entry);
      emit('enqueue', {
        userId: record.userId,
        sessionId: id,
        pool: poolName,
        position: queue.length,
        timeoutMs: limits.queueWaitTimeoutMs,
      });
    });
  }

  function agentStatus(id, status) {
    if (status === 'running') {
      clearPending(id);
      if (!sessionPools.has(id)) sessionPools.set(id, 'standard');
      return;
    }
    if (!pendingAdmissions.has(id)) sessionPools.delete(id);
    wakeWaiters();
  }

  function load() {
    const { active, occupancy } = snapshot();
    return {
      running: occupancy.standard,
      queued: queues.standard.length,
      standard_running: occupancy.standard,
      standard_queued: queues.standard.length,
      admin_running: occupancy.admin,
      admin_queued: queues.admin.length,
      active_users: summarizeParticipants(active.values()),
      queued_users: summarizeParticipants(Object.entries(queues).flatMap(([pool, queue]) =>
        queue.map(({ record }) => participant(record, pool)))),
    };
  }

  function close() {
    for (const queue of Object.values(queues)) {
      for (const waiter of queue.splice(0)) waiter.finish(cancelled());
    }
    for (const id of pendingAdmissions.keys()) clearPending(id);
    sessionPools.clear();
  }

  return { acquire, wakeWaiters, agentStatus, load, close };
}
