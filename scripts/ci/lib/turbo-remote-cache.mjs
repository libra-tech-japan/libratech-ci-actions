#!/usr/bin/env node
/**
 * turbo リモートキャッシュの接続。
 *
 * - CI（ワークフローの step が本ファイルを CLI として実行）:
 *   `refs/heads/dev` の定時実行・手動 dispatch で WRITER_ROLE_ARN があれば、書き込みロールを OIDC で assume し、
 *   書き込み用トークンを読む（mode=rw）。assume した認証情報は SSM 取得にだけ使い、後続 step へ渡さない。
 *   それ以外（PR 由来など）はランナーのロールで読み取り用トークンを読む（mode=r）。
 *   成果物の署名は使わない（非公開バケットと書き込みの隔離に頼る）ので署名鍵は読まない。
 *   どれも失敗したら何も書かない（fail-open）。結果は `$GITHUB_ENV` へ書き、値は `::add-mask::` する。
 * - ライブラリとして使う側（各ステップへ渡す env を組み立てる）: `resolveTurboRemoteCacheEnv`。
 *   既定の `TURBO_CACHE` は常に `remote:r`（fail-closed）。リモートへ書くのは、
 *   `--cache="${TURBO_BUILD_CACHE:-local:rw,remote:r}"` を明示した呼び出しだけ。
 */

import { execFileSync } from 'node:child_process';
import { appendFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

import { AWS_REGION_DEFAULT, assumeRoleWithOidc } from './aws-oidc.mjs';

// SSM パラメータの接尾辞はキャッシュサーバー側の設定と揃える。ルートはスクリプトに直書きせず、
// 呼び出し側が env（TURBO_REMOTE_CACHE_PARAMETER_ROOT）で渡す。SSM はランナーのロールで読むので、
// 接続 step は configure-aws-credentials より前に置く。
/** SSM パラメータのルートを受ける環境変数名。 */
export const TURBO_REMOTE_CACHE_PARAMETER_ROOT_ENV =
  'TURBO_REMOTE_CACHE_PARAMETER_ROOT';

/**
 * ルートから turbo リモートキャッシュの SSM パラメータ名を組み立てる。
 * @param {string} root
 */
export function turboRemoteCacheParameterNames(root) {
  return {
    writeToken: `${root}/turbo-remote-cache/write-token`,
    readToken: `${root}/turbo-remote-cache/read-token`,
    apiUrl: `${root}/turbo-remote-cache/api-url`,
  };
}

/** env からパラメータ名を解決する。ルート未設定なら null（呼び出し側は接続しない＝fail-open）。 */
function parameterNamesFromEnv(processEnv) {
  const root = (
    processEnv[TURBO_REMOTE_CACHE_PARAMETER_ROOT_ENV] ?? ''
  ).replace(/\/+$/, '');
  return root ? turboRemoteCacheParameterNames(root) : null;
}

const MISSING_ROOT_MESSAGE = `turbo remote cache: ${TURBO_REMOTE_CACHE_PARAMETER_ROOT_ENV} が未設定のため SSM を読まずローカルキャッシュだけで続行する（fail-open）`;

/** リモートキャッシュの応答待ち上限（秒。`--remote-cache-timeout` と同じ効果の env）。 */
export const TURBO_REMOTE_CACHE_TIMEOUT_SECONDS = '10';
/** サーバーはチームごとに成果物を分ける。書く側と同じ値を env（TURBO_TEAM）で渡す。空ならリモートキャッシュは無効になる。 */
const TURBO_TEAM = '';
const READ_CACHE = 'local:rw,remote:r';
const CONNECTION_KEYS = ['TURBO_API', 'TURBO_TOKEN', 'TURBO_TEAM'];

/** 読み取り接続で turbo へ渡す共通の値（チーム・既定キャッシュ・応答待ち上限）。 */
const readConnectionVars = processEnv => ({
  TURBO_TEAM: processEnv.TURBO_TEAM || TURBO_TEAM,
  TURBO_CACHE: READ_CACHE,
  TURBO_REMOTE_CACHE_TIMEOUT: TURBO_REMOTE_CACHE_TIMEOUT_SECONDS,
});

/**
 * aws CLI の ssm get-parameter 1 回あたりのタイムアウト（ms）。
 * 成功した run でも 1 回あたり約 8 秒かかっており、15 秒では余裕が無く途中で止められたため 45 秒にする。
 */
export const SSM_GET_PARAMETER_TIMEOUT_MS = 45_000;

/**
 * SSM パラメータを aws CLI で読む。
 * @param {string} name
 * @param {{ decrypt: boolean, env?: NodeJS.ProcessEnv,
 *   exec?: typeof execFileSync }} opts exec はテストで差し替える注入口（既定は本物の execFileSync）
 */
export function fetchSsmParameter(
  name,
  { decrypt, env = process.env, exec = execFileSync }
) {
  return exec(
    'aws',
    [
      'ssm',
      'get-parameter',
      '--name',
      name,
      '--query',
      'Parameter.Value',
      '--output',
      'text',
      '--region',
      env.AWS_REGION ?? AWS_REGION_DEFAULT,
      ...(decrypt ? ['--with-decryption'] : []),
    ],
    {
      encoding: 'utf8',
      env,
      stdio: ['ignore', 'pipe', 'pipe'],
      timeout: SSM_GET_PARAMETER_TIMEOUT_MS,
    }
  ).trim();
}

/** 認証情報の取得元を切り分けるため、有無だけを出す環境変数（値は出さない）。 */
const CREDENTIAL_PRESENCE_KEYS = [
  'AWS_CONTAINER_CREDENTIALS_RELATIVE_URI',
  'AWS_CONTAINER_CREDENTIALS_FULL_URI',
  'AWS_ACCESS_KEY_ID',
  'AWS_PROFILE',
];

/**
 * 失敗の要約。秘密（OIDC JWT・トークン）を argv や stderr に含みうるため、error.message / stderr は出さず
 * 固定の文言と終了コード（error.status）だけにする。
 * diag を渡すと、signal・code・所要時間・認証情報の変数の有無（true/false）も足す。
 * @param {unknown} error
 * @param {{ elapsedMs: number, env: NodeJS.ProcessEnv }} [diag]
 */
const describeFailure = (error, diag) => {
  const field = key =>
    error && typeof error === 'object' && key in error ? error[key] : 'unknown';
  const base = `status=${field('status')}`;
  if (!diag) return base;
  const presence = CREDENTIAL_PRESENCE_KEYS.map(
    k => `${k}=${Boolean(diag.env[k])}`
  ).join(' ');
  return `${base} signal=${field('signal')} code=${field('code')} elapsedMs=${diag.elapsedMs} ${presence}`;
};

/** 所要時間（ms）を `15.6s` の形にする。 */
const formatSeconds = ms => `${(ms / 1000).toFixed(1)}s`;

/**
 * 各ステップへ渡す turbo リモートキャッシュの環境変数を組み立てる（呼び出し元の env に上書きマージする）。
 * 接続しない場合は接続情報を undefined にして親環境の値を持ち込まない。
 * @param {{ env: string, processEnv?: NodeJS.ProcessEnv,
 *   fetchParameterFn?: (name: string, opts: { decrypt: boolean }) => string,
 *   log?: (msg: string) => void }} args
 * @returns {NodeJS.ProcessEnv}
 */
export function resolveTurboRemoteCacheEnv({
  env,
  processEnv = process.env,
  fetchParameterFn = fetchSsmParameter,
  log = msg => process.stderr.write(`${msg}\n`),
}) {
  const disconnected = {
    ...Object.fromEntries(CONNECTION_KEYS.map(k => [k, undefined])),
    TURBO_CACHE: 'local:rw',
    TURBO_BUILD_CACHE: 'local:rw',
  };
  const connected = (api, token, mode) => ({
    TURBO_API: api.replace(/\/+$/, ''),
    TURBO_TOKEN: token,
    ...readConnectionVars(processEnv),
    TURBO_BUILD_CACHE: mode === 'rw' ? 'local:rw,remote:rw' : READ_CACHE,
  });

  if (env !== 'local') {
    const mode = processEnv.TURBO_REMOTE_CACHE_MODE;
    if (
      !processEnv.TURBO_API ||
      !processEnv.TURBO_TOKEN ||
      !['rw', 'r'].includes(mode)
    ) {
      log(
        'turbo remote cache: CI から接続情報が渡されていないためローカルキャッシュだけで実行する'
      );
      return disconnected;
    }
    return connected(processEnv.TURBO_API, processEnv.TURBO_TOKEN, mode);
  }

  const names = parameterNamesFromEnv(processEnv);
  if (!names) {
    log(MISSING_ROOT_MESSAGE);
    return disconnected;
  }
  try {
    const api = fetchParameterFn(names.apiUrl, { decrypt: false });
    const token = fetchParameterFn(names.readToken, { decrypt: true });
    if (!api || !token) throw new Error('empty parameter value');
    log('turbo remote cache: 読み取り専用（local:rw,remote:r）で接続する');
    return connected(api, token, 'r');
  } catch (error) {
    // トークン値は出さない（エラー本文は aws CLI のメッセージだけ）。
    log(
      `turbo remote cache: 読み取り用トークンを取得できないためローカルキャッシュだけで続行する（fail-open）: ${describeFailure(error)}`
    );
    return disconnected;
  }
}

/**
 * GitHub OIDC トークンで書き込みロールを assume し、AWS 認証情報の env を返す。
 * 手順の本体は aws-oidc.mjs（framework-registry-login.mjs と共有）。JWT と秘密は mask され、
 * STS の失敗は JWT を含まない例外（status だけ）になる。
 */
export async function assumeWriterRoleWithOidc(
  roleArn,
  {
    env = process.env,
    fetchFn = fetch,
    write = text => process.stdout.write(text),
  } = {}
) {
  const { accessKeyId, secretAccessKey, sessionToken } =
    await assumeRoleWithOidc({
      roleArn,
      sessionName: `turbo-cache-${env.GITHUB_RUN_ID ?? 'local'}`,
      region: env.AWS_REGION ?? AWS_REGION_DEFAULT,
      env,
      fetchFn,
      write,
    });
  return {
    AWS_ACCESS_KEY_ID: accessKeyId,
    AWS_SECRET_ACCESS_KEY: secretAccessKey,
    AWS_SESSION_TOKEN: sessionToken,
  };
}

const PUBLIC_KEYS = new Set([
  'TURBO_API',
  'TURBO_REMOTE_CACHE_MODE',
  'TURBO_TEAM',
  'TURBO_CACHE',
  'TURBO_REMOTE_CACHE_TIMEOUT',
]);

/** `$GITHUB_ENV` へ書く。値は先に `::add-mask::` する（API URL は秘密でないので伏せない）。 */
function publishToGithubEnv(vars, env = process.env) {
  for (const [k, v] of Object.entries(vars)) {
    if (/[\r\n]/.test(String(v)))
      throw new Error(`${k} must not contain a newline`);
  }
  for (const [k, v] of Object.entries(vars)) {
    if (!PUBLIC_KEYS.has(k)) process.stdout.write(`::add-mask::${v}\n`);
  }
  appendFileSync(
    env.GITHUB_ENV,
    Object.entries(vars)
      .map(([k, v]) => `${k}=${v}\n`)
      .join('')
  );
}

/** `$GITHUB_STEP_SUMMARY` へ 1 行追記する（ローカル実行など未設定なら何もしない）。 */
function appendStepSummary(line, env = process.env) {
  if (env.GITHUB_STEP_SUMMARY)
    appendFileSync(env.GITHUB_STEP_SUMMARY, `${line}\n`);
}

/**
 * CI の接続情報を取得して公開する。例外を投げない。
 * readOnly（`--read-only`）: 書き込みロールを assume せず読み取り用トークンだけを使い、
 * turbo を直接呼ぶ step 向けに `TURBO_CACHE=local:rw,remote:r` 等も公開する。
 * 接続失敗は warning だけで埋もれないよう step summary にも 1 行書く（fail-open は維持）。
 * @returns {Promise<'rw' | 'r' | 'none'>}
 */
export async function connectCiRemoteCache({
  processEnv = process.env,
  assumeWriterRoleFn = arn =>
    assumeWriterRoleWithOidc(arn, { env: processEnv }),
  fetchParameterFn = fetchSsmParameter,
  publishFn = vars => publishToGithubEnv(vars, processEnv),
  log = msg => process.stdout.write(`${msg}\n`),
  summaryFn = line => appendStepSummary(line, processEnv),
  readOnly = false,
  now = Date.now,
}) {
  const names = parameterNamesFromEnv(processEnv);
  if (!names) {
    log(`::warning::${MISSING_ROOT_MESSAGE}`);
    summaryFn(`:warning: ${MISSING_ROOT_MESSAGE}`);
    return 'none';
  }
  const fetchAll = (tokenName, env) => {
    const get = (name, decrypt) => fetchParameterFn(name, { decrypt, env });
    const vars = {
      TURBO_API: get(names.apiUrl, false).replace(/\/+$/, ''),
      TURBO_TOKEN: get(tokenName, true),
    };
    if (Object.values(vars).some(v => !v))
      throw new Error('empty parameter value');
    return vars;
  };

  const writerRoleArn = processEnv.WRITER_ROLE_ARN ?? '';
  const isDevWriter =
    processEnv.EVENT_NAME !== 'pull_request' &&
    processEnv.GITHUB_REF === 'refs/heads/dev' &&
    writerRoleArn !== '' &&
    !readOnly;
  if (isDevWriter) {
    const started = now();
    try {
      const creds = await assumeWriterRoleFn(writerRoleArn);
      const vars = fetchAll(names.writeToken, {
        ...processEnv,
        ...creds,
      });
      publishFn({ ...vars, TURBO_REMOTE_CACHE_MODE: 'rw' });
      log(
        `turbo remote cache: mode=rw (ssm ${formatSeconds(now() - started)})`
      );
      return 'rw';
    } catch (error) {
      const msg = `turbo remote cache: 書き込みロールで接続情報を取得できなかった。読み取りに倒す: ${describeFailure(error, { elapsedMs: now() - started, env: processEnv })}`;
      log(`::warning::${msg}`);
      summaryFn(`:warning: ${msg}`);
    }
  }
  const started = now();
  try {
    const vars = fetchAll(names.readToken, processEnv);
    publishFn({
      ...vars,
      TURBO_REMOTE_CACHE_MODE: 'r',
      ...(readOnly ? readConnectionVars(processEnv) : {}),
    });
    log(`turbo remote cache: mode=r (ssm ${formatSeconds(now() - started)})`);
    return 'r';
  } catch (error) {
    const msg = `turbo remote cache: 読み取り用トークンを取得できなかった。ローカルキャッシュだけで実行する: ${describeFailure(error, { elapsedMs: now() - started, env: processEnv })}`;
    log(`::warning::${msg}`);
    summaryFn(`:warning: ${msg}`);
    return 'none';
  }
}

/** CLI 引数を解釈する（`--read-only` で書き込みロールを使わない）。 */
export function parseConnectCliArgs(argv) {
  return { readOnly: argv.includes('--read-only') };
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  await connectCiRemoteCache(parseConnectCliArgs(process.argv.slice(2)));
}
