import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { createDiagnosticsService, DIAGNOSTIC_TOOLS, registerDiagnosticsTools } from '../workfollow-diagnostics.mjs';
import { createFileFence } from '../workfollow-user-files.mjs';

function makeStubDiagnosticsScript(root) {
  const script = join(root, 'diagnostics.py');
  writeFileSync(script, [
    'import json, os, sys',
    'args = sys.argv[1:]',
    'cmd_idx = args.index("--env") + 2',
    'cmd = args[cmd_idx]',
    'rest = args[cmd_idx + 1:]',
    'if cmd == "list-log-sources":',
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
    start: '2026-12-11T10:00:00+08:00',
    end: '2026-12-11T10:30:00+08:00',
    trace_id: '-leading-dash-trace',
    transport: 'sftp',
    levels: ['info', 'ERROR'],
    limit: 20,
  });
  assert.equal(partial.status, 'log_sources_partial');
  assert.equal(partial.partial_failure, true);
  assert(partial.args.includes('--sftp'));
  assert(partial.args.includes('--trace-id=-leading-dash-trace'));
  assert(partial.args.includes('--level=INFO'));
  assert(partial.args.includes('--level=ERROR'));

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

  // Input validation rejects unsafe flags/values.
  await assert.rejects(
    () => service.wf_diag_search_logs(scope, {
      application: '--evil', sources: ['a'], start: '2026-12-11T10:00:00+08:00', end: '2026-12-11T10:30:00+08:00',
    }),
    /格式无效/,
  );
  await assert.rejects(
    () => service.wf_diag_search_logs(scope, {
      application: 'pay-api', sources: ['a'], start: '2026-12-11T10:00:00+08:00', end: '2026-12-11T10:30:00+08:00',
      transport: 'sftp', receipt_id: 'a'.repeat(64),
    }),
    /receipt_id/,
  );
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
  await assert.rejects(() => registered.get('wf_diag_list_log_sources').execute({}, { allowed: false }), /无法执行/);
  await assert.rejects(() => registered.get('wf_diag_list_log_sources').execute({}, { allowed: true }), /关闭/);
  dispose();
  assert.equal(registered.size, 0);
});
