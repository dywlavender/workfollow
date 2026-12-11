import assert from 'node:assert/strict';
import { closeSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, utimesSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { canAccessSession } from '../workfollow-dsh-privacy.mjs';
import { createFileFence, createUserFiles } from '../workfollow-user-files.mjs';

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
