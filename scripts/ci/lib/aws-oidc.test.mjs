// scripts/ci/lib/aws-oidc.mjs のテスト。aws CLI を使わず fetch だけで STS を呼ぶ。
// Run: node --test scripts/ci/lib/aws-oidc.test.mjs
import assert from 'node:assert/strict';
import { test } from 'node:test';

import { AWS_FETCH_TIMEOUT_MS, assumeRoleWithOidc } from './aws-oidc.mjs';

const STS_XML = `<AssumeRoleWithWebIdentityResponse><AssumeRoleWithWebIdentityResult><Credentials>
<AccessKeyId>AKIA_X</AccessKeyId><SecretAccessKey>SECRET_X</SecretAccessKey><SessionToken>SESSION_X</SessionToken>
<Expiration>2026-12-08T01:00:00Z</Expiration></Credentials></AssumeRoleWithWebIdentityResult></AssumeRoleWithWebIdentityResponse>`;

function setup({ sts = { ok: true, status: 200, body: STS_XML } } = {}) {
  const out = [];
  const requests = [];
  const env = {
    ACTIONS_ID_TOKEN_REQUEST_URL: 'https://oidc.example/?x=1',
    ACTIONS_ID_TOKEN_REQUEST_TOKEN: 'bearer-secret',
  };
  const fetchFn = async (url, init = {}) => {
    requests.push({ url: String(url), init, maskedSoFar: out.join('') });
    if (String(url).startsWith('https://oidc.example/'))
      return {
        ok: true,
        status: 200,
        json: async () => ({ value: 'JWT-SECRET' }),
      };
    return { ok: sts.ok, status: sts.status, text: async () => sts.body };
  };
  return { out, requests, env, fetchFn, write: t => out.push(t) };
}

const args = s => ({
  roleArn: `arn:aws:iam::${'4'.repeat(12)}:role/r`,
  sessionName: 'sess-1',
  durationSeconds: 3600,
  region: 'ap-northeast-1',
  env: s.env,
  fetchFn: s.fetchFn,
  write: s.write,
});

test('OIDC の JWT で STS の AssumeRoleWithWebIdentity を POST し、資格情報を返す', async () => {
  const s = setup();
  const creds = await assumeRoleWithOidc(args(s));
  assert.deepEqual(creds, {
    accessKeyId: 'AKIA_X',
    secretAccessKey: 'SECRET_X',
    sessionToken: 'SESSION_X',
  });
  assert.equal(
    s.requests[0].url,
    'https://oidc.example/?x=1&audience=sts.amazonaws.com'
  );
  const sts = s.requests[1];
  assert.equal(sts.url, 'https://sts.ap-northeast-1.amazonaws.com/');
  assert.equal(sts.init.method, 'POST');
  const body = new URLSearchParams(sts.init.body);
  assert.equal(body.get('Action'), 'AssumeRoleWithWebIdentity');
  assert.equal(body.get('Version'), '2011-06-15');
  assert.equal(body.get('RoleArn'), `arn:aws:iam::${'4'.repeat(12)}:role/r`);
  assert.equal(body.get('RoleSessionName'), 'sess-1');
  assert.equal(body.get('WebIdentityToken'), 'JWT-SECRET');
  assert.equal(body.get('DurationSeconds'), '3600');
});

test('JWT は STS を呼ぶ前に、秘密鍵とセッショントークンは返す前に mask する', async () => {
  const s = setup();
  await assumeRoleWithOidc(args(s));
  assert.match(s.requests[1].maskedSoFar, /::add-mask::JWT-SECRET\n/);
  const printed = s.out.join('');
  assert.match(printed, /::add-mask::SECRET_X\n/);
  assert.match(printed, /::add-mask::SESSION_X\n/);
});

test('STS が失敗したら status だけを持つ例外にし、JWT や応答本文を含めない', async () => {
  const s = setup({
    sts: { ok: false, status: 403, body: '<Error>JWT-SECRET denied</Error>' },
  });
  await assert.rejects(assumeRoleWithOidc(args(s)), e => {
    assert.doesNotMatch(String(e.message), /JWT-SECRET|denied/);
    assert.equal(e.status, 403);
    return true;
  });
});

test('資格情報が欠けた応答は拒否する', async () => {
  const s = setup({
    sts: {
      ok: true,
      status: 200,
      body: STS_XML.replace('<SessionToken>SESSION_X</SessionToken>', ''),
    },
  });
  await assert.rejects(assumeRoleWithOidc(args(s)), /no credentials/);
});

test('OIDC の env が無ければ拒否する（id-token: write 漏れ）', async () => {
  const s = setup();
  delete s.env.ACTIONS_ID_TOKEN_REQUEST_TOKEN;
  await assert.rejects(assumeRoleWithOidc(args(s)), /id-token/);
});

test('OIDC と STS の fetch に 15 秒の中断シグナルを渡す', async () => {
  const s = setup();
  await assumeRoleWithOidc(args(s));
  assert.equal(AWS_FETCH_TIMEOUT_MS, 15_000);
  assert.equal(s.requests.length, 2);
  for (const r of s.requests)
    assert.ok(r.init.signal instanceof AbortSignal, r.url);
});

for (const stage of ['oidc', 'sts']) {
  test(`${stage} の fetch が中断（タイムアウト）したら固定の文言で拒否する`, async () => {
    const s = setup();
    const inner = s.fetchFn;
    s.fetchFn = async (url, init) => {
      const isOidc = String(url).startsWith('https://oidc.example/');
      if ((stage === 'oidc') === isOidc)
        throw new DOMException('JWT-SECRET timeout', 'TimeoutError');
      return inner(url, init);
    };
    await assert.rejects(assumeRoleWithOidc(args(s)), e => {
      assert.match(e.message, /failed \(network\)$/);
      assert.doesNotMatch(e.message, /JWT-SECRET/);
      return true;
    });
  });
}
