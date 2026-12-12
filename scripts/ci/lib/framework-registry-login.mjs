#!/usr/bin/env node
/**
 * framework レジストリ（Libratech の CodeArtifact）へ読み取りロールでログインする。
 *
 * 1 プロセスの中で OIDC → sts:AssumeRoleWithWebIdentity → codeartifact のトークン取得を行い、
 * トークンだけを ::add-mask:: してジョブ専用の npm ユーザー設定ファイル（0600）へ書く。
 * $GITHUB_ENV へ書くのは NPM_CONFIG_USERCONFIG だけ。引き受けた資格情報はこのプロセスのメモリにだけ置き、
 * ジョブが既に持つ AWS_*（CodeBuild のサービスロールなど）は読まない。
 * aws CLI は使わず node 標準（fetch・node:crypto）だけで動く（aws CLI の無いコンテナやランナーでも動かすため）。
 * 失敗は fail-closed（例外 → exit 1）。
 *
 * Usage: node scripts/ci/lib/framework-registry-login.mjs <account-id>
 */
import { randomBytes } from 'node:crypto';
import { appendFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

import { AWS_FETCH_TIMEOUT_MS, assumeRoleWithOidc } from './aws-oidc.mjs';
import { signRequest } from './aws-sigv4.mjs';

// レジストリの資源名・ロール名・リージョンは呼び出し側の入力から env で受ける（既定値は持たない）。
// npmrc と ARN の 1 行に入るので、形式を照合して改行などの混入を拒否する（fail-closed）。
const CONFIG_KEYS = {
  roleName: ['REGISTRY_ROLE_NAME', /^[\w+=,.@-]{1,64}$/],
  domain: ['REGISTRY_DOMAIN', /^[a-z][a-z0-9-]{1,49}$/],
  repository: ['REGISTRY_REPOSITORY', /^[A-Za-z0-9][\w.-]{1,99}$/],
  scope: ['REGISTRY_SCOPE', /^@[a-z0-9][a-z0-9._~-]*$/],
  region: ['REGISTRY_REGION', /^[a-z]{2}(-[a-z]+)+-\d$/],
};

export function readRegistryConfig(env) {
  const config = {};
  for (const [key, [name, pattern]] of Object.entries(CONFIG_KEYS)) {
    const value = env[name] ?? '';
    if (!pattern.test(value)) throw new Error(`${name} is missing or invalid`);
    config[key] = value;
  }
  return config;
}
const DURATION_SECONDS = 3600;

async function callCodeArtifact({
  region,
  method,
  path,
  query,
  credentials,
  fetchFn,
  label,
}) {
  const url = `https://codeartifact.${region}.amazonaws.com${path}?${new URLSearchParams(query)}`;
  const headers = signRequest({
    method,
    url,
    region,
    service: 'codeartifact',
    credentials,
  });
  let res;
  try {
    res = await fetchFn(url, {
      method,
      headers,
      signal: AbortSignal.timeout(AWS_FETCH_TIMEOUT_MS),
    });
  } catch {
    throw new Error(`${label} failed (network)`);
  }
  // 応答本文は出さず status だけを残す
  if (!res.ok)
    throw Object.assign(new Error(`${label} failed`), { status: res.status });
  return res.json();
}

export async function loginFrameworkRegistry({
  accountId,
  env = process.env,
  fetchFn = fetch,
  write = text => process.stdout.write(text),
}) {
  if (!/^\d{12}$/.test(accountId ?? ''))
    throw new Error('registry account id is missing or invalid');
  if (!env.GITHUB_ENV || !env.RUNNER_TEMP)
    throw new Error('GITHUB_ENV / RUNNER_TEMP is missing');
  const { roleName, domain, repository, scope, region } = readRegistryConfig(env);

  const credentials = await assumeRoleWithOidc({
    roleArn: `arn:aws:iam::${accountId}:role/${roleName}`,
    sessionName: `framework-registry-${env.GITHUB_RUN_ID ?? 'local'}`,
    durationSeconds: DURATION_SECONDS,
    region,
    env,
    fetchFn,
    write,
  });

  const { authorizationToken: token } = await callCodeArtifact({
    region,
    method: 'POST',
    path: '/v1/authorization-token',
    query: {
      domain,
      'domain-owner': accountId,
      duration: String(DURATION_SECONDS),
    },
    credentials,
    fetchFn,
    label: 'codeartifact get-authorization-token',
  });
  if (!token) throw new Error('codeartifact authorization token is empty');
  write(`::add-mask::${token}\n`);

  const { repositoryEndpoint } = await callCodeArtifact({
    region,
    method: 'GET',
    path: '/v1/repository/endpoint',
    query: {
      domain,
      'domain-owner': accountId,
      repository,
      format: 'npm',
    },
    credentials,
    fetchFn,
    label: 'codeartifact get-repository-endpoint',
  });
  const registry = new URL(repositoryEndpoint);
  const authKey = `//${registry.host}${registry.pathname}`;

  const npmrc = join(
    env.RUNNER_TEMP,
    `framework-registry-${randomBytes(6).toString('hex')}.npmrc`
  );
  writeFileSync(
    npmrc,
    `${scope}:registry=${registry.href}\n${authKey}:_authToken=${token}\n`,
    {
      mode: 0o600,
      flag: 'wx',
    }
  );
  appendFileSync(env.GITHUB_ENV, `NPM_CONFIG_USERCONFIG=${npmrc}\n`);
  return { npmrc, registry: registry.href };
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  try {
    const { registry } = await loginFrameworkRegistry({
      accountId: process.argv[2],
    });
    process.stdout.write(`framework-registry-login: logged in (${registry})\n`);
  } catch (error) {
    process.stdout.write(
      `::error::framework-registry-login: ${error.message}${error.status === undefined ? '' : ` (status ${error.status})`}\n`
    );
    process.exit(1);
  }
}
