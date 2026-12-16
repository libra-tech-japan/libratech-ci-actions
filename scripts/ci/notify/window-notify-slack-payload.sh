#!/usr/bin/env bash
# window-notify-slack-payload.sh — pure payload formatter for the full/detection window Slack
# result notification (called from the notify-window-slack-result action).
#
# This script ONLY prints a JSON payload ({"text": "..."}) to stdout. It NEVER calls curl, gh, or
# any network/external command -- it is a pure function from "window chain result" env vars to the
# Slack payload the caller POSTs. That keeps
# it fully offline-testable (tests/window-notify-slack-payload.test.sh) and keeps the EMOJI/
# HEADLINE branching (previously inline `run:` bash in the workflow) in one reviewable, testable
# place instead of growing unbounded inside YAML.
#
# Background:  collapsed the shared e2e environment's deploy+E2E from every
# push(dev) to a once-daily window. When the window goes red, the failure could be caused by any
# merge from the whole day (bisection got a lot harder). This script adds a commit-range line
# (last known-good commit -> this window's commit) to the notification so a human doesn't have to
# hunt through run history before starting to bisect. Resolving that last-green commit is a
# *separate* concern (scripts/ci/decide/resolve-window-last-green-sha.sh queries `gh run list`) -- it is
# intentionally not done here, so this formatter never needs network access and stays trivially
# testable. When the caller could not resolve a last-green commit (query failure, no prior
# success, etc.), it passes WINDOW_LAST_GREEN_SHA unset/empty and this script degrades to an "n/a"
# range line rather than omitting the notification (fail-open: a triage-range failure must never
# suppress the notification itself).
#
# Required env:
#   MODE_LIST            resolved detection window mode ("full" for the daily E2E window; "light"
#                          for light-window.yaml's static analysis; any other value
#                          for burn-in/shuffle flaky-detection windows)
#   RUN_URL              GitHub Actions run URL for this window
#   WINDOW_REPO           "<owner>/<repo>" (github.repository)
#   WINDOW_COMMIT_SHA     dev HEAD SHA this window ran against (github.sha)
#
# Optional env (chain job results; each is one of success|failure|cancelled|skipped|""):
#   PREFLIGHT_RESULT CHANGES_RESULT CI_RESULT DEPLOY_RESULT TEST_RESULT
#   E2E_SCOPE                       display value for the E2E scope (default: "n/a" when unset)
#   BACKEND_DEPLOY_NEEDED          "true"/"false"/"" (needs.changes.outputs.
#                                   backend_deploy_needed). When DEPLOY_RESULT="skipped" AND this
#                                   is exactly "false", the skip is intentional (backend deploy
#                                   paths not touched, path-sensing) and must NOT be
#                                   reported as a window failure. Any other value (including
#                                   unset/empty) keeps the pre-existing fail-closed behavior: a
#                                   skipped deploy is treated as a broken chain.
#   CADENCE_SKIPPED                 "true"/"" (needs.changes.outputs.run_validate ==
#                                   'false' && needs.changes.outputs.run_deploy_test == 'false',
#                                   evaluated by the caller workflow). When MODE_LIST="full" AND
#                                   this is exactly "true", the current CI cadence level
#                                   (.github/ci-cadence.yaml) intentionally skipped this window's
#                                   validate/deploy/test today -- report it as a daily-summary
#                                   skip, not a failure, regardless of what CI_RESULT/DEPLOY_RESULT/
#                                   TEST_RESULT look like (they reflect jobs that never ran). Any
#                                   other value (including unset/empty) keeps the pre-existing
#                                   fail-closed behavior.
#
# Optional env ( commit-range triage):
#   WINDOW_LAST_GREEN_SHA           headSha of the most recent prior successful full-window run,
#                                   as resolved by scripts/ci/decide/resolve-window-last-green-sha.sh. When
#                                   unset/empty, the range line degrades to "n/a" instead of being
#                                   omitted (so triage doesn't silently miss the fact that the
#                                   automatic resolution failed).
#   WINDOW_SERVER_URL              GitHub server URL used to build the compare link (default:
#                                   https://github.com; github.server_url in the workflow).
#
# Optional env (webapi unit-test shuffle job):
#   WEBAPI_SHUFFLE_JOB_RESULT      shuffle job 自体の result。success のときだけ「観測モードの step outcome」と書く。
#   WEBAPI_SHUFFLE_RESULT          job result（success|failure|cancelled|skipped|""）。"failure" の
#                                   ときだけ seed・落ちたファイル・再現コマンドを本文へ載せ、
#                                   isDailySummary を false に倒す（観測ジョブの失敗を日次サマリの
#                                   送信停止で握り潰さない）。それ以外の値では何も足さない。
#   WEBAPI_SHUFFLE_SEED            vitest --sequence.seed に渡した seed
#   WEBAPI_SHUFFLE_FAILED_FILES    落ちたテストファイル（改行区切り）。先頭 5 件だけ載せ、残りは件数のみ
#   WEBAPI_SHUFFLE_REPRO           手元で同じ順序を再現する 1 行コマンド（呼び出し側が
#                                   組み立てて渡す。ここでは組み立てない）
#
# The commit-range line is appended for every non-"daily summary" outcome (window FAILED, or a
# burn-in/shuffle detection window's own informational/failed result) but intentionally omitted
# from both daily-summary outcomes: "Full E2E window succeeded (daily summary)" (on an all-green
# day there is nothing to bisect) and the "Full E2E window skipped — backend deploy
# paths not touched (daily summary)" outcome (deploy/test never ran, so there is nothing to
# bisect either). Printing a range there would misleadingly imply something needs investigating.
#
# Usage: bash scripts/ci/notify/window-notify-slack-payload.sh
#   stdout: JSON {"text": "...", "isDailySummary": true|false} on success
#     `isDailySummary` is true for the all-green "daily summary" outcome
#     (headline == "Full E2E window succeeded (daily summary)") AND for the  S3
#     intentional-skip outcome (headline == "Full E2E window skipped — backend deploy paths
#     not touched (daily summary)"), AND for the two light-window (MODE_LIST=light)
#     outcomes: security-checks and lint-checks both success, or CADENCE_SKIPPED=true. All of
#     these are silent (notify-window-slack-result does not send them) because there is nothing
#     to investigate. Every other outcome (failure, detection-window result, any non-success
#     light-window result) stays on the notification channel
#     -- decided once here rather than re-derived from the chain result env vars a second time
#     in the workflow (single source of truth for the branch).
#   stdout には `isDetectionSuccess`（true|false）も載る。flaky 検出窓（MODE_LIST が full でも light
#     でもない、空でない窓）でチェーンが全 success かつ TEST_RESULT=success のときだけ true。
#     notify-window-slack-result は、digest-webhook-url が渡されていればこの結果を digest へ送り、
#     渡されていなければ従来どおり webhook-url へ送る（isDailySummary と違い、送らずに捨てはしない）。
#     webapi 単体シャッフルが failure / cancelled のときは false に倒す。
#   exit 0: payload printed
#   exit 1: usage error (missing required env)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/slack-mrkdwn.sh
source "${SCRIPT_DIR}/../../lib/slack-mrkdwn.sh"

# MODE_LIST is NOT required: it is a job *output* (needs.changes.outputs.mode_list in the
# workflow), not a context value, so it can legitimately be an empty string when the `changes`
# job itself failed/was skipped upstream of this always()-run job. An empty MODE_LIST must fall
# through to the burn-in/shuffle branch below (same tolerance the inline bash this replaced had:
# `[[ "${MODE_LIST}" != "full" ]]` is true for an empty string too) rather than hard-fail the
# whole notification — a caller bug here must not swallow the Slack message.
: "${RUN_URL:?RUN_URL is required}"
: "${WINDOW_REPO:?WINDOW_REPO is required}"
: "${WINDOW_COMMIT_SHA:?WINDOW_COMMIT_SHA is required}"

mode_list="${MODE_LIST:-}"
preflight="${PREFLIGHT_RESULT:-}"
changes="${CHANGES_RESULT:-}"
ci="${CI_RESULT:-}"
deploy="${DEPLOY_RESULT:-}"
test_result="${TEST_RESULT:-}"
e2e_scope="${E2E_SCOPE:-n/a}"
last_green_sha="${WINDOW_LAST_GREEN_SHA:-}"
server_url="${WINDOW_SERVER_URL:-https://github.com}"
backend_deploy_needed="${BACKEND_DEPLOY_NEEDED:-}"
cadence_skipped="${CADENCE_SKIPPED:-}"

# 先頭の改行込みで commit range 行を出す（full / detection 窓と light 窓で共有する）。
commit_range_line() {
  if [ -n "$last_green_sha" ]; then
    local compare_url="${server_url}/${WINDOW_REPO}/compare/${last_green_sha}...${WINDOW_COMMIT_SHA}"
    printf '\n%s' "commit range (bisect from last green): ${last_green_sha:0:7}...${WINDOW_COMMIT_SHA:0:7} — $(mrkdwn_link "$compare_url" "差分を見る")"
  else
    printf '\n%s' "commit range: n/a (could not resolve the last known-good window run)"
  fi
}

# light 窓（light-window.yaml）は静的解析 2 job だけで判定する。両方 success か cadence skip の
# 日だけ送らず、それ以外（failure / cancelled / skipped / 空）は fail-closed で FAILED にする。
if [ "$mode_list" = "light" ]; then
  security="${SECURITY_CHECKS_RESULT:-}"
  lint="${LINT_CHECKS_RESULT:-}"
  if [ "$cadence_skipped" = "true" ] || { [ "$security" = "success" ] && [ "$lint" = "success" ]; }; then
    jq -n '{text: "", isDailySummary: true}'
    exit 0
  fi
  rerun_url="${server_url}/${WINDOW_REPO}/actions/workflows/${RERUN_WORKFLOW:-light-window.yaml}"
  text=":rotating_light: Light window (static analysis) FAILED
repo: ${WINDOW_REPO}
security-checks: ${security:-n/a}
lint-checks (shellcheck,shell-test-suite,runtime-version-drift): ${lint:-n/a}
run: $(mrkdwn_link "$RUN_URL" "詳細を見る") / 再実行: $(mrkdwn_link "$rerun_url" "${RERUN_WORKFLOW:-light-window.yaml} を workflow_dispatch")$(commit_range_line)"
  jq -n --arg text "$text" '{text: $text, isDailySummary: false}'
  exit 0
fi

# a skipped `deploy` job is only an intentional (non-failure) skip when the
# `changes` job explicitly resolved backend_deploy_needed to "false" (backend deploy paths not
# touched, path-sensing). Any other value — including unset/empty (e.g. the `changes`
# job itself failed upstream) — must keep failing closed: a skipped deploy chain stays a failure
# unless we positively know it was skipped on purpose.
#
# The same "DEPLOY_RESULT=skipped AND backend_deploy_needed=false" concept is also checked in
# .github/workflows/nightly-full.yaml's `full-window-gate` job (the `if [ "${DEPLOY_RESULT}" =
# "skipped" ] && [ "${BACKEND_DEPLOY_NEEDED}" = "false" ]` branch there — both bash, no language
# boundary). Not shared into one function: `full-window-gate` has no checkout step (it's a
# checkout-free pure-bash aggregation job by design), so it cannot `source` an external .sh file
# — the constraint is the missing checkout, not YAML vs. shell.
backend_deploy_intentionally_skipped() {
  [ "$deploy" = "skipped" ] && [ "$backend_deploy_needed" = "false" ]
}

all_success() {
  [ "$preflight" = "success" ] && [ "$changes" = "success" ] &&
    [ "$ci" = "success" ] &&
    { [ "$deploy" = "success" ] || backend_deploy_intentionally_skipped; }
}

is_daily_summary="false"
is_detection_success="false"
window_failed="false"
if [ "$mode_list" != "full" ]; then
  # burn-in/shuffle detection windows (mode_list doesn't include "full") intentionally
  # let `test` fail when it finds a flaky test -- that is the expected outcome, not "dev is
  # broken". Use a distinct headline/emoji so this isn't mistaken for a full-window failure.
  if all_success; then
    emoji=':mag:'
    headline="Flaky detection window (${mode_list}) completed — test result: ${test_result} (informational; quarantine/自動起票は非スコープ)"
    # MODE_LIST が空（changes の出力が取れない）ときは窓の種類が分からないため、digest へは倒さない。
    if [ "$test_result" = "success" ] && [ -n "$mode_list" ]; then
      is_detection_success="true"
    fi
  else
    emoji=':rotating_light:'
    headline="Flaky detection window (${mode_list}) chain FAILED before test ran"
  fi
elif [ "$cadence_skipped" = "true" ] && [ "$preflight" = "success" ] && [ "$changes" = "success" ]; then
  # the current CI cadence level (.github/ci-cadence.yaml) intentionally skipped this
  # window's validate/deploy/test today (preflight and changes still ran, so those two staying
  # "success" is what tells us this is a scheduled skip rather than an upstream failure that
  # happens to also carry CADENCE_SKIPPED). CI_RESULT/DEPLOY_RESULT/TEST_RESULT reflect jobs that
  # never ran and must not be read as a failure -- same reasoning as the branch below.
  emoji=':zzz:'
  headline='Full E2E window skipped — not scheduled at the current CI cadence level (daily summary)'
  is_daily_summary="true"
elif backend_deploy_intentionally_skipped && all_success; then
  # backend deploy paths were not touched, so `deploy`/`test` were intentionally
  # skipped (not run, not failed). Reusing the "succeeded" headline would misleadingly imply E2E
  # ran and passed when it never ran at all (same reasoning as the  detection-window
  # headline split above) — use a distinct headline while still treating it as a daily summary
  # (not sent, see notify-window-slack-result) and omitting the bisect range line, since there is
  # nothing to bisect.
  emoji=':fast_forward:'
  headline='Full E2E window skipped — backend deploy paths not touched (daily summary)'
  is_daily_summary="true"
elif all_success && [ "$test_result" = "success" ]; then
  emoji=':white_check_mark:'
  headline='Full E2E window succeeded (daily summary)'
  is_daily_summary="true"
else
  emoji=':rotating_light:'
  headline='Full E2E window FAILED'
  window_failed="true"
fi

# webapi 単体シャッフルは deploy/gate を止めない観測ジョブ。窓チェーンが green
# （= 日次サマリで送信停止）の日にだけ落ちても通知が消えないよう、ここで送信側へ倒す。
shuffle_result="${WEBAPI_SHUFFLE_RESULT:-}"
shuffle_line=""
# cancelled（job の timeout / cancel）も失敗扱いで送る。消えるより鳴るほうを選ぶ。
if [ "$shuffle_result" = "failure" ] || [ "$shuffle_result" = "cancelled" ]; then
  is_detection_success="false"
  if [ "$is_daily_summary" = "true" ]; then
    emoji=':warning:'
    headline="webapi unit shuffle ${shuffle_result} (window chain itself green/skipped)"
    is_daily_summary="false"
  fi
  shuffle_max_files=5
  shuffle_total=0
  shuffle_shown=""
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    shuffle_total=$((shuffle_total + 1))
    if [ "$shuffle_total" -le "$shuffle_max_files" ]; then
      shuffle_shown="${shuffle_shown}"$'\n'"  - ${f}"
    fi
  done <<<"${WEBAPI_SHUFFLE_FAILED_FILES:-}"
  if [ "$shuffle_total" -gt "$shuffle_max_files" ]; then
    shuffle_shown="${shuffle_shown}"$'\n'"  - …他 $((shuffle_total - shuffle_max_files)) 件"
  fi
  [ "$shuffle_total" -gt 0 ] || shuffle_shown=$'\n'"  - (失敗ファイルを特定できず。run の Step Summary を見る)"
  shuffle_seed="${WEBAPI_SHUFFLE_SEED:-n/a}"
  shuffle_dispatch_url="${server_url}/${WINDOW_REPO}/actions/workflows/${SHUFFLE_WORKFLOW:-_webapi-unit-shuffle.yaml}"
  # 「job は緑のまま」と書けるのは job が success で step の outcome が落ちたときだけ。
  # job 自体が落ちた・cancel された（action.yml は job の result をそのまま渡す）ときは job の結果として書く。
  if [ "${WEBAPI_SHUFFLE_JOB_RESULT:-}" = "success" ]; then
    shuffle_label="webapi 単体シャッフル: 観測モードの step outcome=${shuffle_result}（job の conclusion は緑のまま。順序依存の疑い）"
  else
    shuffle_label="webapi 単体シャッフル job ${shuffle_result}（job 自体が完走していない。順序依存とは限らない）"
  fi
  shuffle_line=$'\n'"${shuffle_label}: seed=${shuffle_seed}
落ちたファイル（${shuffle_total} 件）:${shuffle_shown}
再現（手元で 1 行）: \`${WEBAPI_SHUFFLE_REPRO:-n/a}\`
CI で再実行: $(mrkdwn_link "$shuffle_dispatch_url" "seed=${shuffle_seed} で再実行")"
fi

# full 窓で backend E2E が走らなかった（test が success でも failure でもない）ことを明示する。
# 窓の赤が「E2E の赤」なのか「E2E が一度も走っていない」のかを、本文だけで見分けられるようにする。
# 窓の判定が FAILED のときだけ出す（意図的 skip・cadence skip の日は上流に失敗が無い）。
# cancelled は途中まで走った可能性があるため「未実行」ではなく「中断」と書く。
e2e_line=""
if [ "$window_failed" = "true" ] && [ "$test_result" != "success" ] && [ "$test_result" != "failure" ]; then
  if [ "$test_result" = "cancelled" ]; then
    e2e_line=$'\n'"backend E2E 中断（deploy=${deploy:-n/a} / test=cancelled）— 合否は出ていない。timeout / cancel の原因を見て再実行する"
  else
    e2e_line=$'\n'"backend E2E 未実行（deploy=${deploy:-n/a} / test=${test_result:-n/a}）— E2E の合否は出ていない。上流の失敗を直して再実行する"
  fi
fi

# lint-checks には実行時版ズレ検査（runtime-version-drift）が入っている。ズレはコードの
# fix / revert では直らないため、赤のときは復旧の導線を 1 行出す（shellcheck 等の赤なら無視してよい）。
drift_line=""
if [ "${LINT_CHECKS_RESULT:-}" = "failure" ]; then
  drift_line=$'\n'"lint-checks 赤 — イメージ版ズレの場合: $(mrkdwn_link "${server_url}/${WINDOW_REPO}/actions/workflows/${REBUILD_WORKFLOW:-runner-image.yaml}" "${REBUILD_WORKFLOW:-runner-image.yaml} を workflow_dispatch") → 切替後に窓を再実行（revert では直らない）"
fi

range_line=""
if [ "$is_daily_summary" != "true" ]; then
  range_line="$(commit_range_line)"
fi

# 生 URL の羅列にせず mrkdwn リンクにする（スマートフォンで押せるリンクにするため）。
text="${emoji} ${headline}
repo: ${WINDOW_REPO}
preflight: ${preflight} / changes: ${changes} / ci: ${ci} / deploy: ${deploy} / test: ${test_result} (scope: ${e2e_scope})
run: $(mrkdwn_link "$RUN_URL" "詳細を見る")${e2e_line}${drift_line}${range_line}${shuffle_line}"

jq -n --arg text "$text" --argjson isDailySummary "$is_daily_summary" \
  --argjson isDetectionSuccess "$is_detection_success" \
  '{text: $text, isDailySummary: $isDailySummary, isDetectionSuccess: $isDetectionSuccess}'
