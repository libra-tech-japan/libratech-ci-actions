#!/usr/bin/env bash
#
# Tests for scripts/ci/lib/event-name.sh.
#
# `ci_event_name` is the single place every workflow/composite-action/script
# reads the triggering event name from, now that  removed the
# `${{ github.event_name }}` plumbing that used to carry the value through
# `env:` / `with:` blocks in 13 places. GITHUB_EVENT_NAME is the runner's own
# default environment variable (always set on every step, no `env:` mapping
# required), so the common case is simply reading it -- but EVENT_NAME /
# GH_EVENT_NAME are the legacy override names some callers used during the
# migration, and this file must keep honoring them so nothing silently
# changes behavior for a caller that still sets one.
#
# Run: bash scripts/ci/lib/event-name.test.sh   (exit 0 = all pass)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUT="$HERE/event-name.sh"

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

# run_ci_event_name <EVENT_NAME> <GH_EVENT_NAME> <GITHUB_EVENT_NAME>
# Runs ci_event_name in a clean subshell with exactly the three inputs set
# (empty string means "unset"), so cases don't leak into each other.
run_ci_event_name() {
  local event_name="$1" gh_event_name="$2" github_event_name="$3"
  env -i \
    PATH="$PATH" \
    ${event_name:+EVENT_NAME="$event_name"} \
    ${gh_event_name:+GH_EVENT_NAME="$gh_event_name"} \
    ${github_event_name:+GITHUB_EVENT_NAME="$github_event_name"} \
    bash -c ". '$SUT' && ci_event_name"
}

# expect <desc> <expected> <EVENT_NAME> <GH_EVENT_NAME> <GITHUB_EVENT_NAME>
expect() {
  local desc="$1" expected="$2" event_name="$3" gh_event_name="$4" github_event_name="$5"
  local actual
  actual="$(run_ci_event_name "$event_name" "$gh_event_name" "$github_event_name")"
  if [ "$actual" = "$expected" ]; then
    ok "$desc -> [$expected]"
  else
    ng "$desc expected [$expected], got [$actual]"
  fi
}

if [ ! -f "$SUT" ]; then
  ng "scripts/ci/lib/event-name.sh does not exist yet (implementation missing)"
  echo "----------------------------------------"
  echo "event-name: ${pass} passed, ${fail} failed"
  exit 1
fi

expect "all unset" "" "" "" ""
expect "GITHUB_EVENT_NAME=schedule only" "schedule" "" "" "schedule"
expect "GITHUB_EVENT_NAME=workflow_dispatch only" "workflow_dispatch" "" "" "workflow_dispatch"
expect "EVENT_NAME overrides GITHUB_EVENT_NAME" "push" "push" "" "schedule"
expect "GH_EVENT_NAME overrides GITHUB_EVENT_NAME" "pull_request" "" "pull_request" "schedule"
expect "EVENT_NAME takes precedence over GH_EVENT_NAME too" "workflow_dispatch" "workflow_dispatch" "pull_request" "schedule"

echo "----------------------------------------"
echo "event-name: ${pass} passed, ${fail} failed"
[ "$fail" -eq 0 ]
