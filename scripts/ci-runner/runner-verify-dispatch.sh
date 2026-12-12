#!/usr/bin/env bash
# =============================================================================
# runner-image-verify.yaml を dispatch する（.github/actions/runner-verify-and-recover から呼ぶ）。
# GitHub API の一時エラー（HTTP 502 等）で即死すると、verify が起動していないのに「verify 失敗」と
# 誤報するため、再試行する。再試行の前に、502 でも実はイベントが作られていた可能性を考え、
# CORRELATION_ID の run が既にあれば成功扱いにして再 dispatch しない（二重起動防止）。
#
# 必須 env: GITHUB_REPOSITORY / CORRELATION_ID（gh の認証は GH_TOKEN）
# 任意 env: RUNNER_VERIFY_DISPATCH_ATTEMPTS（既定 3）/ RUNNER_VERIFY_DISPATCH_WAIT_SECONDS
#   （待ちの基準秒。既定 15。n 回目の失敗後は基準×n 秒待つ → 15s, 30s）
# 引数: なし = dispatch / find = run ID を探して stdout へ出すだけ（無ければ空・exit 0）
# exit: 0 = dispatch 済み / 3 = 全試行で dispatch 失敗 / その他 = 入力不備
# bash 3.2 互換。
# Run: bash scripts/ci-runner/runner-verify-dispatch.sh
# =============================================================================
set -euo pipefail

: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${CORRELATION_ID:?CORRELATION_ID is required}"
ATTEMPTS="${RUNNER_VERIFY_DISPATCH_ATTEMPTS:-3}"
WAIT_BASE="${RUNNER_VERIFY_DISPATCH_WAIT_SECONDS:-15}"

# CORRELATION_ID を表題末尾に持つ verify run の ID（無ければ空）
# verify ワークフローのファイル名と dispatch する ref（呼び出し側の入力から env で渡す）。
VERIFY_WORKFLOW="${VERIFY_WORKFLOW:-runner-image-verify.yaml}"
VERIFY_REF="${VERIFY_REF:-dev}"

find_run() {
  gh run list --repo "$GITHUB_REPOSITORY" --workflow "$VERIFY_WORKFLOW" --event workflow_dispatch \
    --limit 20 --json databaseId,displayTitle \
    --jq "map(select(.displayTitle | endswith(\" ${CORRELATION_ID}\"))) | .[0].databaseId // empty"
}

# find モード: run を探すだけ（ID を stdout へ。無ければ空で exit 0）。action のポーリングが使う。
if [ "${1:-}" = find ]; then
  find_run
  exit 0
fi

i=1
while [ "$i" -le "$ATTEMPTS" ]; do
  if gh workflow run "$VERIFY_WORKFLOW" --repo "$GITHUB_REPOSITORY" --ref "$VERIFY_REF" -f correlation_id="$CORRELATION_ID"; then
    echo "verify dispatched (attempt ${i}/${ATTEMPTS})"
    exit 0
  fi
  echo "::warning::${VERIFY_WORKFLOW} の dispatch に失敗しました (attempt ${i}/${ATTEMPTS})" >&2
  # 最後の試行の後も確かめる（502 でもイベントが作られていれば未起動ではない）。再 dispatch はしない
  sleep $((WAIT_BASE * i))
  # run list 自体の一時エラーは「run 無し」とみなして再 dispatch へ進む
  RUN_ID="$(find_run || true)"
  if [ -n "$RUN_ID" ]; then
    echo "verify run ${RUN_ID} は既に作られていたため再 dispatch しません"
    exit 0
  fi
  i=$((i + 1))
done

echo "::error::${VERIFY_WORKFLOW} を ${ATTEMPTS} 回 dispatch できませんでした（GitHub API の失敗。verify は未起動）" >&2
exit 3
