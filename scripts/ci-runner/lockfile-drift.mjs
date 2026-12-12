/**
 * ランナーイメージに焼いた lockfile と checkout の lockfile のずれが 36 時間以上続いたかを判定する。
 *
 * 36 時間は、lockfile 起因のビルドが日次なので通常でも約 24 時間ずれることに、ビルド・切替の所要と余裕を足した値。
 * 「36 時間」の起点は checkout 上で pnpm-lock.yaml を最後に変えたコミットの committer time。
 * 不一致なら、イメージはその時点から現行 lockfile に追従できていないので、状態を持たずに判定できる。
 * shallow checkout では HEAD の時刻が返り、通知しない側に倒れる（fail-safe）。
 * 焼き込み lockfile が無い（bakedSha 空）ときは validate 側の警告だけにし、ここでは通知しない。
 *
 * 使い方:
 *   判定: BAKED_SHA=.. REPO_SHA=.. LOCKFILE_CHANGED_AT=<epoch秒> node scripts/ci-runner/lockfile-drift.mjs decide
 *         → stdout に `stale=true|false` と `age_hours=<N>`（GITHUB_OUTPUT へ追記する前提）
 *   通知文: AGE_HOURS BAKED_SHA REPO_SHA REPO SERVER_URL RUN_URL を渡して `payload`
 *         → stdout に Slack payload JSON
 * テスト: scripts/ci-runner/lockfile-drift.test.mjs（node --test）
 */
import { pathToFileURL } from 'node:url';

export const DRIFT_THRESHOLD_HOURS = 36;

/**
 * @param {{ bakedSha: string, repoSha: string, lockfileChangedAt: number, now: number }} input
 *   lockfileChangedAt / now は epoch 秒。
 */
export function decideLockfileDrift({
  bakedSha,
  repoSha,
  lockfileChangedAt,
  now,
}) {
  const drift = Boolean(bakedSha) && Boolean(repoSha) && bakedSha !== repoSha;
  if (!drift || !Number.isFinite(lockfileChangedAt) || !Number.isFinite(now)) {
    return { drift, notify: false, ageHours: 0 };
  }
  const ageHours = Math.floor((now - lockfileChangedAt) / 3600);
  return { drift, notify: ageHours >= DRIFT_THRESHOLD_HOURS, ageHours };
}

const escapeMrkdwn = s =>
  String(s)
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;');

export function buildDriftPayload({
  ageHours,
  bakedSha,
  repoSha,
  repo,
  serverUrl,
  runUrl,
  rebuildWorkflow = 'runner-image.yaml',
}) {
  const rebuildUrl = `${serverUrl}/${repo}/actions/workflows/${rebuildWorkflow}`;
  const text = [
    `:warning: ランナーイメージの pnpm store が dev の lockfile に ${ageHours} 時間追従していない（自動追従の失敗）`,
    '影響: validate の依存 install が遅くなるだけで、結果の正しさは変わらない。',
    `image lockfile sha256: \`${escapeMrkdwn(bakedSha)}\``,
    `repo lockfile sha256: \`${escapeMrkdwn(repoSha)}\``,
    `次の一手: <${escapeMrkdwn(rebuildUrl)}|${rebuildWorkflow} の直近 run を確認し、失敗していれば Run workflow で再ビルド>`,
    `検知した run: <${escapeMrkdwn(runUrl)}|nightly-full>`,
  ].join('\n');
  return { text };
}

function main(mode, env) {
  if (mode === 'decide') {
    const r = decideLockfileDrift({
      bakedSha: env.BAKED_SHA ?? '',
      repoSha: env.REPO_SHA ?? '',
      lockfileChangedAt: Number.parseInt(env.LOCKFILE_CHANGED_AT ?? '', 10),
      now: Math.floor(Date.now() / 1000),
    });
    process.stdout.write(`stale=${r.notify}\nage_hours=${r.ageHours}\n`);
    return 0;
  }
  if (mode === 'payload') {
    for (const k of [
      'AGE_HOURS',
      'BAKED_SHA',
      'REPO_SHA',
      'REPO',
      'SERVER_URL',
      'RUN_URL',
    ]) {
      if (!env[k]) {
        process.stderr.write(`lockfile-drift: ${k} is required\n`);
        return 1;
      }
    }
    const payload = buildDriftPayload({
      ageHours: env.AGE_HOURS,
      bakedSha: env.BAKED_SHA,
      repoSha: env.REPO_SHA,
      repo: env.REPO,
      serverUrl: env.SERVER_URL,
      runUrl: env.RUN_URL,
      rebuildWorkflow: env.REBUILD_WORKFLOW || undefined,
    });
    process.stdout.write(`${JSON.stringify(payload)}\n`);
    return 0;
  }
  process.stderr.write(
    'usage: node scripts/ci-runner/lockfile-drift.mjs <decide|payload>\n'
  );
  return 1;
}

if (import.meta.url === pathToFileURL(process.argv[1] ?? '').href) {
  process.exitCode = main(process.argv[2], process.env);
}
