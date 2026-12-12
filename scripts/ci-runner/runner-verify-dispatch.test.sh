#!/usr/bin/env bash
# =============================================================================
# scripts/ci-runner/runner-verify-dispatch.sh のテスト。
# .github/workflows/_lint-checks.yaml の Shell Test Suite（scripts/ci-runner を走査）で実行される。
# スタブ gh を PATH 先頭に置き、dispatch の再試行・二重起動防止・find モードを確かめる。
# Run: bash scripts/ci-runner/runner-verify-dispatch.test.sh   (exit 0 = all pass)
# =============================================================================
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TARGET="${ROOT}/scripts/ci-runner/runner-verify-dispatch.sh"

FAIL=0
fail() {
  echo "FAIL: $1" >&2
  FAIL=1
}
pass() { echo "PASS: $1"; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

# スタブ gh: `workflow run` は STUB_DISPATCH（空白区切りの ok/fail 列）を 1 回ずつ消費する。
# `run list` は引数に correlation id を含む --jq と verify workflow 指定があるときだけ STUB_RUN_ID を返す
# （空なら何も出さない）。STUB_LIST_FAIL=1 なら run list は 502 で非 0。呼び出しは calls へ記録する。
cat >"$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_DIR/calls"
case "$1 $2" in
  "workflow run")
    n="$(cat "$STUB_DIR/count" 2>/dev/null || echo 0)"
    n=$((n + 1))
    echo "$n" >"$STUB_DIR/count"
    # shellcheck disable=SC2086
    set -- $STUB_DISPATCH
    shift $((n - 1)) 2>/dev/null || set --
    if [ "${1:-fail}" = ok ]; then exit 0; fi
    echo "HTTP 502: Server Error" >&2
    exit 1
    ;;
  "run list")
    if [ "${STUB_LIST_FAIL:-}" = 1 ]; then
      echo "HTTP 502: Server Error" >&2
      exit 1
    fi
    case "$*" in
      *"--workflow runner-image-verify.yaml"*"--jq"*"\" ${CORRELATION_ID}\""*) ;;
      *)
        echo "unexpected run list args: $*" >&2
        exit 2
        ;;
    esac
    [ -n "${STUB_RUN_ID:-}" ] && echo "$STUB_RUN_ID"
    exit 0
    ;;
esac
exit 1
STUB
chmod +x "$WORK/bin/gh"

# run_case <名前> <STUB_DISPATCH> <STUB_RUN_ID> [STUB_LIST_FAIL] [引数...] → RC / DISPATCHES / OUT / ERR
run_case() {
  local dir="$WORK/$1" disp="$2" rid="$3" list_fail="${4:-}"
  shift 4 2>/dev/null || shift $#
  mkdir -p "$dir"
  PATH="$WORK/bin:$PATH" STUB_DIR="$dir" STUB_DISPATCH="$disp" STUB_RUN_ID="$rid" STUB_LIST_FAIL="$list_fail" \
    GITHUB_REPOSITORY=o/r CORRELATION_ID=123-1 \
    RUNNER_VERIFY_DISPATCH_WAIT_SECONDS=0 \
    bash "$TARGET" "$@" >"$dir/out" 2>"$dir/err"
  RC=$?
  DISPATCHES="$(grep -c '^workflow run' "$dir/calls" 2>/dev/null || true)"
  DISPATCHES="${DISPATCHES:-0}"
  OUT="$(cat "$dir/out")"
  ERR="$(cat "$dir/err")"
}

run_case a "ok" ""
if [ "$RC" -eq 0 ] && [ "$DISPATCHES" -eq 1 ]; then pass "a: 1 回目成功"; else fail "a: rc=$RC dispatches=$DISPATCHES"; fi

run_case b "fail ok" ""
if [ "$RC" -eq 0 ] && [ "$DISPATCHES" -eq 2 ]; then pass "b: 502 の後に再試行して成功"; else fail "b: rc=$RC dispatches=$DISPATCHES err=$ERR"; fi

run_case c "fail ok" "999"
if [ "$RC" -eq 0 ] && [ "$DISPATCHES" -eq 1 ]; then pass "c: 502 でも run があれば再 dispatch しない"; else fail "c: rc=$RC dispatches=$DISPATCHES err=$ERR"; fi

run_case d "fail fail fail fail" ""
if [ "$RC" -ne 0 ] && [ "$DISPATCHES" -eq 3 ] && printf '%s' "$ERR" | grep '::error::' >/dev/null; then
  pass "d: 全回失敗なら非 0 と ::error::"
else
  fail "d: rc=$RC dispatches=$DISPATCHES err=$ERR"
fi

# 最後（3 回目）の dispatch 失敗の後の確認で初めて run が見つかる: 成功扱い。run list の 3 回目からだけ run を返す専用スタブで再現する。
mkdir -p "$WORK/g3/bin"
cat >"$WORK/g3/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_DIR/calls"
case "$1 $2" in
  "workflow run") echo "HTTP 502: Server Error" >&2; exit 1 ;;
  "run list")
    n="$(grep -c '^run list' "$STUB_DIR/calls")"
    [ "$n" -ge 3 ] && echo 777
    exit 0
    ;;
esac
exit 1
STUB
chmod +x "$WORK/g3/bin/gh"
PATH="$WORK/g3/bin:$PATH" STUB_DIR="$WORK/g3" GITHUB_REPOSITORY=o/r CORRELATION_ID=123-1 \
  RUNNER_VERIFY_DISPATCH_WAIT_SECONDS=0 bash "$TARGET" >/dev/null 2>&1
RC=$?
DISPATCHES="$(grep -c '^workflow run' "$WORK/g3/calls" 2>/dev/null || true)"
if [ "$RC" -eq 0 ] && [ "${DISPATCHES:-0}" -eq 3 ]; then
  pass "g: 3 回失敗でも最後の確認で run があれば exit 0（dispatch 3 回）"
else
  fail "g: rc=$RC dispatches=${DISPATCHES:-0}"
fi

run_case h "fail ok" "999" 1
if [ "$RC" -eq 0 ] && [ "$DISPATCHES" -eq 2 ]; then
  pass "h: run list が失敗したら run 無し扱いで再 dispatch へ進む"
else
  fail "h: rc=$RC dispatches=$DISPATCHES err=$ERR"
fi

run_case i "" "555" "" find
if [ "$RC" -eq 0 ] && [ "$OUT" = 555 ] && [ "$DISPATCHES" -eq 0 ]; then
  pass "i: find モードは該当 run の ID を出す（dispatch しない）"
else
  fail "i: rc=$RC out=$OUT dispatches=$DISPATCHES err=$ERR"
fi

run_case j "" "" "" find
if [ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$DISPATCHES" -eq 0 ]; then
  pass "j: find モードは該当なしなら空で exit 0"
else
  fail "j: rc=$RC out=$OUT dispatches=$DISPATCHES err=$ERR"
fi

if env -u CORRELATION_ID PATH="$WORK/bin:$PATH" STUB_DIR="$WORK/e" STUB_DISPATCH=ok GITHUB_REPOSITORY=o/r \
  bash "$TARGET" >/dev/null 2>&1; then
  fail "e: CORRELATION_ID 未設定でも exit 0"
else
  pass "e: CORRELATION_ID 未設定なら非 0"
fi

exit "$FAIL"
