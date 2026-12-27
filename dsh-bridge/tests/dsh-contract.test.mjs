import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import {
  adminPolicy, classifyRpc, isPrivacyScoped, referencesPrivateResource,
  MEMBER_CHAT_TOOLS, ADMIN_CHAT_TOOLS, PATROL_ALLOWED_TOOLS,
} from '../workfollow-authz.mjs';

const root = resolve(process.env.DSH_PACKAGE_ROOT ||
  resolve(import.meta.dirname, '../../.runtime-cache/workfollow-dsh-local/runtime/node_modules/@deepseek-ai/dsh'));
const modules = new Map();
for (const parent of [dirname(root), resolve(root, 'node_modules/@deepseek-ai')]) {
  if (!existsSync(parent)) continue;
  for (const id of readdirSync(parent)) {
    if (id.startsWith('dsh-')) modules.set(id, resolve(parent, id, 'lib'));
  }
}

test('installed DSH host RPCs have an explicit privacy boundary', async t => {
  const pkg = JSON.parse(readFileSync(resolve(root, 'package.json'), 'utf8'));
  assert.equal(pkg.name, '@deepseek-ai/dsh');
  const endpoints = [];
  for (const dir of modules.values()) {
    const path = resolve(dir, 'typert.host.js');
    if (!existsSync(path)) continue;
    const { TYPERT } = await import(pathToFileURL(path).href);
    endpoints.push(...TYPERT.invocations);
  }
  const policy = adminPolicy(endpoints);
  const groups = { private: [], member: [], system: [] };
  const missing = [];
  for (const definition of endpoints) {
    const { namespace, method } = definition;
    assert(namespace && method);
    const action = namespace + '/' + method;
    const category = classifyRpc(definition);
    groups[category].push(action);
    if (referencesPrivateResource(definition) && !isPrivacyScoped(namespace, method)) missing.push(action);
    if (category === 'private') assert(policy.scoped.has(action), action);
    else assert(policy.actions.includes(action), action);
  }
  t.diagnostic(pkg.version + ' ' + Object.entries(groups).map(([k, v]) => k + '=' + v.length).join(' '));
  assert.deepEqual(missing, [], 'review new scoped actions: ' + missing.join(', '));
  assert(groups.private.includes('session/page') && groups.member.includes('llm/listProviders'));
  for (const action of ['settings/describe', 'schedule/list', 'workspace/create', 'credentials/describe']) {
    assert(groups.system.includes(action), action);
  }
  assert(!policy.actions.includes('session/page'));
});

test('installed native tools never expand the member or patrol policy implicitly', t => {
  const native = new Set();
  for (const [id, dir] of modules) {
    if (!id.startsWith('dsh-tool-') || !existsSync(dir)) continue;
    for (const file of readdirSync(dir).filter(file => file.endsWith('.js'))) {
      const source = readFileSync(resolve(dir, file), 'utf8');
      for (const match of source.matchAll(/\b(?:name:|[A-Z_]*TOOL_NAME\s*=)\s*["']([a-z_][a-z0-9_]*)["']/gu)) native.add(match[1]);
    }
  }
  const safe = ['read', 'glob', 'grep', 'skill', 'todo_write', 'ask_user_question', 'present'];
  for (const tool of [...safe, 'bash', 'pwsh', 'write', 'edit', 'apply_patch', 'schedule_create']) {
    assert(native.has(tool), 'missing native tool: ' + tool);
    assert(ADMIN_CHAT_TOOLS.has(tool), tool);
  }
  assert.deepEqual([...MEMBER_CHAT_TOOLS].filter(tool => !tool.startsWith('wf_')).sort(), safe.sort());
  assert.deepEqual([...PATROL_ALLOWED_TOOLS].filter(tool => !tool.startsWith('wf_')).sort(), ['read', 'skill', 'todo_write']);
  assert.equal([...MEMBER_CHAT_TOOLS].filter(x => x.startsWith('wf_diag_')).length, 6);
  assert.deepEqual([...PATROL_ALLOWED_TOOLS].filter(x => x.startsWith('wf_diag_')).sort(), ['wf_diag_describe_db', 'wf_diag_query_db']);
  assert.equal([...MEMBER_CHAT_TOOLS].filter(x => x.startsWith('wf_git_')).length, 6);
  assert(!PATROL_ALLOWED_TOOLS.has('wf_git_use_branch'));
  const patchYml = readFileSync(resolve(import.meta.dirname, '../workfollow-dsh.patch.yml'), 'utf8');
  assert.match(patchYml, /name:\s*['"]@deepseek-ai\/dsh-tool-todo['"][\s\S]{0,120}allowParallelInProgress:\s*(?:true|false)/);
  assert.match(patchYml, /@deepseek-ai\/dsh-compaction-basic/);
  assert.match(patchYml, /@deepseek-ai\/dsh-compaction-tool-result-pruner/);
  t.diagnostic('Native tools outside member policy: ' + [...native].filter(x => !MEMBER_CHAT_TOOLS.has(x)).sort().join(', '));
});
