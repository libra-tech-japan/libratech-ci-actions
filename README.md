# libratech-ci-actions

GitHub Actions の composite action 集です。CodeBuild のランナー切替・Slack 通知・CI の窓（定時実行）の判定・pnpm と turbo のキャッシュ・ツールチェーンの準備・依存脆弱性スキャンを扱います。

## 使い方

コミット SHA で固定して呼びます（タグは書き換えられるため、タグはコメントに残します）。

```yaml
jobs:
  build:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@<SHA>  # <タグ>
      - uses: libratech-lab-japan/libratech-ci-actions/setup-toolchain@<SHA>  # <タグ>
      - uses: libratech-lab-japan/libratech-ci-actions/resolve-window-cadence@<SHA>  # <タグ>
        with:
          window-name: nightly-full
```

- 呼び出し側は checkout を先に済ませてください。各アクションは呼び出し側のワークスペース（`pnpm-lock.yaml`・`mise.toml`・`mise.lock`・`.github/ci-cadence.yaml`・git の履歴）を読みます。
- 秘密（Slack の webhook など）は `secrets` から `with:` か `env:` で渡します。本リポジトリに既定値として置きません。

### 依存脆弱性スキャン（Trivy）

Trivy の版は呼び出し側の `mise.toml` と `mise.lock` が持ちます（`"aqua:aquasecurity/trivy" = "<版>"`。`mise lock --platform linux-x64` でチェックサムを書く）。`setup-toolchain` の `tools` で Trivy だけを `--locked` で入れ、`trivy-fs` で実行します。`trivy-fs` は Trivy を取得しません。

```yaml
jobs:
  trivy:
    runs-on: ubuntu-latest
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@<SHA>  # <タグ>
        with:
          persist-credentials: false
      - uses: libratech-lab-japan/libratech-ci-actions/setup-toolchain@<SHA>  # <タグ>
        with:
          tools: aqua:aquasecurity/trivy
      - uses: libratech-lab-japan/libratech-ci-actions/trivy-fs@<SHA>  # <タグ>
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
```

- 既定では HIGH と CRITICAL が 1 件でもあれば失敗します（`trivy fs --scanners vuln --exit-code 1`。`node_modules` は飛ばす）。
- 抑止する CVE はリポジトリ直下の `.trivyignore` に理由付きで書きます。ファイルがあるときだけ使います。

## アクション同士の呼び出しと同梱スクリプト

composite action の step に書いた `uses: ./path` は、アクションのリポジトリではなく呼び出し側のワークスペース（`GITHUB_WORKSPACE`）から解決されます。そのため、同じリポジトリの別アクションを `./...` で呼ぶ形は、本リポジトリを外から呼ぶと動きません。

完全修飾の自己参照（`libratech-lab-japan/libratech-ci-actions/<action>@<SHA>`）は、呼び出し側が固定した SHA と別の版を呼ぶことになるため採りません。呼び出し側のワークスペースへアクションを複製する方式も、呼び出し側のファイルを汚すため採りません。

本リポジトリでは、他のアクションからも使う処理を `scripts/` のスクリプトに置き、各 step から `bash "$GITHUB_ACTION_PATH/../scripts/..."` で呼びます。`GITHUB_ACTION_PATH` はランナーが composite action の各 step に渡す環境変数で、呼び出し側が固定した SHA のアクションのディレクトリを指します（container job ではコンテナ内のパスに変換されます）。同梱スクリプトも同じ版になります。式の `github.action_path` は container job でホスト側のパスのままになることがあるため使いません。

| 同梱スクリプト | 使うアクション |
| --- | --- |
| `scripts/actions/slack-notify.sh`（Slack への送信はすべてここを通る） | runner-slack-notify・runner-switch-result・runner-verify-and-recover・notify-window-slack-result・notify-lockfile-drift・notify-unverified-merges |
| `scripts/actions/codebuild-run.sh` | runner-codebuild-run・runner-verify-and-recover |
| `scripts/ci/decide/event-context.sh`・`scripts/ci/lib/event-name.sh` | window-deadman-heartbeat・resolve-window-cadence |
| `scripts/ci/decide/ci-cadence.sh` | resolve-window-cadence |
| `scripts/ci/decide/resolve-window-last-green-sha.sh` | resolve-window-last-green-sha |
| `scripts/ci/stale-runs/preflight-cancel-stale-runs.sh` | preflight-cancel-stale-runs |
| `scripts/ci/notify/window-notify-slack-payload.sh`・`scripts/lib/slack-mrkdwn.sh` | notify-window-slack-result |
| `scripts/ci-runner/lockfile-drift.mjs` | notify-lockfile-drift・restore-pnpm-turbo-cache |
| `scripts/ci-runner/runner-base-decision.sh`・`runner-verify-dispatch.sh` | runner-verify-and-recover |
| `scripts/ci/lib/framework-registry-login.mjs`・`aws-sigv4.mjs`・`aws-oidc.mjs` | framework-registry-login |
| `scripts/ci/lib/turbo-remote-cache.mjs`・`aws-oidc.mjs` | connect-turbo-remote-cache |

Slack へ送るアクションは、入力 `customer`（と `environment`）を渡すと本文の 1 行目の先頭に `[顧客/環境]` を付けます（省けば v0.1.0 までと同じ本文）。`channel-kind`（`incident`・`billing`・`ci`・`digest`）は webhook のチャンネルの種別で、メンションの規則（`incident` の critical に `<!channel>`、`billing` の critical と warning に `<!here>`）に使います。書式と引数は `scripts/actions/slack-notify.sh` の冒頭にあります。webhook の URL はログにも失敗の文言にも出しません（`tests/slack-notify.test.sh`）。

## 前提条件（入力以外）

ランナーには bash・jq・node・gh（GitHub CLI）が要ります。AWS を呼ぶアクションは aws CLI も要ります。

| アクション | 呼び出し元 job の permissions | そのほかの前提 |
| --- | --- | --- |
| preflight-cancel-stale-runs | `actions: write` | - |
| resolve-window-last-green-sha | `actions: read` | - |
| resolve-window-cadence | - | ワークスペースに `.github/ci-cadence.yaml`（`level:` に lean / standard / release）。窓ごとの曜日はスクリプトに固定 |
| setup-toolchain | - | ワークスペースに `mise.toml` と `mise.lock`（無ければ失敗する） |
| trivy-fs | - | PATH に `trivy`（先に `setup-toolchain` を `tools: aqua:aquasecurity/trivy` で呼ぶ） |
| framework-registry-login | `id-token: write` | - |
| window-deadman-heartbeat | `id-token: write` | aws CLI |
| runner-verify-and-recover | `actions: write`・`id-token: write` | aws CLI。`verify-workflow` のワークフローが `correlation_id` 入力を受けて run の表示名の末尾に付けること |
| runner-codebuild-run | - | aws CLI と CodeBuild を呼べる認証情報 |
| connect-turbo-remote-cache | - | aws CLI と SSM を読めるランナーのロール。SSM パラメータのルートは入力 `parameter-root` か job の `env.TURBO_REMOTE_CACHE_PARAMETER_ROOT`（どちらも空なら接続しない・fail-open） |
| notify-unverified-merges | `pull-requests: read`・`actions: read` | 判定スクリプトは同梱しない。`audit-script` に呼び出し側のスクリプトのパスを渡す（`--payload-out <file> --run-url <url>` を受け、Slack の payload を書く）。job の `env.SLACK_WEBHOOK_URL` |

## 入力と出力の一覧

### connect-turbo-remote-cache

turbo リモートキャッシュへ読み取り専用（local:rw,remote:r）で接続する。 ランナーのロールで読み取り用トークン・API URL を SSM から読み、$GITHUB_ENV へ公開する。 書き込みロールは assume しない（WRITER_ROLE_ARN を渡さない・Environment turbo-cache-writer を付けない）。 取得失敗は fail-open（ジョブを止めず、warning と step summary に 1 行出す）。 書き込み経路（WRITER_ROLE_ARN と Environment turbo-cache-writer を渡す）は本アクションの対象外。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `turbo-team` | はい | - | turbo へ渡す TURBO_TEAM。サーバーはチームごとに成果物を分けるので、書き込む側と同じ値を渡す（空なら失敗する） |
| `parameter-root` | いいえ | （空） | turbo リモートキャッシュの SSM パラメータのルート（空なら呼び出し元 job の env TURBO_REMOTE_CACHE_PARAMETER_ROOT を使う） |

### framework-registry-login

CodeArtifact の npm レジストリへ、入力 role-name の読み取りロールで OIDC ログインする。1 ステップの中で資格情報を閉じ、$GITHUB_ENV へは NPM_CONFIG_USERCONFIG だけを書く（AWS の資格情報は残さない・configure-aws-credentials は使わない） 。失敗は fail-closed。呼ぶ job には permissions の id-token: write が要る。pnpm install / fetch の前に呼ぶ。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `account-id` | はい | - | レジストリ（CodeArtifact のドメイン）を持つ AWS アカウント ID（12 桁） |
| `role-name` | はい | - | assume する読み取りロール名（arn:aws:iam::<account-id>:role/<この値>） |
| `domain` | はい | - | CodeArtifact のドメイン名 |
| `repository` | はい | - | CodeArtifact のリポジトリ名 |
| `scope` | はい | - | npm スコープ（例: @example） |
| `aws-region` | はい | - | レジストリのある AWS リージョン |

### notify-lockfile-drift

ランナーイメージに焼いた lockfile と現行の lockfile のずれが 36 時間以上続いたら、窓の結果通知とは別に Slack の webhook へ送る（窓が全 success の日は窓通知が抑止されるため相乗りしない） 。判定は restore-pnpm-turbo-cache の鮮度チェックが済ませ、`lockfile_drift` output（toJSON）で渡す。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `webhook-url` | はい | - | Slack の Incoming Webhook URL（secrets から渡す。空なら送らない） |
| `drift` | いいえ | （空） | restore-pnpm-turbo-cache の鮮度チェックの output（toJSON。空なら送らない） |
| `rebuild-workflow` | いいえ | `runner-image.yaml` | Slack の「次の一手」でリンクするランナーイメージ再ビルドのワークフローのファイル名 |
| `target-ref` | いいえ | `refs/heads/dev` | この ref の実行でだけ送る |
| `customer` | いいえ | （空） | 本文の先頭の [顧客] に出す顧客のキー（空なら付けない） |
| `environment` | いいえ | （空） | [顧客/環境] の環境名（customer と一緒に使う。空なら省く） |
| `channel-kind` | いいえ | （空） | webhook のチャンネルの種別（incident / billing / ci / digest。メンションの規則に使う。空ならメンションなし） |

### notify-unverified-merges

前回の発火予定時刻以降に target-ref へマージされた PR のうち、PR 上の検証が success になっていないものを Slack の webhook へ送る。判定と件数は入力 audit-script のスクリプトが出す。 target-ref 以外の ref では送らない。送信・取得の失敗・420 秒超過は warning のみ（検知の補助で窓の結果を変えない）。呼び出し元 job に env SLACK_WEBHOOK_URL と permissions（pull-requests: read / actions: read） が要る。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `audit-script` | はい | - | 判定スクリプトのパス（呼び出し側リポジトリのワークスペース相対。--payload-out <file> --run-url <url> を受け、Slack の payload を書く） |
| `target-ref` | いいえ | `refs/heads/dev` | この ref の実行でだけ送る |
| `customer` | いいえ | （空） | 本文の先頭の [顧客] に出す顧客のキー（空なら付けない） |
| `environment` | いいえ | （空） | [顧客/環境] の環境名（customer と一緒に使う。空なら省く） |
| `channel-kind` | いいえ | （空） | webhook のチャンネルの種別（incident / billing / ci / digest。メンションの規則に使う。空ならメンションなし） |

### notify-window-slack-result

窓（定時の検証チェーン）の結果を Slack 用の payload に組み立てて webhook へ送る。payload の組み立ては同梱の window-notify-slack-payload.sh が行う。 全 success の日の要約は、digest-webhook-url を渡したときだけそちらへ送る（空なら送らない）。flaky 検出窓の全 success は、digest-webhook-url を渡せばそちらへ、空なら webhook-url へ送る。送信は同梱の slack-notify.sh が行い、失敗は warning のみ。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `webhook-url` | はい | - | Slack の Incoming Webhook URL（secrets から渡す） |
| `preflight-result` | いいえ | （空） | preflight job の result |
| `changes-result` | いいえ | （空） | changes job の result |
| `ci-result` | いいえ | （空） | ci job の result |
| `deploy-result` | いいえ | （空） | deploy job の result |
| `test-result` | いいえ | （空） | test job の result |
| `e2e-scope` | いいえ | （空） | E2E の実行範囲（通知文に出す） |
| `mode-list` | はい | - | 窓のモード一覧（full / light / burn-in 等。判定の切替に使う） |
| `backend-deploy-needed` | いいえ | （空） | backend の deploy が必要だったか（true / false / 空） |
| `cadence-skipped` | いいえ | （空） | CI の頻度設定で窓を飛ばしたか（true / 空） |
| `run-url` | はい | - | 通知に付ける run の URL |
| `window-repo` | はい | - | 窓を走らせたリポジトリ（owner/name） |
| `window-commit-sha` | はい | - | 窓が検証したコミットの SHA |
| `window-last-green-sha` | いいえ | （空） | 直近で成功した窓のコミット SHA（triage の範囲に使う） |
| `window-server-url` | はい | - | GitHub のサーバー URL（github.server_url） |
| `include-breakdown` | いいえ | `false` | job ごとの内訳行を本文に含めるか |
| `validate-result` | いいえ | （空） | validate job の result |
| `csp-check-result` | いいえ | （空） | csp-check job の result |
| `security-checks-result` | いいえ | （空） | security-checks job の result |
| `lint-checks-result` | いいえ | （空） | lint-checks job の result |
| `trivy-result` | いいえ | （空） | trivy job の result |
| `webapi-shuffle` | いいえ | （空） | 単体テストのシャッフル job の toJSON(needs.<job>)（空なら出さない） |
| `rerun-workflow` | いいえ | `light-window.yaml` | light 窓の通知で再実行のリンク先にするワークフローのファイル名 |
| `shuffle-workflow` | いいえ | `_webapi-unit-shuffle.yaml` | shuffle の失敗時に dispatch のリンク先にするワークフローのファイル名 |
| `rebuild-workflow` | いいえ | `runner-image.yaml` | lint-checks 赤のときに案内するランナーイメージ再ビルドのワークフローのファイル名 |
| `customer` | いいえ | （空） | 本文の先頭の [顧客] に出す顧客のキー（空なら付けない） |
| `environment` | いいえ | （空） | [顧客/環境] の環境名（customer と一緒に使う。空なら省く） |
| `channel-kind` | いいえ | （空） | webhook のチャンネルの種別（incident / billing / ci / digest。メンションの規則に使う。空ならメンションなし） |
| `digest-webhook-url` | いいえ | （空） | 全 success の要約を送る Slack の Incoming Webhook URL（secrets から渡す）。full / light 窓は空なら要約を送らない。flaky 検出窓は空なら従来どおり webhook-url へ送る |

### preflight-cancel-stale-runs

同じ concurrency group に滞留している queued/pending の古い run を取り消す（入力 workflow-files のワークフローが対象）。permissions の actions: write が要る。 取り消しの失敗は warning で、窓のチェーンは止めない。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `workflow-files` | はい | - | 滞留 run を取り消す対象のワークフローのファイル名（空白区切り。例: nightly.yaml weekly.yaml） |
| `target-events` | いいえ | `schedule workflow_dispatch` | 対象のイベント（空白区切り） |

### resolve-window-cadence

呼び出し側の .github/ci-cadence.yaml の level と JST の曜日から、窓のどの部分を実行するかを解決する（判定は同梱の ci-cadence.sh）。イベント名はランナー既定の GITHUB_EVENT_NAME を読む。 呼び出し元で checkout 済みであること（ci-cadence.yaml を読むため）。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `window-name` | はい | - | 窓の名前。light-window / nightly-full / weekly-cold-create / weekly-coverage のいずれか（それ以外は失敗する） |

| 出力 | 説明 |
| --- | --- |
| `run_static_checks` | 静的検査を実行するか（true / false） |
| `run_validate` | validate を実行するか（true / false） |
| `run_frontend_e2e` | frontend E2E を実行するか（true / false） |
| `run_coverage` | カバレッジを実行するか（true / false） |
| `run_deploy_test` | deploy と E2E を実行するか（true / false） |

### resolve-window-last-green-sha

直近で成功した窓の run（schedule / workflow_dispatch）の headSha を解決する（triage の bisection 範囲用。判定は同梱の resolve-window-last-green-sha.sh） 。permissions の actions: read が要る。取得できなければ空を返す（fail-open）。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `workflow-file` | はい | - | 呼び出し元ワークフローのファイル名（例: nightly.yaml）。既定値は持たない（空なら失敗する） |

| 出力 | 説明 |
| --- | --- |
| `sha` | 直近で成功した窓の run の headSha（取れなければ空） |

### restore-pnpm-turbo-cache

pnpm store と turbo cache を Actions cache から復元する。焼き込みイメージでは焼いた lockfile との鮮度チェックを行い、結果を output で返す。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `turbo-cache-scope` | いいえ | （空） | turbo cache key の scope 部分（例: 'validate' / 'coverage'）。既存の Linux-turbo-<scope>- 接頭辞を変えない。`turbo-cache: 'false'` のときは不要。 |
| `turbo-cache` | いいえ | `true` | 'false' で turbo の Actions cache を復元しない。turbo リモートキャッシュへ接続したジョブ用 |
| `pnpm-store-cache` | いいえ | `true` | 'false' で pnpm store の Actions cache を復元しない。pnpm store を焼き込んだセルフホスト イメージ（/opt/pnpm-store）で走るジョブ用。turbo cache は `turbo-cache` で別に決める。 'false' のときは代わりに、焼いた lockfile（/opt/toolchain/pnpm-lock.yaml）と checkout の lockfile の sha256 を比べる鮮度チェックが走る（不一致は警告のみ）。 |

| 出力 | 説明 |
| --- | --- |
| `lockfile-drift-stale` | 焼いた lockfile と checkout の lockfile の不一致が 36 時間以上続いていれば 'true' |
| `lockfile-drift-age-hours` | lockfile がずれ始めてからの経過時間（時間。ずれていなければ空） |
| `baked-lockfile-sha` | ランナーイメージに焼いた lockfile のハッシュ |
| `repo-lockfile-sha` | ワークスペースの lockfile のハッシュ |

### runner-codebuild-run

ランナーのイメージ用 CodeBuild（イメージのビルド・切替）を起動して完了を待ち、status と exportedEnvironmentVariables を返す。build-id を渡すと起動せずに待つだけにする（別の処理が起動した切替ビルドの待ち） 。待ちは 90 回 × 20 秒 = 30 分。SUCCEEDED でも exported を読めない（取得失敗・空）ときは失敗する（照合と verify が黙って飛ぶのを防ぐ）。ランナーに aws CLI と認証情報が要る。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `project` | いいえ | （空） | CodeBuild プロジェクト名（build-id を渡すときは不要） |
| `source-version` | いいえ | （空） | ビルドするソースのバージョン（コミット SHA 等） |
| `env-override` | いいえ | （空） | --environment-variables-override に渡す 1 件（例: name=EC2_PATH,value=scheduled,type=PLAINTEXT） |
| `build-id` | いいえ | （空） | 起動済みのビルド ID（渡したら待つだけ） |

| 出力 | 説明 |
| --- | --- |
| `build-id` | 起動した（または待った）CodeBuild のビルド ID |
| `status` | ビルドの最終状態（SUCCEEDED / FAILED など） |
| `exported` | exportedEnvironmentVariables（JSON object。読めなければ {}） |

### runner-slack-notify

ランナーのイメージ切替の通知を Slack の webhook へ送る。本文の末尾に run の URL を付ける。webhook が未設定なら何もしない。送信失敗は fail-on-error=true なら step を失敗させ、 false なら ::error:: だけを出す。customer を渡すと本文の先頭に [顧客/環境] を付ける（省けば v0.1.0 と同じ本文）。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `webhook-url` | はい | - | Slack の Incoming Webhook URL（secrets から渡す。空なら送らない） |
| `text` | はい | - | 本文（何が起きたか・何をすべきか。run の URL は自動で末尾に付く） |
| `fail-on-error` | いいえ | `true` | 送信失敗で step を失敗させるか（true / false） |
| `customer` | いいえ | （空） | 本文の先頭の [顧客] に出す顧客のキー（空なら付けない） |
| `environment` | いいえ | （空） | [顧客/環境] の環境名（customer と一緒に使う。空なら省く） |
| `channel-kind` | いいえ | （空） | webhook のチャンネルの種別（incident / billing / ci / digest。メンションの規則に使う。空ならメンションなし） |
| `severity` | いいえ | （空） | 重大度（critical / warning / info。渡すと件名の前に印を付ける。空なら付けない） |

### runner-switch-result

切替用 CodeBuild（runner-codebuild-run の status / exported）の結果から EC2_SWITCH を判定し、 保留による停止・last-good への戻し・戻せなかった・ラベル不明・切替ビルドの失敗を Slack へ通知する。 built-tag を渡したら（定時経路）切替が選んだタグ・経路との一致も照合し、違えば ec2-switch=mismatch に して失敗する（verify・保留の対象を取り違えないため）。push 経路の EC2 タグは <SHA12> なので built-tag を渡さない。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `runbook-url` | はい | - | Slack 通知に付ける戻し手順（runbook）の URL |
| `label` | はい | - | Slack の本文の接頭辞（どの経路の切替か） |
| `webhook-url` | はい | - | Slack の Incoming Webhook URL（secrets から渡す。空なら送らない） |
| `status` | はい | - | 切替ビルドの buildStatus |
| `exported` | はい | - | 切替ビルドの exportedEnvironmentVariables（JSON） |
| `built-tag` | いいえ | （空） | 定時経路で build したタグ |
| `check-built-tag` | いいえ | `false` | 'true' なら（定時経路）タグ・経路の一致を照合する。built-tag が空でも照合を飛ばさず mismatch にする |
| `customer` | いいえ | （空） | 本文の先頭の [顧客] に出す顧客のキー（空なら付けない） |
| `environment` | いいえ | （空） | [顧客/環境] の環境名（customer と一緒に使う。空なら省く） |
| `channel-kind` | いいえ | （空） | webhook のチャンネルの種別（incident / billing / ci / digest。メンションの規則に使う。空ならメンションなし） |

| 出力 | 説明 |
| --- | --- |
| `ec2-switch` | 切替の判定結果（照合に合わなければ mismatch） |

### runner-verify-and-recover

ランナーのイメージ切替後に verify ワークフロー（入力 verify-workflow）を dispatch して 20 分を上限に待つ。合格なら呼び出し側の後続 step が last-good を記録する。 不合格なら hold-policy に従って、保留用の Lambda（入力 hold-function）でベースを保留し切替ビルドで戻すか、人手の戻しを Slack で依頼する。呼び出し側の job には actions: write と id-token: write が要る。 判定スクリプトは本リポジトリに同梱（checkout 不要）。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `runbook-url` | はい | - | Slack 通知に付ける戻し手順（runbook）の URL |
| `verify-workflow` | いいえ | `runner-image-verify.yaml` | dispatch する verify ワークフローのファイル名 |
| `verify-ref` | いいえ | `dev` | verify ワークフローを dispatch する ref |
| `github-token` | はい | - | verify ワークフローを dispatch・参照するトークン（actions: write が要る） |
| `role-to-assume` | はい | - | 切替の起動ロール（InvokeFunction / StartBuild / BatchGetBuilds） |
| `aws-region` | はい | - | AWS リージョン |
| `hold-function` | はい | - | ベースの保留と切替ビルドを起動する Lambda 関数名 |
| `webhook-url` | はい | - | Slack の Incoming Webhook URL（secrets から渡す。空なら送らない） |
| `label` | はい | - | Slack の本文の接頭辞（どの経路の切替か） |
| `hold-policy` | はい | - | always \| base-differs |
| `new-base-digest` | いいえ | （空） | 切り替えたイメージのベース digest（切替ビルドの NEW_BASE_DIGEST） |
| `last-good-base-digest` | いいえ | （空） | 切替前の last-good のベース digest（切替ビルドの LAST_GOOD_BASE_DIGEST） |
| `customer` | いいえ | （空） | 本文の先頭の [顧客] に出す顧客のキー（空なら付けない） |
| `environment` | いいえ | （空） | [顧客/環境] の環境名（customer と一緒に使う。空なら省く） |
| `channel-kind` | いいえ | （空） | webhook のチャンネルの種別（incident / billing / ci / digest。メンションの規則に使う。空ならメンションなし） |

### save-pnpm-turbo-cache

turbo cache と pnpm store cache を Actions cache へ保存する（restore-pnpm-turbo-cache と対で使う）。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `turbo-cache-scope` | はい | - | turbo cache key の scope 部分（例: 'validate' / 'coverage'）。既存の Linux-turbo-<scope>- 接頭辞を変えない。 |
| `save-turbo` | はい | - | 'true' のときだけ turbo cache を保存する |
| `save-pnpm` | いいえ | `false` | 'true' のときだけ pnpm store cache を保存する（焼き込みイメージ前提のジョブは省略する） |

### setup-toolchain

Install Node.js and pnpm (or the tools given in inputs.tools) from mise.toml

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `mise-cache` | いいえ | `true` | 'false' で mise の Actions cache（restore/save）を使わず、node と pnpm だけを入れる。node/pnpm を焼き込んだ セルフホストイメージ（MISE_DATA_DIR=/opt/mise）で走るジョブ用と、 焼き込みが無く node と pnpm だけで足りる Lambda ランナーのジョブ用（毎回取得する）。 install は node と pnpm に絞って残すため、イメージが古く mise.toml とずれても不足分だけ取得して動く。 セルフホストイメージの PATH は焼いた実体の固定パス（/opt/toolchain/bin・/opt/toolchain/node/bin）で、シムは mise-action が PATH 先頭へ足す。 |
| `tools` | いいえ | （空） | 入れるツールを空白区切りで絞る（例: 'aqua:aquasecurity/trivy'）。空なら従来どおり（mise-cache 'true' は mise.toml の全ツール、 'false' は node と pnpm）。指定したときは mise-cache の値によらず `mise install --locked <tools>` にする。 どのツールも mise.toml と mise.lock に置いておくこと（--locked と MISE_SAFE=1 は外さない）。 node・pnpm の版の表示は、ここに node・pnpm を含めたときだけ行う。 |

### trivy-fs

setup-toolchain（tools に aqua:aquasecurity/trivy）で入れた trivy で、lockfile の依存脆弱性を調べる。 指定した重大度以上が見つかれば失敗する。Trivy の取得と版の固定はしない（呼び出し側の mise.toml・mise.lock が持つ）。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `severity` | いいえ | `HIGH,CRITICAL` | 失敗にする重大度（カンマ区切り。UNKNOWN / LOW / MEDIUM / HIGH / CRITICAL） |
| `working-directory` | いいえ | `.` | 調べるディレクトリ（ワークスペースからの相対パス） |

### window-deadman-heartbeat

schedule 実行のときだけ、窓のデッドマン検知用のハートビートを SSM パラメータに書く。schedule かどうかは同梱の event-context.sh が GITHUB_EVENT_NAME から判定する。 permissions の id-token: write が要る。書き込みの失敗は warning（古い値のままデッドマン側が検知する）。

| 入力 | 必須 | 既定値 | 説明 |
| --- | --- | --- | --- |
| `role-name` | はい | - | ハートビートを書く IAM ロール名（arn:aws:iam::<aws-account-id>:role/<この値>） |
| `aws-account-id` | はい | - | ハートビートを書く AWS アカウント ID（secrets から渡す） |
| `aws-region` | はい | - | AWS リージョン |
| `parameter-root` | はい | - | CI 基盤の SSM パラメータのルート（この下の ci-notify/window-deadman-heartbeat に書く） |


## ライセンス

MIT（`LICENSE`）。
