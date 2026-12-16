#!/usr/bin/env bash
# Offline tests for scripts/ci/notify/window-notify-slack-send.sh（notify-window-slack-result の送り先の振り分け）.
#
# curl は PATH の先頭に置いた偽物に差し替え、slack-notify.sh が curl の config に書いた url を記録する。
# 送り先は ALERT（webhook-url）と DIGEST（digest-webhook-url）に別の偽 URL を渡して見分ける。
#
# Run: bash tests/window-notify-slack-send.test.sh   (exit 0 = all pass)

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/ci/notify/window-notify-slack-send.sh"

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

# 実在の webhook の形（Slack のホスト）にはしない。
ALERT_URL="https://example.invalid/services/TESTONLY/alert-not-a-real-secret"
DIGEST_URL="https://example.invalid/services/TESTONLY/digest-not-a-real-secret"

# --- 偽の curl: config（stdin）の url を urls に 1 行ずつ、送った本文を body.json に残す -----------------
mkdir -p "$WORK/bin"
cat >"$WORK/bin/curl" <<'FAKE'
#!/usr/bin/env bash
config="$(cat)"
printf '%s\n' "$config" | sed -n 's/^url = "\(.*\)"$/\1/p' >>"$FAKE_DIR/urls"
prev=""
for a in "$@"; do
  if [ "$prev" = "--data-binary" ]; then cp "${a#@}" "$FAKE_DIR/body.json"; fi
  prev="$a"
done
printf '200'
exit 0
FAKE
chmod +x "$WORK/bin/curl"

# send DIGEST MODE PREFLIGHT CHANGES CI DEPLOY TEST [extra env...]
#   DIGEST が "-" なら DIGEST_WEBHOOK_URL を渡さない（v0.2.0 までの呼び出しと同じ）。
#   結果: $rc（終了コード）、$out（stdout+stderr）、$urls（送り先。改行区切り）、$sent（送った本文の text）。
send() {
  local digest="$1" mode="$2" pre="$3" chg="$4" ci="$5" dep="$6" test_result="$7"
  shift 7
  rm -rf "$WORK/fake" && mkdir -p "$WORK/fake"
  local digest_env=()
  [ "$digest" = "-" ] || digest_env=(DIGEST_WEBHOOK_URL="$digest")
  rc=0
  out="$(env -i PATH="$WORK/bin:$PATH" HOME="$WORK" FAKE_DIR="$WORK/fake" \
    SLACK_NOTIFY_RETRY_WAIT_SECONDS=0 \
    ALERT_WEBHOOK_URL="$ALERT_URL" "${digest_env[@]}" \
    MODE_LIST="$mode" PREFLIGHT_RESULT="$pre" CHANGES_RESULT="$chg" CI_RESULT="$ci" \
    DEPLOY_RESULT="$dep" TEST_RESULT="$test_result" \
    RUN_URL="https://example.invalid/run/1" WINDOW_REPO="acme/widgets" \
    WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
    WINDOW_SERVER_URL="https://example.invalid" CHANNEL_KIND="ci" \
    "$@" bash "$SCRIPT" 2>&1)" || rc=$?
  urls="$(cat "$WORK/fake/urls" 2>/dev/null || true)"
  sent="$(jq -r '.text' "$WORK/fake/body.json" 2>/dev/null || true)"
}

echo "== flaky 窓が全 success・digest あり → digest へだけ送る（webhook-url へは送らない） =="
for mode in shuffle burn-in; do
  send "$DIGEST_URL" "$mode" success success success success success
  assert_eq "exit 0 (${mode})" "$rc" "0"
  assert_eq "digest へ 1 回だけ送る (${mode})" "$urls" "$DIGEST_URL"
  assert_not_contains "webhook-url へは送らない (${mode})" "$urls" "$ALERT_URL"
  assert_contains "要約の本文を送る (${mode})" "$sent" "Flaky detection window (${mode}) completed — test result: success"
done

echo "== flaky 窓が全 success・digest なし → 従来どおり webhook-url へ送る（後方互換） =="
send - shuffle success success success success success
assert_eq "exit 0" "$rc" "0"
assert_eq "webhook-url へ 1 回だけ送る" "$urls" "$ALERT_URL"
assert_contains "本文は従来どおり" "$sent" "Flaky detection window (shuffle) completed — test result: success"
send "" shuffle success success success success success
assert_eq "digest が空文字でも webhook-url へ送る" "$urls" "$ALERT_URL"

echo "== flaky 窓で失敗・キャンセルを含む（digest あり） → 従来どおり webhook-url へ送る =="
for tr in failure cancelled skipped; do
  send "$DIGEST_URL" shuffle success success success success "$tr"
  assert_eq "test=${tr}: webhook-url へ 1 回だけ送る" "$urls" "$ALERT_URL"
done
send "$DIGEST_URL" burn-in success success cancelled skipped skipped
assert_eq "ci=cancelled（chain FAILED）: webhook-url へ送る" "$urls" "$ALERT_URL"
assert_contains "ci=cancelled: chain FAILED の本文" "$sent" "chain FAILED before test ran"
send "$DIGEST_URL" burn-in failure success success success success
assert_eq "preflight=failure: webhook-url へ送る" "$urls" "$ALERT_URL"
send "$DIGEST_URL" shuffle success success success success success WEBAPI_SHUFFLE_RESULT=failure
assert_eq "webapi shuffle=failure: webhook-url へ送る" "$urls" "$ALERT_URL"
send "$DIGEST_URL" "" success success success success success
assert_eq "mode-list が空（changes の出力が取れない）: webhook-url へ送る" "$urls" "$ALERT_URL"

echo "== full 窓（従来の挙動が変わらないこと） =="
send "$DIGEST_URL" full success success success success success
assert_eq "全 success・digest あり: digest へ送る" "$urls" "$DIGEST_URL"
send - full success success success success success
assert_eq "全 success・digest なし: 送らない" "$urls" ""
assert_contains "全 success・digest なし: 送らない旨を出す" "$out" "Slack notification suppressed"
send "$DIGEST_URL" full success success success success failure
assert_eq "test=failure: webhook-url へ送る" "$urls" "$ALERT_URL"

echo "== light 窓（従来の挙動が変わらないこと） =="
send - light "" "" "" "" "" SECURITY_CHECKS_RESULT=success LINT_CHECKS_RESULT=success
assert_eq "両方 success・digest なし: 送らない" "$urls" ""
send "$DIGEST_URL" light "" "" "" "" "" SECURITY_CHECKS_RESULT=success LINT_CHECKS_RESULT=failure
assert_eq "lint=failure: webhook-url へ送る" "$urls" "$ALERT_URL"

echo "== payload の組み立てに失敗（必須の env が無い） → degraded の通知を webhook-url へ送る =="
send "$DIGEST_URL" shuffle success success success success success WINDOW_COMMIT_SHA=
assert_eq "degraded は webhook-url へ送る" "$urls" "$ALERT_URL"
assert_contains "degraded の本文" "$sent" "Window notification degraded"

echo "== webhook の URL を出さない =="
send "$DIGEST_URL" shuffle success success success success success
assert_not_contains "出力に digest の URL が出ない" "$out" "digest-not-a-real-secret"
assert_not_contains "出力に webhook-url の URL が出ない" "$out" "alert-not-a-real-secret"

echo
echo "== result: ${PASS} passed, ${FAIL} failed =="
[ "$FAIL" -eq 0 ]
