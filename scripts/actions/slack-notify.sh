#!/usr/bin/env bash
# Slack の Incoming Webhook へ送る、本リポジトリで唯一の送信口。
# Slack へ送る action（runner-slack-notify・runner-switch-result・runner-verify-and-recover・
# notify-window-slack-result・notify-lockfile-drift・notify-unverified-merges）はすべてこれを呼ぶ。
#
# 本文の書式とチャンネルの種別は、通知の設計（「共通の送信モジュール」の節）に合わせる。
# 入出力の例は tests/fixtures/slack-notify-format-examples.json。TypeScript 版の formatSlackText も
# 同じ形（notice → text）の例で試す。書式を変えるときは両方と例を同時に直す。
#
#   [<顧客>/<環境>] <印> <件名> <メンション>
#   <行 1>
#   <ラベル 1>: <URL 1>
#
# 使い方:
#   SLACK_WEBHOOK_URL=... slack-notify.sh --title <件名> [--customer <キー>] [--environment <環境>]
#     [--channel incident|billing|ci|digest] [--severity critical|warning|info]
#     [--line <行>]... [--link <ラベル>=<URL>]... [--run-url <URL>] [--on-failure fail|error|warning]
#   SLACK_WEBHOOK_URL=... slack-notify.sh --payload-file <{"text": ...} の JSON> [--customer ...] ...
#   slack-notify.sh --print ...   # 送らずに本文だけを出す（書式の確認用）
#
# - 値が空の任意引数は、渡さなかったのと同じに扱う（action.yml から入力をそのまま渡せるように）。
# - --customer を省くと先頭の [顧客] を付けない（v0.1.0 までの本文と同じ。既存の呼び出し側を壊さない）。
#   このとき --run-url は件名（複数行なら全体）の末尾に空白区切りで付く。--customer があれば「run: <URL>」の行になる。
# - --payload-file の .text や複数行の件名は、1 行目にだけ上の書式の先頭・印・メンションを足して送る。
# - --severity を渡したときだけ印を付ける。--channel と --severity が揃ったときだけメンションを付ける
#   （incident は critical で <!channel>、billing は critical と warning で <!here>、ci と digest は付けない）。
# - webhook は環境変数 SLACK_WEBHOOK_URL でだけ受ける。空なら送らずに exit 0。
#   URL は curl の引数に置かず（プロセス一覧に出さない）、curl の出力も捨てる。ログと失敗の文言には
#   curl の終了コードと HTTP ステータスだけを出す（tests/slack-notify.test.sh で確かめる）。
# - HTTP 429 は 1 回だけ待って送り直す（待ち秒は SLACK_NOTIFY_RETRY_WAIT_SECONDS、既定 1）。
# - 送信の失敗: --on-failure fail（既定）は ::error:: を出して exit 1、error は ::error:: だけ、
#   warning は ::warning:: だけを出して exit 0。
# - 飾り（--channel・--severity・--customer・--environment・--link の形）の値の誤りは warning を出し、
#   その飾りを外して送る（設定の誤りで通知そのものを消さない）。件名が無いなどの誤りは exit 2。
set -uo pipefail
set +x # 呼び出し側が xtrace を有効にしていても、webhook を展開した行を出さない。

usage() {
  echo "::error::slack-notify: $1" >&2
  exit 2
}

title="" customer="" environment="" channel="" severity="" run_url="" payload_file=""
on_failure="fail" print_only=false
lines=() links=()

while [ $# -gt 0 ]; do
  case "$1" in
    --title | --customer | --environment | --channel | --severity | --line | --link | --run-url | --payload-file | --on-failure)
      [ $# -ge 2 ] || usage "$1 には値が要ります"
      case "$1" in
        --title) title="$2" ;;
        --customer) customer="$2" ;;
        --environment) environment="$2" ;;
        --channel) channel="$2" ;;
        --severity) severity="$2" ;;
        --line) lines+=("$2") ;;
        --link) [ -z "$2" ] || links+=("$2") ;;
        --run-url) run_url="$2" ;;
        --payload-file) payload_file="$2" ;;
        --on-failure) on_failure="$2" ;;
      esac
      shift 2
      ;;
    --print)
      print_only=true
      shift
      ;;
    *) usage "unknown argument: $1" ;;
  esac
done

case "$on_failure" in fail | error | warning) ;; *) usage "unknown on-failure: ${on_failure}" ;; esac

# 先頭・印・メンション（飾り）の値の誤りでは通知を止めない。warning を出し、その飾りを外して送る。
degrade() {
  echo "::warning::slack-notify: $1" >&2
}
case "$channel" in '' | incident | billing | ci | digest) ;; *)
  degrade "unknown channel: ${channel}（メンションを付けずに送ります）"
  channel=""
  ;;
esac
case "$severity" in '' | critical | warning | info) ;; *)
  degrade "unknown severity: ${severity}（印を付けずに送ります）"
  severity=""
  ;;
esac
case "${customer}${environment}" in *$'\n'* | *$'\r'*)
  degrade "customer・environment に改行を含められません（[顧客/環境] を付けずに送ります）"
  customer="" environment=""
  ;;
esac
if [ -n "$environment" ] && [ -z "$customer" ]; then
  degrade "--environment は --customer と一緒に渡してください（環境を付けずに送ります）"
  environment=""
fi

if [ -n "$payload_file" ]; then
  [ -z "$title" ] && [ ${#lines[@]} -eq 0 ] && [ ${#links[@]} -eq 0 ] && [ -z "$run_url" ] \
    || usage "--payload-file と --title/--line/--link/--run-url は同時に使えません"
  [ -r "$payload_file" ] || usage "payload file を読めません: ${payload_file}"
  title="$(jq -er '.text | strings' "$payload_file")" || usage "payload に文字列の .text がありません"
  [ -n "$title" ] || usage "payload の .text が空です"
else
  [ -n "$title" ] || usage "--title は必須です"
fi

# --- 本文を組み立てる ---------------------------------------------------------
icon=""
case "$severity" in
  critical) icon=":red_circle:" ;;
  warning) icon=":large_orange_circle:" ;;
  info) icon=":large_green_circle:" ;;
esac
mention=""
if [ "$channel" = incident ] && [ "$severity" = critical ]; then
  mention="<!channel>"
elif [ "$channel" = billing ] && { [ "$severity" = critical ] || [ "$severity" = warning ]; }; then
  mention="<!here>"
fi

if [ -n "$run_url" ]; then
  if [ -n "$customer" ]; then
    links+=("run=${run_url}")
  else
    # v0.1.0 の本文（"${TEXT} ${RUN_URL}"）と同じ。複数行の件名でも本文全体の末尾に付ける。
    title="${title} ${run_url}"
  fi
fi
# 1 行目と 2 行目以降に分け、1 行目にだけ先頭・印・メンションを付ける（--payload-file や複数行の件名）。
first="${title%%$'\n'*}"
rest="${title#"$first"}"
head=""
[ -z "$customer" ] || head="[${customer}${environment:+/${environment}}]"
for part in "$icon" "$first" "$mention"; do
  [ -n "$part" ] || continue
  head="${head:+${head} }${part}"
done
text="${head}${rest}"
for l in ${lines[@]+"${lines[@]}"}; do
  text="${text}"$'\n'"${l}"
done
for l in ${links[@]+"${links[@]}"}; do
  case "$l" in
    *=*) text="${text}"$'\n'"${l%%=*}: ${l#*=}" ;;
    *)
      degrade "--link は <ラベル>=<URL> の形で渡してください（そのまま 1 行として送ります）"
      text="${text}"$'\n'"${l}"
      ;;
  esac
done

if [ "$print_only" = true ]; then
  printf '%s\n' "$text"
  exit 0
fi

echo "Slack: ${text}"
if [ -z "${SLACK_WEBHOOK_URL:-}" ]; then
  echo "Slack: webhook が未設定のため送りません"
  exit 0
fi

report_failure() {
  case "$on_failure" in
    warning) echo "::warning::Slack notification failed to send ($1)" >&2 ;;
    *) echo "::error::Slack notification failed to send ($1)" >&2 ;;
  esac
  [ "$on_failure" = fail ] && exit 1
  exit 0
}

# curl の config に書くので、引用符・バックスラッシュ・空白を含む値は送らない（値は出さない）。
case "$SLACK_WEBHOOK_URL" in
  http://* | https://*) ;;
  *) report_failure "webhook URL is not an http(s) URL" ;;
esac
case "$SLACK_WEBHOOK_URL" in
  *[[:space:]\"\\]*) report_failure "webhook URL contains a forbidden character" ;;
esac

body="$(mktemp)"
trap 'rm -f "$body"' EXIT
jq -n --arg t "$text" '{text: $t}' >"$body" || report_failure "payload build failed"

# 戻り値は curl の終了コード。HTTP ステータスは変数 http_code に入れる。
send_once() {
  local rc=0
  http_code="$(printf 'url = "%s"\n' "$SLACK_WEBHOOK_URL" \
    | curl -s -o /dev/null -w '%{http_code}' --max-time 10 -X POST \
      -H 'Content-Type: application/json' --data-binary "@${body}" -K - 2>/dev/null)" || rc=$?
  # -w の値は 3 桁の数字だけを信じる（それ以外を出力に載せない）。
  case "$http_code" in [0-9][0-9][0-9]) ;; *) http_code="000" ;; esac
  return "$rc"
}

http_code="000"
rc=0
send_once || rc=$?
if [ "$rc" -eq 0 ] && [ "$http_code" = 429 ]; then
  sleep "${SLACK_NOTIFY_RETRY_WAIT_SECONDS:-1}"
  rc=0
  send_once || rc=$?
fi
case "$rc:$http_code" in
  0:2[0-9][0-9]) exit 0 ;;
esac
report_failure "curl exit=${rc}, HTTP ${http_code}"
