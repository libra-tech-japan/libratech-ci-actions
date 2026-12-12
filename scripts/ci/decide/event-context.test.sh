#!/usr/bin/env bash
#
# Tests for scripts/ci/decide/event-context.sh.
#
# Pure decisions derived from the triggering event name (via
# scripts/ci/lib/event-name.sh's ci_event_name), used in place of the
# `github.event_name == 'schedule'` comparisons  removed from
# workflow YAML `with:` inputs (window-deadman-heartbeat's `should-run`) and
# `env:` values (scheduled-dev-deploy.yaml's `FORCE_ALL`).
#
# Run: bash scripts/ci/decide/event-context.test.sh   (exit 0 = all pass)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUT="$HERE/event-context.sh"

pass=0
fail=0

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

ng() {
  fail=$((fail + 1))
  printf 'FAIL %s\n' "$1"
}

if [ ! -f "$SUT" ]; then
  ng "scripts/ci/decide/event-context.sh does not exist yet (implementation missing)"
  echo "----------------------------------------"
  echo "event-context: ${pass} passed, ${fail} failed"
  exit 1
fi

# expect_is_schedule <desc> <expected: schedule|not-schedule> [env assignments...]
expect_is_schedule() {
  local desc="$1" expected="$2"
  shift 2
  if env -i PATH="$PATH" "$@" bash "$SUT" is-schedule; then
    actual="schedule"
  else
    actual="not-schedule"
  fi
  if [ "$actual" = "$expected" ]; then
    ok "$desc -> $expected"
  else
    ng "$desc expected $expected, got $actual"
  fi
}

expect_is_schedule "GITHUB_EVENT_NAME=schedule" "schedule" GITHUB_EVENT_NAME=schedule
expect_is_schedule "GITHUB_EVENT_NAME=workflow_dispatch" "not-schedule" GITHUB_EVENT_NAME=workflow_dispatch
expect_is_schedule "GITHUB_EVENT_NAME=push" "not-schedule" GITHUB_EVENT_NAME=push
expect_is_schedule "unset" "not-schedule"
expect_is_schedule "EVENT_NAME override wins over GITHUB_EVENT_NAME" "schedule" EVENT_NAME=schedule GITHUB_EVENT_NAME=push
expect_is_schedule "GH_EVENT_NAME override wins over GITHUB_EVENT_NAME" "not-schedule" GH_EVENT_NAME=workflow_dispatch GITHUB_EVENT_NAME=schedule

# expect_schedule_status_for_exit_code <desc> <exit_code> <expected>
#
# window-deadman-heartbeat's `determine-schedule` step used to
# collapse any non-zero exit from `is-schedule` (including a script failure
# such as exit 127) into `is-schedule=false`, silently masking the failure
# instead of warning. This maps an arbitrary exit code to the tri-state
# schedule status (true/false/unknown) the step now emits, so the mapping
# itself is unit-testable independent of what actually produced the code.
expect_schedule_status_for_exit_code() {
  local desc="$1" code="$2" expected="$3" actual
  actual="$(bash "$SUT" schedule-status-for-exit-code "$code")"
  if [ "$actual" = "$expected" ]; then
    ok "$desc -> $expected"
  else
    ng "$desc expected $expected, got $actual"
  fi
}

expect_schedule_status_for_exit_code "exit 0 (is-schedule matched)" 0 "true"
expect_schedule_status_for_exit_code "exit 1 (is-schedule did not match)" 1 "false"
expect_schedule_status_for_exit_code "exit 2 (usage error)" 2 "unknown"
expect_schedule_status_for_exit_code "exit 127 (command not found)" 127 "unknown"

#  3巡目 S1: `set -uo pipefail`（`-e` 無し）のもとで
# `. "$SCRIPT_DIR/../lib/event-name.sh"` の source 自体が失敗しても、以前は
# 処理が止まらず `ci_event_name` が未定義のまま進み、`[ "" = "schedule" ]` が
# 偽になって is-schedule が exit 1（= false）へ丸められていた（判定不能を
# 「非 schedule」と取り違える）。依存ファイルを欠落させた一時コピーで再現し、
# 専用の終了コード（3）で止まり、その終了コードが unknown へ写ることを固定する。
missing_dep_dir="$(mktemp -d)"
trap 'rm -rf "$missing_dep_dir"' EXIT
mkdir -p "$missing_dep_dir/ci/decide"
cp "$SUT" "$missing_dep_dir/ci/decide/event-context.sh"
# 意図的に ci/lib/event-name.sh を作らない（依存欠落を再現する）。

if bash "$missing_dep_dir/ci/decide/event-context.sh" is-schedule >/dev/null 2>&1; then
  ng "is-schedule with missing event-name.sh dependency should not exit 0"
else
  rc=$?
  if [ "$rc" -eq 3 ]; then
    ok "is-schedule with missing event-name.sh dependency exits 3 (dedicated code, not silently 1)"
  else
    ng "is-schedule with missing event-name.sh dependency expected exit 3, got $rc"
  fi
fi

expect_schedule_status_for_exit_code "exit 3 (missing event-name.sh dependency)" 3 "unknown"

#  判断待ち選択肢 1: 依存の source は is-schedule 分岐の内側だけで行う。
# 依存を要さない schedule-status-for-exit-code まで source 行を通ると、依存欠落時に
# 2 回目の呼び出しも exit 3 で中断し、heartbeat の determine-schedule ステップが
# is-schedule を出力しないまま終わっていた（warn が出ない）。
actual="$(bash "$missing_dep_dir/ci/decide/event-context.sh" schedule-status-for-exit-code 3 2>/dev/null)"
if [ "$actual" = "unknown" ]; then
  ok "schedule-status-for-exit-code works with missing event-name.sh dependency -> unknown"
else
  ng "schedule-status-for-exit-code with missing event-name.sh dependency expected unknown, got '$actual'"
fi

# source された場合（関数だけを取り込む用途）は、依存欠落でも呼び出し元ごと exit しない。
if (. "$missing_dep_dir/ci/decide/event-context.sh" && type schedule_status_for_exit_code >/dev/null) 2>/dev/null; then
  ok "sourcing event-context.sh with missing event-name.sh dependency does not exit the caller"
else
  ng "sourcing event-context.sh with missing event-name.sh dependency exited the caller"
fi

# 統合: window-deadman-heartbeat の determine-schedule ステップの run: を action.yml から
# そのまま抜き出し、event-name.sh を外した状態で実行する。is-schedule=unknown が出力され、
# ::warning:: が出ることを固定する（単体呼び出しだけでは 2 回呼びの相互作用を見られない）。
ACTION_YML="$HERE/../../../window-deadman-heartbeat/action.yml"
step_script="$missing_dep_dir/determine-schedule.sh"
awk '
  /id: determine-schedule/ { in_step = 1; next }
  in_step && /^    - name:/ { exit }
  in_step && /run: \|/ { in_run = 1; next }
  in_run { sub(/^        /, ""); print }
' "$ACTION_YML" >"$step_script"

if ! grep -q 'event-context.sh is-schedule' "$step_script"; then
  ng "could not extract determine-schedule run: script from action.yml"
else
  mkdir -p "$missing_dep_dir/work/scripts/ci/decide" "$missing_dep_dir/work/action"
  cp "$SUT" "$missing_dep_dir/work/scripts/ci/decide/event-context.sh"
  # 意図的に scripts/ci/lib/event-name.sh を置かない。
  out_file="$missing_dep_dir/github_output"
  : >"$out_file"
  step_stdout="$(cd "$missing_dep_dir/work" && env -i PATH="$PATH" GITHUB_ACTION_PATH="$missing_dep_dir/work/action" GITHUB_EVENT_NAME=schedule GITHUB_OUTPUT="$out_file" bash -e "$step_script" 2>/dev/null)"
  step_rc=$?
  if [ "$step_rc" -eq 0 ]; then
    ok "determine-schedule step completes with missing event-name.sh dependency"
  else
    ng "determine-schedule step with missing event-name.sh dependency exited $step_rc"
  fi
  if grep -qx 'is-schedule=unknown' "$out_file"; then
    ok "determine-schedule step emits is-schedule=unknown with missing dependency"
  else
    ng "determine-schedule step expected is-schedule=unknown, got '$(cat "$out_file")'"
  fi
  case "$step_stdout" in
    *'::warning::'*) ok "determine-schedule step emits ::warning:: with missing dependency" ;;
    *) ng "determine-schedule step did not emit ::warning:: with missing dependency" ;;
  esac

  # 対照: 依存が揃っていれば schedule 実行を true と判定し、警告しない。
  mkdir -p "$missing_dep_dir/work/scripts/ci/lib"
  cp "$HERE/../lib/event-name.sh" "$missing_dep_dir/work/scripts/ci/lib/event-name.sh"
  : >"$out_file"
  step_stdout="$(cd "$missing_dep_dir/work" && env -i PATH="$PATH" GITHUB_ACTION_PATH="$missing_dep_dir/work/action" GITHUB_EVENT_NAME=schedule GITHUB_OUTPUT="$out_file" bash -e "$step_script" 2>/dev/null)"
  if grep -qx 'is-schedule=true' "$out_file" && [ "${step_stdout#*::warning::}" = "$step_stdout" ]; then
    ok "determine-schedule step emits is-schedule=true without warning when dependency is present"
  else
    ng "determine-schedule step with dependency present expected is-schedule=true and no warning, got '$(cat "$out_file")'"
  fi
fi

rm -rf "$missing_dep_dir"
trap - EXIT

# source して is_schedule を直接呼ぶ場合、load_event_name_lib を先に呼ばないと
# ci_event_name が未定義になる。これを「非 schedule」（exit 1）に丸めず、判定不能の
# exit 3（schedule_status_for_exit_code で unknown に写る）を返すことを固定する。
rc="$(env -i PATH="$PATH" GITHUB_EVENT_NAME=schedule bash -c '. "$1"; is_schedule; echo $?' _ "$SUT" 2>/dev/null)"
if [ "$rc" = "3" ]; then
  ok "sourced is_schedule without load_event_name_lib -> exit 3 (unknown), not 1"
else
  ng "sourced is_schedule without load_event_name_lib expected exit 3, got '$rc'"
fi

# 同名の外部コマンドが PATH 上にあっても、関数として未定義ならガードを素通りしない。
fake_bin="$(mktemp -d)"
printf '#!/bin/sh\necho schedule\n' >"$fake_bin/ci_event_name"
chmod +x "$fake_bin/ci_event_name"
rc="$(env -i PATH="$fake_bin:$PATH" GITHUB_EVENT_NAME=push bash -c '. "$1"; is_schedule; echo $?' _ "$SUT" 2>/dev/null)"
rm -rf "$fake_bin"
if [ "$rc" = "3" ]; then
  ok "sourced is_schedule ignores an external ci_event_name command on PATH -> exit 3"
else
  ng "sourced is_schedule with external ci_event_name on PATH expected exit 3, got '$rc'"
fi

# 対照: load_event_name_lib を先に呼べば、source 経由でも schedule を判定できる。
rc="$(env -i PATH="$PATH" GITHUB_EVENT_NAME=schedule bash -c '. "$1"; load_event_name_lib; is_schedule; echo $?' _ "$SUT" 2>/dev/null)"
if [ "$rc" = "0" ]; then
  ok "sourced is_schedule after load_event_name_lib -> exit 0 on schedule"
else
  ng "sourced is_schedule after load_event_name_lib expected exit 0, got '$rc'"
fi

# Usage with no/unknown subcommand fails closed (exit 2, not silently 0/success).
if env -i PATH="$PATH" bash "$SUT" >/dev/null 2>&1; then
  ng "no subcommand should not exit 0"
else
  rc=$?
  if [ "$rc" -eq 2 ]; then
    ok "no subcommand exits 2 (usage)"
  else
    ng "no subcommand expected exit 2, got $rc"
  fi
fi

echo "----------------------------------------"
echo "event-context: ${pass} passed, ${fail} failed"
[ "$fail" -eq 0 ]
