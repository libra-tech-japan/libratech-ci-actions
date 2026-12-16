#!/usr/bin/env bash
# Offline tests for scripts/actions/slack-notify.sh.
#
# curl は PATH の先頭に置いた偽物に差し替える（最後のシナリオだけ本物の curl で接続拒否を起こす）。
# webhook の URL がログ・失敗の文言・curl の引数に出ないことを、失敗の各経路で確かめる。
#
# Run: bash tests/slack-notify.test.sh   (exit 0 = all pass)

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/actions/slack-notify.sh"
FIXTURE="$ROOT/tests/fixtures/slack-notify-format-examples.json"

PASS=0 FAIL=0
ok() {
  PASS=$((PASS + 1))
  printf '  ✓ %s\n' "$1"
}
bad() {
  FAIL=$((FAIL + 1))
  printf '  ✗ %s\n' "$1"
}
assert_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 [got: '$2', want: '$3']"; fi
}
assert_contains() {
  case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 [missing '$3' in: '$2']" ;; esac
}
assert_not_contains() {
  case "$2" in *"$3"*) bad "$1 [unexpected '$3' in: '$2']" ;; *) ok "$1" ;; esac
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 秘密に見立てる URL。実在の webhook の形（Slack のホスト）にはしない。
SECRET_PATH="xyzzy-not-a-real-secret-0123456789"
SECRET_URL="https://example.invalid/services/TESTONLY/${SECRET_PATH}"

# --- 偽の curl --------------------------------------------------------------
# FAKE_CURL_MODES: 呼ばれるたびに先頭から 1 つずつ使う（ok / 429 / 500 / neterr）。
# 受けた引数・stdin（config）・送った本文を $WORK に残す。neterr は本物の curl のように
# URL を含むエラーを stderr に出し、-w の値も stdout に出してから exit 7 する。
mkdir -p "$WORK/bin"
cat >"$WORK/bin/curl" <<'FAKE'
#!/usr/bin/env bash
n="$(cat "$FAKE_DIR/calls" 2>/dev/null || echo 0)"
n=$((n + 1))
echo "$n" >"$FAKE_DIR/calls"
printf '%s\n' "$@" >>"$FAKE_DIR/args"
config="$(cat)"
printf '%s\n' "$config" >>"$FAKE_DIR/config"
prev=""
for a in "$@"; do
  if [ "$prev" = "--data-binary" ]; then cp "${a#@}" "$FAKE_DIR/body.json"; fi
  prev="$a"
done
set -- $FAKE_CURL_MODES
shift $((n - 1))
url="$(printf '%s' "$config" | sed -n 's/^url = "\(.*\)"$/\1/p')"
case "${1:-ok}" in
  ok) printf '200' ;;
  429) printf '429' ;;
  500) echo "invalid_payload for ${url}"; printf '500' ;;
  neterr)
    echo "curl: (7) Failed to connect to ${url}" >&2
    printf '000'
    exit 7
    ;;
esac
exit 0
FAKE
chmod +x "$WORK/bin/curl"

# run_fake MODES ARGS... — 偽の curl で送る。出力（stdout+stderr）を $out、終了コードを $rc に入れる。
run_fake() {
  local modes="$1"
  shift
  rm -rf "$WORK/fake" && mkdir -p "$WORK/fake"
  rc=0
  out="$(FAKE_DIR="$WORK/fake" FAKE_CURL_MODES="$modes" PATH="$WORK/bin:$PATH" \
    SLACK_NOTIFY_RETRY_WAIT_SECONDS=0 SLACK_WEBHOOK_URL="$SECRET_URL" \
    bash "$SCRIPT" "$@" 2>&1)" || rc=$?
  calls="$(cat "$WORK/fake/calls" 2>/dev/null || echo 0)"
  sent="$(jq -r '.text' "$WORK/fake/body.json" 2>/dev/null || true)"
}

# assert_no_leak DESC — $out と curl の引数に、webhook の URL もパスも出ていないこと。
assert_no_leak() {
  assert_not_contains "$1: log has no webhook path" "$out" "$SECRET_PATH"
  assert_not_contains "$1: log has no webhook host" "$out" "example.invalid/services"
  assert_not_contains "$1: curl argv has no webhook path" "$(cat "$WORK/fake/args" 2>/dev/null)" "$SECRET_PATH"
}

echo "== Scenario 1: 書式の例（TypeScript 版と共有）を --print で再現する =="
count="$(jq 'length' "$FIXTURE")"
i=0
while [ "$i" -lt "$count" ]; do
  name="$(jq -r ".[$i].name" "$FIXTURE")"
  want="$(jq -r ".[$i].text" "$FIXTURE")"
  args=()
  while IFS= read -r -d '' a; do args+=("$a"); done < <(jq -j ".[$i].notice | (
      [\"--channel\", .channel, \"--severity\", .severity, \"--customer\", .customer, \"--title\", .title]
      + (if .environment then [\"--environment\", .environment] else [] end)
      + ([.lines[]? | [\"--line\", .]] | add // [])
      + ([.links[]? | [\"--link\", \"\(.label)=\(.url)\"]] | add // [])
    ) | map(. + \"\u0000\") | add" "$FIXTURE")
  got="$(bash "$SCRIPT" --print "${args[@]}")"
  assert_eq "$name" "$got" "$want"
  i=$((i + 1))
done

echo "== Scenario 2: --customer を省くと v0.1.0 と同じ本文（件名 + 空白 + run の URL）=="
run_fake "ok" --title ':warning: runner: 切替を止めました' --run-url 'https://example.invalid/run/9'
assert_eq "exit 0" "$rc" 0
assert_eq "sent text is unchanged from v0.1.0" "$sent" ':warning: runner: 切替を止めました https://example.invalid/run/9'
assert_eq "curl called once" "$calls" 1
assert_no_leak "success"

echo "== Scenario 3: --customer を渡すと [顧客/環境] を先頭に付け、run は行にする =="
run_fake "ok" --customer acme --environment dev --channel ci --title ':warning: runner: 切替を止めました' \
  --run-url 'https://example.invalid/run/9'
assert_eq "sent text has the prefix" "$sent" $'[acme/dev] :warning: runner: 切替を止めました\nrun: https://example.invalid/run/9'

echo "== Scenario 4: 空の任意引数は渡さなかったのと同じ =="
run_fake "ok" --customer '' --environment '' --channel '' --severity '' --link '' --title 'x' --run-url ''
assert_eq "empty optional args are ignored" "$sent" 'x'

echo "== Scenario 5: --payload-file は .text の 1 行目に先頭を足し、2 行目以降を保つ =="
jq -n '{text: ":rotating_light: Light window FAILED\nrepo: o/r\nrun: <https://example.invalid/run/1|run>", isDailySummary: false}' >"$WORK/payload.json"
run_fake "ok" --payload-file "$WORK/payload.json"
assert_eq "no customer: text is sent as is" "$sent" "$(jq -r .text "$WORK/payload.json")"
run_fake "ok" --payload-file "$WORK/payload.json" --customer acme --environment dev --channel ci
assert_eq "customer: prefix only on the first line" "$sent" \
  $'[acme/dev] :rotating_light: Light window FAILED\nrepo: o/r\nrun: <https://example.invalid/run/1|run>'
assert_eq "only .text is sent" "$(jq -c 'keys' "$WORK/fake/body.json")" '["text"]'

echo "== Scenario 6: webhook が空なら送らずに exit 0 =="
rm -rf "$WORK/fake" && mkdir -p "$WORK/fake"
rc=0
out="$(FAKE_DIR="$WORK/fake" PATH="$WORK/bin:$PATH" SLACK_WEBHOOK_URL='' bash "$SCRIPT" --title x 2>&1)" || rc=$?
assert_eq "exit 0" "$rc" 0
assert_eq "curl not called" "$(cat "$WORK/fake/calls" 2>/dev/null || echo 0)" 0

echo "== Scenario 7: HTTP 429 は 1 回だけ送り直す =="
run_fake "429 ok" --title x
assert_eq "429 then 200: exit 0" "$rc" 0
assert_eq "429 then 200: curl called twice" "$calls" 2
run_fake "429 429 ok" --title x
assert_eq "429 twice: exit 1" "$rc" 1
assert_eq "429 twice: no third attempt" "$calls" 2
assert_contains "429 twice: reports the status" "$out" "HTTP 429"
assert_no_leak "429 twice"

echo "== Scenario 8: 送信の失敗で URL を出さない（HTTP 500 / 接続失敗 × on-failure）=="
for mode in 500 neterr; do
  run_fake "$mode" --title x
  assert_eq "${mode}/fail: exit 1" "$rc" 1
  assert_contains "${mode}/fail: ::error::" "$out" "::error::Slack notification failed to send"
  assert_no_leak "${mode}/fail"
  run_fake "$mode" --title x --on-failure error
  assert_eq "${mode}/error: exit 0" "$rc" 0
  assert_contains "${mode}/error: ::error::" "$out" "::error::"
  assert_no_leak "${mode}/error"
  run_fake "$mode" --title x --on-failure warning
  assert_eq "${mode}/warning: exit 0" "$rc" 0
  assert_contains "${mode}/warning: ::warning::" "$out" "::warning::"
  assert_not_contains "${mode}/warning: no ::error::" "$out" "::error::"
  assert_no_leak "${mode}/warning"
done
run_fake "neterr" --title x
assert_contains "neterr: reports the curl exit code" "$out" "curl exit=7"

echo "== Scenario 9: URL は curl の引数ではなく stdin の config で渡す =="
run_fake "ok" --title x
assert_contains "config carries the URL" "$(cat "$WORK/fake/config")" "url = \"${SECRET_URL}\""

echo "== Scenario 10: 引用符を含む URL は送らず、値も出さない =="
rm -rf "$WORK/fake" && mkdir -p "$WORK/fake"
rc=0
out="$(FAKE_DIR="$WORK/fake" PATH="$WORK/bin:$PATH" SLACK_WEBHOOK_URL="https://example.invalid/\"${SECRET_PATH}" \
  bash "$SCRIPT" --title x 2>&1)" || rc=$?
assert_eq "exit 1" "$rc" 1
assert_eq "curl not called" "$(cat "$WORK/fake/calls" 2>/dev/null || echo 0)" 0
assert_not_contains "log has no webhook path" "$out" "$SECRET_PATH"

echo "== Scenario 11: 引数の誤りは exit 2 =="
for bad_args in "--title x --channel alerts" "--title x --severity high" "--title x --on-failure ignore" \
  "--customer acme" "--title x --environment dev" "--title x --link no-equals"; do
  rc=0
  # shellcheck disable=SC2086 # 引数の分割はテストの意図どおり
  bash "$SCRIPT" --print $bad_args >/dev/null 2>&1 || rc=$?
  assert_eq "rejects: ${bad_args}" "$rc" 2
done
rc=0
bash "$SCRIPT" --print --customer acme --title $'two\nlines' >/dev/null 2>&1 || rc=$?
assert_eq "rejects a multi-line title with --customer" "$rc" 2

echo "== Scenario 12: 本物の curl で接続を拒否されても URL を出さない（xtrace 付きでも）=="
REAL_URL="http://127.0.0.1:1/services/TESTONLY/${SECRET_PATH}"
rc=0
out="$(SLACK_WEBHOOK_URL="$REAL_URL" bash -x "$SCRIPT" --title x 2>&1)" || rc=$?
assert_eq "exit 1" "$rc" 1
assert_contains "reports a curl error" "$out" "::error::Slack notification failed to send (curl exit="
assert_not_contains "log has no webhook path" "$out" "$SECRET_PATH"

echo
echo "slack-notify: ${PASS} passed, ${FAIL} failed"
[ "$FAIL" -eq 0 ]
