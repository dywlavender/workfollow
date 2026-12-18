import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { createDiagnosticsService, DIAGNOSTIC_TOOLS, registerDiagnosticsTools } from '../workfollow-diagnostics.mjs';
import { runPatrolWorker } from '../workfollow-patrol-tools.mjs';
import { createFileFence } from '../workfollow-user-files.mjs';

function makeStubDiagnosticsScript(root) {
  const script = join(root, 'diagnostics.py');
  writeFileSync(script, [
    'import json, os, sys',
    'args = sys.argv[1:]',
    'cmd_idx = args.index("--env") + 2',
    'cmd = args[cmd_idx]',
    'rest = args[cmd_idx + 1:]',
    'if "--source=missing" in rest:',
    '    sys.stderr.write("Knowledge base rejected: requires paramiko")',
    '    sys.exit(2)',
    'if cmd in ("list-log-sources", "list-log-files", "read-log-lines"):',
    '    print(json.dumps({"status": "log_applications_listed", "args": rest, "token": os.environ.get("DIAG_TEST_TOKEN"), "leaked": os.environ.get("WORKFOLLOW_DSH_INTERNAL_TOKEN")}))',
    'elif cmd == "search-logs":',
    '    if "--source=broken" in rest:',
    '        print(json.dumps({"status": "log_sources_partial", "events": [{"line": 1}], "args": rest}))',
    '        sys.exit(1)',
    '    print(json.dumps({"status": "log_sources_searched", "events": [], "args": rest}))',
    'elif cmd == "describe-db":',
    '    print(json.dumps({"status": "db_described", "tables": ["applications"], "args": rest}))',
    'elif cmd == "query-db":',
    '    body = json.loads(sys.stdin.read() or "{}")',
    '    if "DELETE" in body.get("sql", "").upper():',
    '        sys.stderr.write("Knowledge base rejected: Only SELECT queries are allowed\\n")',
    '        sys.exit(2)',
    '    print(json.dumps({"status": "db_queried", "sql": body.get("sql"), "params": body.get("params"), "args": rest}))',
    'else:',
    '    sys.stderr.write("Knowledge base rejected: unknown command\\n")',
    '    sys.exit(2)',
  ].join('\n'));
  return script;
}

test('diagnostics tools run read-only log/db subcommands, handle partial search results, and strip bridge secrets', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'workfollow-diag-test-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const script = makeStubDiagnosticsScript(root);
  const envFile = join(root, 'kb-env.json');
  writeFileSync(envFile, '{}', { mode: 0o600 });
  const prevSecret = process.env.WORKFOLLOW_DSH_INTERNAL_TOKEN;
  process.env.WORKFOLLOW_DSH_INTERNAL_TOKEN = 'super-secret-token-should-not-leak';
  t.after(() => {
    if (prevSecret === undefined) delete process.env.WORKFOLLOW_DSH_INTERNAL_TOKEN;
    else process.env.WORKFOLLOW_DSH_INTERNAL_TOKEN = prevSecret;
  });

  const service = createDiagnosticsService({
    configPath: join(root, 'bridge.json'),
    diagnostics: {
      script_path: script,
      env_file: envFile,
      extra_env: { DIAG_TEST_TOKEN: 'ok-token', WORKFOLLOW_FAKE: 'blocked' },
    },
  });
  const scope = { sessionId: 's1', envCode: 'MASTER', root };

  const listed = await service.wf_diag_list_log_sources(scope, { system: 'pay', application: 'pay-api' });
  assert.equal(listed.status, 'log_applications_listed');
  assert.equal(listed.token, 'ok-token');
  assert.equal(listed.leaked, null);
  assert.deepEqual(listed.args, ['--system=pay', '--application=pay-api']);

  const partial = await service.wf_diag_search_logs(scope, {
    application: 'pay-api',
    sources: ['node-a', 'broken'],
    keyword: '-leading-dash-trace', ignore_case: true, before_lines: 0,
  });
  assert.equal(partial.partial_failure, true);
  assert(partial.args.includes('--ignore-case'));
  assert(partial.args.includes('--keyword=-leading-dash-trace'));
  assert(partial.args.includes('--before-lines=0'));
  const node = { application: 'pay-api', source: 'node-a' };
  assert((await service.wf_diag_list_log_files(scope, { ...node, file_pattern: '*.log' })).args.includes('--file-pattern=*.log'));
  assert((await service.wf_diag_read_log_lines(scope, { ...node, file: 'a.log', tail_lines: 10 })).args.includes('--tail-lines=10'));
  await assert.rejects(service.wf_diag_read_log_lines(scope, { ...node, file: '../a.log' }), /格式无效/);
  const described = await service.wf_diag_describe_db(scope, {
    application: 'pay-api', environment: 'uat', schema: 'APP', table: 'APPLICATIONS',
  });
  assert.equal(described.status, 'db_described');
  assert(described.args.includes('--schema=APP'));
  assert(described.args.includes('--table=APPLICATIONS'));

  const queried = await service.wf_diag_query_db(scope, {
    application: 'pay-api',
    environment: 'uat',
    sql: 'SELECT status FROM applications WHERE id = :id',
    params: { id: 'A-1' },
    limit: 10,
  });
  assert.equal(queried.status, 'db_queried');
  assert.deepEqual(queried.params, { id: 'A-1' });

  await assert.rejects(
    () => service.wf_diag_query_db(scope, { application: 'pay-api', environment: 'uat', sql: 'DELETE FROM t' }),
    /Only SELECT queries are allowed/,
  );

  await assert.rejects(service.wf_diag_list_log_files(scope, { ...node, source: 'missing' }), /需要安装 paramiko/);
  const search = { application: 'app', sources: ['a'], keyword: 'test' };
  for (const invalid of [{ application: '--evil' }, { transport: 'sftp' }, { after_lines: 51 }, { keyword: 'x\n' }]) {
    await assert.rejects(service.wf_diag_search_logs(scope, { ...search, ...invalid }));
  }
});

test('kb-env.json and .kb-local are blocked by fileFence while registerDiagnosticsTools enforces scope', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'workfollow-diag-fence-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const ws = join(root, 'MASTER');
  const home = join(root, '.dsh-home');
  mkdirSync(join(ws, '.kb-local'), { recursive: true });
  mkdirSync(home, { recursive: true });
  writeFileSync(join(ws, 'kb-env.json'), '{"secret":true}');
  writeFileSync(join(ws, '.kb-local', 'events.jsonl'), '{}');
  chmodSync(join(ws, 'kb-env.json'), 0o600);

  const fence = createFileFence({
    home,
    stateDir: home,
    skillDirs: [],
    configPath: join(root, 'bridge.json'),
    environments: { MASTER: { code: 'MASTER', path: ws } },
  });
  const alice = { userId: 'alice', envCode: 'MASTER', isScheduled: false };
  assert.equal(fence.resolveRead(alice, 'kb-env.json'), undefined);
  assert.equal(fence.resolveRead(alice, '.kb-local/events.jsonl'), undefined);

  const registered = new Map();
  const dispose = registerDiagnosticsTools(
    { tools: { register: (tool) => { registered.set(tool.name, tool); return () => registered.delete(tool.name); } } },
    createDiagnosticsService({ configPath: join(root, 'bridge.json'), diagnostics: { enabled: false } }),
    (exec) => (exec.allowed ? { sessionId: 's1', envCode: 'MASTER', root: ws } : undefined),
  );
  assert.deepEqual([...registered.keys()], [...DIAGNOSTIC_TOOLS]);
  assert.equal(registered.size, 6);
  for (const tool of registered.values()) await assert.rejects(() => tool.execute({}, { allowed: false }), /无法执行/);
  await assert.rejects(() => registered.get('wf_diag_list_log_sources').execute({}, { allowed: true }), /关闭/);
  dispose();
  assert.equal(registered.size, 0);
});

test('metadata queries cache within TTL, coalesce concurrent calls, and invalidate when kb-env.json changes', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'wf-diag-cache-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const envFile = join(root, 'kb-env.json');
  writeFileSync(envFile, JSON.stringify({ system: 'demo', rev: 1 }));
  const counterFile = join(root, 'runs.txt');
  const scriptPath = join(root, 'diagnostics.py');
  writeFileSync(scriptPath, `
import json, pathlib, sys, time
counter = pathlib.Path(${JSON.stringify(counterFile)})
count = len(counter.read_text().splitlines()) + 1 if counter.exists() else 1
counter.write_text((counter.read_text() if counter.exists() else "") + f"run-{count}\\n")
time.sleep(0.05)
print(json.dumps({"run": count, "cmd": sys.argv[3]}))
`);

  const service = createDiagnosticsService({
    configPath: join(root, 'bridge.json'),
    diagnostics: {
      script_path: scriptPath,
      env_file: envFile,
      metadata_cache_ttl_seconds: 60,
      max_concurrent: 2,
    },
  });
  const scope = { sessionId: 's1', envCode: 'MASTER', root };

  // Two concurrent calls coalesce into one subprocess invocation.
  const [a, b] = await Promise.all([
    service.wf_diag_list_log_sources(scope, {}),
    service.wf_diag_list_log_sources(scope, {}),
  ]);
  assert.equal(a.run, 1);
  assert.equal(b.run, 1);

  // Subsequent call hits cache without running Python again.
  a.run = 999; // Ensure returned value is cloned, not shared reference.
  const c = await service.wf_diag_list_log_sources(scope, {});
  assert.equal(c.run, 1);

  // Updating kb-env.json (size/mtime change) invalidates cache immediately.
  writeFileSync(envFile, JSON.stringify({ system: 'demo', rev: 2, updated: true }));
  const d = await service.wf_diag_list_log_sources(scope, {});
  assert.equal(d.run, 2);
});

test('diagnostic subprocesses enforce max_concurrent and release queued slots on abort', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'wf-diag-conc-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const envFile = join(root, 'kb-env.json');
  writeFileSync(envFile, JSON.stringify({ system: 'demo' }));
  const activeFile = join(root, 'active.log');
  const scriptPath = join(root, 'diagnostics.py');
  writeFileSync(scriptPath, `
import json, pathlib, sys, time
log = pathlib.Path(${JSON.stringify(activeFile)})
with log.open("a", encoding="utf-8") as fh:
    fh.write("start\\n")
time.sleep(0.15)
with log.open("a", encoding="utf-8") as fh:
    fh.write("end\\n")
print(json.dumps({"ok": True}))
`);

  const service = createDiagnosticsService({
    configPath: join(root, 'bridge.json'),
    diagnostics: {
      script_path: scriptPath,
      env_file: envFile,
      max_concurrent: 1,
      max_queue_size: 4,
      metadata_cache_ttl_seconds: 0,
    },
  });
  const scope = { sessionId: 's1', envCode: 'MASTER', root };
  const abortCtrl = new AbortController();

  const p1 = service.wf_diag_query_db(scope, { application: 'app', environment: 'UAT', sql: 'SELECT 1 FROM dual' });
  const p2 = service.wf_diag_query_db(scope, { application: 'app', environment: 'UAT', sql: 'SELECT 1 FROM dual' }, abortCtrl.signal);
  const p3 = service.wf_diag_query_db(scope, { application: 'app', environment: 'UAT', sql: 'SELECT 1 FROM dual' });

  abortCtrl.abort();
  await assert.rejects(() => p2, /取消/);
  const [r1, r3] = await Promise.all([p1, p3]);
  assert.equal(r1.ok, true);
  assert.equal(r3.ok, true);

  // With max_concurrent=1, runs must never overlap (start -> end -> start -> end).
  const events = readFileSync(activeFile, 'utf8').trim().split('\n');
  assert.deepEqual(events, ['start', 'end', 'start', 'end']);
});

test('runPatrolWorker logs rolling 4 KiB stderr tail when worker crashes without IPC result', async (t) => {
  const root = mkdtempSync(join(tmpdir(), 'wf-patrol-stderr-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));

  const workerEntry = join(root, 'crash-worker.mjs');
  writeFileSync(workerEntry, `
process.stderr.write('A'.repeat(5000) + 'TAIL_MARKER_123\\n');
process.exit(17);
`);

  const logged = [];
  const logger = {
    error: (...parts) => logged.push(parts.join(' ')),
    warn: (...parts) => logged.push(parts.join(' ')),
  };

  await assert.rejects(
    () => runPatrolWorker('wf_sync_and_diff', {}, { id: 's1', cwd: root }, undefined, { entry: workerEntry, logger }),
    /code=17.*详情见桥接服务日志/,
  );
  assert.equal(logged.length, 1);
  assert.match(logged[0], /TAIL_MARKER_123/);
  assert(Buffer.byteLength(logged[0], 'utf8') < 4500);
});
