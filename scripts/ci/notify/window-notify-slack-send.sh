#!/usr/bin/env bash
# window-notify-slack-send.sh — notify-window-slack-result の送信部（payload を組み立て、送り先を決めて送る）。
#
# payload の組み立ては同じディレクトリの window-notify-slack-payload.sh、送信は
# scripts/actions/slack-notify.sh が行う。ここは「どの webhook へ送るか（送らないか）」だけを決める。
# 送り先の振り分けをテスト（tests/window-notify-slack-send.test.sh）で確かめるため、
# action.yml のインラインから切り出した。
#
# 送り先:
#   - isDailySummary=true（full 窓の全 success・意図した skip・cadence skip、light 窓の全 success）
#       DIGEST_WEBHOOK_URL があれば digest へ、無ければ送らない。
#   - isDetectionSuccess=true（flaky 検出窓でチェーンが全 success かつ test=success）
#       DIGEST_WEBHOOK_URL があれば digest へ、無ければ従来どおり ALERT_WEBHOOK_URL へ。
#   - それ以外（失敗・キャンセル・degraded）
#       ALERT_WEBHOOK_URL へ。
#
# env: notify-window-slack-result/action.yml が渡すもの（ALERT_WEBHOOK_URL / DIGEST_WEBHOOK_URL /
#   CUSTOMER / ENVIRONMENT / CHANNEL_KIND / INCLUDE_BREAKDOWN と内訳の *_RESULT、ほか
#   window-notify-slack-payload.sh が読むもの）。
# 送信の失敗は warning のみで exit 0（窓の結果そのものは変えない）。webhook の URL は出さない。

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

is_daily="false"
is_detection_success="false"
if payload_full="$(bash "${SCRIPT_DIR}/window-notify-slack-payload.sh")" && [ -n "$payload_full" ] \
    && payload="$(printf '%s' "$payload_full" | jq -c '{text: .text}')" \
    && is_daily="$(printf '%s' "$payload_full" | jq -r '.isDailySummary // false')" \
    && is_detection_success="$(printf '%s' "$payload_full" | jq -r '.isDetectionSuccess // false')"
then
  : # payload / is_daily / is_detection_success は条件式内で設定済み
else
  echo "::warning::window-notify-slack-payload.sh failed or produced no output; sending a degraded fallback notification instead of silently dropping it" >&2
  payload=$(printf '{"text":"%s Window notification degraded (payload generation failed)\\nrepo: %s\\nrun: %s"}' \
    ':warning:' "${WINDOW_REPO:-}" "${RUN_URL:-}")
  is_daily="false"
  is_detection_success="false"
fi

if [ "${INCLUDE_BREAKDOWN:-}" = "true" ]; then
  if [ -n "${TRIVY_RESULT:-}" ]; then
    security_part="security-checks: ${SECURITY_CHECKS_RESULT:-n/a} / trivy: ${TRIVY_RESULT}"
  else
    security_part="security-checks: ${SECURITY_CHECKS_RESULT:-n/a}"
  fi
  breakdown_line="validate: ${VALIDATE_RESULT:-n/a} / csp-check: ${CSP_CHECK_RESULT:-n/a} / ${security_part} / lint-checks (shellcheck,shell-test-suite,runtime-version-drift): ${LINT_CHECKS_RESULT:-n/a}"
  if payload_with_breakdown="$(printf '%s' "$payload" | jq --arg extra "$breakdown_line" -c '.text += "\n" + $extra')" \
      && [ -n "$payload_with_breakdown" ]
  then
    payload="$payload_with_breakdown"
  else
    echo "::warning::failed to append per-job breakdown line to Slack payload; sending without it" >&2
  fi
fi

# 全チェーン success の daily summary（と cadence スキップ日）は、digest の webhook があればそちらへ送り、
# 無ければ通知しない。flaky 検出窓の全 success は、digest の webhook があればそちらへ、無ければ従来どおり
# webhook-url へ送る（v0.2.0 までの呼び出しの挙動を変えない）。失敗・degraded は webhook-url へ送る。
channel="${CHANNEL_KIND:-}"
if [ "$is_daily" = "true" ]; then
  if [ -z "${DIGEST_WEBHOOK_URL:-}" ] || [ -z "$(printf '%s' "$payload" | jq -r '.text // ""')" ]; then
    echo "Window succeeded (daily summary): Slack notification suppressed"
    exit 0
  fi
  export SLACK_WEBHOOK_URL="${DIGEST_WEBHOOK_URL}"
  channel=digest
elif [ "$is_detection_success" = "true" ] && [ -n "${DIGEST_WEBHOOK_URL:-}" ]; then
  echo "Flaky detection window succeeded: sending the summary to the digest webhook"
  export SLACK_WEBHOOK_URL="${DIGEST_WEBHOOK_URL}"
  channel=digest
else
  export SLACK_WEBHOOK_URL="${ALERT_WEBHOOK_URL:-}"
fi

payload_file="$(mktemp)"
trap 'rm -f "$payload_file"' EXIT
printf '%s' "$payload" >"$payload_file"
# 送信の失敗・引数の誤りは warning だけ（窓の結果そのものは変えない）。
bash "${SCRIPT_DIR}/../../actions/slack-notify.sh" --payload-file "$payload_file" \
  --customer "${CUSTOMER:-}" --environment "${ENVIRONMENT:-}" --channel "$channel" --on-failure warning \
  || echo "::warning::slack-notify.sh exited non-zero; window result itself is unaffected"
exit 0
