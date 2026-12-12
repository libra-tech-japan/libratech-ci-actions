#!/usr/bin/env bash
# runner-slack-notify アクションの本体。入力は env で受ける（action.yml と、同じリポジトリの他アクションから共用）。
set -uo pipefail
echo "Slack: ${TEXT}"
[ -n "${SLACK_WEBHOOK_URL:-}" ] || exit 0
if ! jq -n --arg t "${TEXT} ${RUN_URL}" '{text: $t}' \
  | curl --max-time 10 -sf -X POST -H 'Content-type: application/json' --data @- "$SLACK_WEBHOOK_URL"; then
  echo "::error::Slack notification failed to send (curl error)" >&2
  [ "$FAIL_ON_ERROR" = true ] && exit 1
fi
exit 0
