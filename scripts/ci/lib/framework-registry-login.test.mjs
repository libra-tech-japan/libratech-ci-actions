// scripts/ci/lib/framework-registry-login.mjs のテスト。
// OIDC・STS・CodeArtifact を fetch のスタブで置き換え、2057 の資格情報を $GITHUB_ENV へ残さないことを検査する。
// aws CLI は呼ばない（Playwright のコンテナや Lambda ランナーに aws が無くても動かすため）。
// Run: node --test scripts/ci/lib/framework-registry-login.test.mjs
import assert from 'node:assert/strict';
import { readFileSync, statSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, test } from 'node:test';

import { makeTempDir, removeTempDirs } from '../../lib/test-temp-dir.mjs';
import { loginFrameworkRegistry } from './framework-registry-login.mjs';

after(() => removeTempDirs());

const ACCOUNT = '4'.repeat(12);
const ENDPOINT =
  `https://libratech-${ACCOUNT}.d.codeartifact.ap-northeast-1.amazonaws.com/npm/framework/`;
const STS_XML =
  '<R><Credentials><AccessKeyId>AKIA_ROLE</AccessKeyId><SecretAccessKey>SECRET_X</SecretAccessKey><SessionToken>SESSION_X</SessionToken></Credentials></R>';

function setup({ failOn } = {}) {
  const dir = makeTempDir('frl-');
  const githubEnv = join(dir, 'github_env');
  writeFileSync(githubEnv, '');
  const requests = [];
  const out = [];
  const env = {
    REGISTRY_ROLE_NAME: 'framework-reader-test',
    REGISTRY_DOMAIN: 'libratech',
    REGISTRY_REPOSITORY: 'framework',
    REGISTRY_SCOPE: '@libratech-lab',
    REGISTRY_REGION: 'ap-northeast-1',
    ACTIONS_ID_TOKEN_REQUEST_URL: 'https://oidc.example/?x=1',
    ACTIONS_ID_TOKEN_REQUEST_TOKEN: 'bearer-secret',
    GITHUB_ENV: githubEnv,
    RUNNER_TEMP: dir,
    GITHUB_RUN_ID: '42',
    // ジョブが既に持つ資格情報（CodeBuild のサービスロールや先に引き受けたロール）
    AWS_ACCESS_KEY_ID: 'AKIA_INHERITED',
    AWS_SECRET_ACCESS_KEY: 'SECRET_INHERITED',
    AWS_SESSION_TOKEN: 'SESSION_INHERITED',
  };
  const res = (kind, ok, payload) => {
    if (failOn === kind)
      return {
        ok: false,
        status: 403,
        text: async () => 'denied',
        json: async () => ({}),
      };
    return {
      ok,
      status: 200,
      text: async () => payload,
      json: async () => payload,
    };
  };
  const fetchFn = async (url, init = {}) => {
    const u = new URL(String(url));
    requests.push({ url: u, init });
    if (u.host === 'oidc.example')
      return res('oidc', true, { value: 'jwt-value' });
    if (u.host.startsWith('sts.')) return res('sts', true, STS_XML);
    if (u.pathname === '/v1/authorization-token')
      return res('token', true, { authorizationToken: 'ca-token-xyz' });
    if (u.pathname === '/v1/repository/endpoint')
      return res('endpoint', true, { repositoryEndpoint: ENDPOINT });
    throw new Error(`unexpected ${u}`);
  };
  return {
    dir,
    githubEnv,
    requests,
    out,
    env,
    fetchFn,
    write: t => out.push(t),
  };
}

const run = s =>
  loginFrameworkRegistry({
    accountId: ACCOUNT,
    env: s.env,
    fetchFn: s.fetchFn,
    write: s.write,
  });
const caRequests = s =>
  s.requests.filter(r => r.url.host.startsWith('codeartifact.'));

test('NPM_CONFIG_USERCONFIG だけを GITHUB_ENV に書き、資格情報は書かない', async () => {
  const s = setup();
  await run(s);
  const ghenv = readFileSync(s.githubEnv, 'utf8');
  const lines = ghenv.split('\n').filter(Boolean);
  assert.equal(lines.length, 1);
  assert.match(lines[0], /^NPM_CONFIG_USERCONFIG=/);
  assert.doesNotMatch(ghenv, /AWS_|AKIA_|SECRET_|SESSION_|ca-token-xyz/);
  const npmrc = lines[0].slice('NPM_CONFIG_USERCONFIG='.length);
  assert.ok(npmrc.startsWith(s.dir));
  assert.equal(statSync(npmrc).mode & 0o777, 0o600);
  const body = readFileSync(npmrc, 'utf8');
  assert.match(body, new RegExp(`^@libratech-lab:registry=${ENDPOINT}$`, 'm'));
  assert.match(
    body,
    new RegExp(`^//libratech-${ACCOUNT}\\.d\\.codeartifact\\.ap-northeast-1\\.amazonaws\\.com/npm/framework/:_authToken=ca-token-xyz$`, 'm')
  );
});

test('読み取りロールを 3600 秒で引き受け、CodeArtifact へ libratech / <account> / framework を問い合わせる', async () => {
  const s = setup();
  await run(s);
  const sts = new URLSearchParams(
    s.requests.find(r => r.url.host.startsWith('sts.')).init.body
  );
  assert.equal(
    sts.get('RoleArn'),
    `arn:aws:iam::${ACCOUNT}:role/framework-reader-test`
  );
  assert.equal(sts.get('DurationSeconds'), '3600');
  const [token, endpoint] = caRequests(s);
  assert.equal(token.init.method, 'POST');
  assert.equal(token.url.searchParams.get('domain'), 'libratech');
  assert.equal(token.url.searchParams.get('domain-owner'), ACCOUNT);
  assert.equal(token.url.searchParams.get('duration'), '3600');
  assert.equal(endpoint.url.searchParams.get('repository'), 'framework');
  assert.equal(endpoint.url.searchParams.get('format'), 'npm');
});

test('継承した AWS_* は使わず、引き受けた読み取りロールの資格情報で CodeArtifact を署名する', async () => {
  const s = setup();
  await run(s);
  const ca = caRequests(s);
  assert.equal(ca.length, 2);
  for (const r of ca) {
    const h = r.init.headers;
    assert.match(
      h.authorization,
      /Credential=AKIA_ROLE\/\d{8}\/ap-northeast-1\/codeartifact\/aws4_request/
    );
    assert.equal(h['x-amz-security-token'], 'SESSION_X');
    assert.doesNotMatch(JSON.stringify(h), /INHERITED/);
  }
});

test('JWT・秘密鍵・セッショントークン・CodeArtifact のトークンを mask する', async () => {
  const s = setup();
  await run(s);
  const printed = s.out.join('');
  for (const secret of ['jwt-value', 'SECRET_X', 'SESSION_X', 'ca-token-xyz'])
    assert.match(printed, new RegExp(`::add-mask::${secret}\\n`), secret);
});

for (const failOn of ['oidc', 'sts', 'token', 'endpoint']) {
  test(`${failOn} が失敗したら reject し GITHUB_ENV に何も書かない`, async () => {
    const s = setup({ failOn });
    await assert.rejects(run(s));
    assert.equal(readFileSync(s.githubEnv, 'utf8'), '');
  });
}

test('アカウント ID が空なら reject する', async () => {
  const s = setup();
  await assert.rejects(
    loginFrameworkRegistry({
      accountId: '',
      env: s.env,
      fetchFn: s.fetchFn,
      write: s.write,
    }),
    /account/i
  );
});

test('CodeArtifact の fetch は host ヘッダーを渡さず、SignedHeaders に host を含め、中断シグナルを付ける', async () => {
  const s = setup();
  await run(s);
  for (const r of caRequests(s)) {
    assert.equal(
      Object.keys(r.init.headers).some(k => k.toLowerCase() === 'host'),
      false
    );
    assert.match(
      r.init.headers.authorization,
      /SignedHeaders=host;x-amz-date;x-amz-security-token,/
    );
    assert.ok(r.init.signal instanceof AbortSignal);
  }
});

test('CodeArtifact の fetch が中断（タイムアウト）したら固定の文言で拒否し GITHUB_ENV に書かない', async () => {
  const s = setup();
  const inner = s.fetchFn;
  s.fetchFn = async (url, init) => {
    if (new URL(String(url)).host.startsWith('codeartifact.'))
      throw new DOMException('timeout', 'TimeoutError');
    return inner(url, init);
  };
  await assert.rejects(
    run(s),
    /^Error: codeartifact get-authorization-token failed \(network\)$/
  );
  assert.equal(readFileSync(s.githubEnv, 'utf8'), '');
});

test('レジストリの設定（リージョン・スコープ等）が空か不正なら、認証を呼ばずに拒否する', async () => {
  for (const [key, value] of [
    ['REGISTRY_REGION', ''],
    ['REGISTRY_DOMAIN', ''],
    ['REGISTRY_REPOSITORY', ''],
    ['REGISTRY_ROLE_NAME', ''],
    ['REGISTRY_SCOPE', '@libratech-lab\nregistry=https://evil.example/'],
  ]) {
    const s = setup();
    s.env[key] = value;
    await assert.rejects(run(s), new RegExp(`${key} is missing or invalid`));
    assert.equal(s.requests.length, 0);
    assert.equal(readFileSync(s.githubEnv, 'utf8'), '');
  }
});
