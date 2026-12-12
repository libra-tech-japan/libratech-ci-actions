/**
 * scripts/ci-runner/lockfile-drift.mjs のユニットテスト。
 *
 * 実行: node --test scripts/ci-runner/lockfile-drift.test.mjs
 */
import assert from 'node:assert/strict';
import { test } from 'node:test';

import { buildDriftPayload, decideLockfileDrift } from './lockfile-drift.mjs';

const HOUR = 3600;
const NOW = 1_800_000_000;

test('一致していれば通知しない（経過時間によらない）', () => {
  const r = decideLockfileDrift({
    bakedSha: 'aaa',
    repoSha: 'aaa',
    lockfileChangedAt: NOW - 100 * HOUR,
    now: NOW,
  });
  assert.equal(r.notify, false);
  assert.equal(r.drift, false);
});

test('36 時間未満の不一致は通知しない（35 時間は通知しない）', () => {
  const r = decideLockfileDrift({
    bakedSha: 'aaa',
    repoSha: 'bbb',
    lockfileChangedAt: NOW - 35 * HOUR,
    now: NOW,
  });
  assert.equal(r.drift, true);
  assert.equal(r.notify, false);
});

test('36 時間以上の不一致は通知する（ちょうど 36 時間を含む）', () => {
  for (const hours of [36, 50]) {
    const r = decideLockfileDrift({
      bakedSha: 'aaa',
      repoSha: 'bbb',
      lockfileChangedAt: NOW - hours * HOUR,
      now: NOW,
    });
    assert.equal(r.notify, true, `${hours}h`);
    assert.equal(r.ageHours, hours);
  }
});

test('焼き込み lockfile が無い（bakedSha 空）・起点不明は通知しない', () => {
  for (const input of [
    { bakedSha: '', repoSha: 'bbb', lockfileChangedAt: NOW - 48 * HOUR },
    { bakedSha: 'aaa', repoSha: 'bbb', lockfileChangedAt: Number.NaN },
  ]) {
    assert.equal(decideLockfileDrift({ ...input, now: NOW }).notify, false);
  }
});

test('payload は経過時間・sha・再ビルド導線・run URL を載せ、mrkdwn をエスケープする', () => {
  const p = buildDriftPayload({
    ageHours: 30,
    bakedSha: 'aaa',
    repoSha: 'bbb',
    repo: 'o/r',
    serverUrl: 'https://github.com',
    runUrl: 'https://github.com/o/r/actions/runs/1?a=1&b=<2>',
  });
  assert.match(p.text, /30 時間/);
  assert.match(p.text, /aaa/);
  assert.match(p.text, /bbb/);
  assert.match(
    p.text,
    /https:\/\/github\.com\/o\/r\/actions\/workflows\/runner-image\.yaml/
  );
  assert.match(p.text, /&amp;b=&lt;2&gt;/);
});
