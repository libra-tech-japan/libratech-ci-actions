#!/usr/bin/env bash
# Offline dry-run tests for scripts/ci/decide/resolve-window-last-green-sha.sh.
#
# Fully offline: LAST_GREEN_RUN_LIST_JSON_OVERRIDE feeds a fixed `gh run list --json` payload
# instead of calling `gh run list`, mirroring tests/preflight-cancel-stale-runs.test.sh. No
# network, no GH_TOKEN, except in Scenario 5 which exercises the real `gh run list` failure path
# via a fake `gh` shim (also mirroring that file).
#
# Run: bash tests/resolve-window-last-green-sha.test.sh   (exit 0 = all pass)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$SCRIPT_DIR/scripts/ci/decide/resolve-window-last-green-sha.sh"

PASS=0 FAIL=0
ok() {
  PASS=$((PASS + 1))
  printf '  ✓ %s\n' "$1"
}
bad() {
  FAIL=$((FAIL + 1))
  printf '  ✗ %s\n' "$1"
}

assert() { if eval "$2"; then ok "$1"; else bad "$1 [cond: $2]"; fi; }

run() {
  # Runs the target with only the given env vars set (clean env otherwise) and captures
  # stdout/exit code into OUT/RC. Never inherits ambient secrets/GH_TOKEN.
  # shellcheck disable=SC2034  # OUT is consumed via `eval` inside assert() below, same pattern as
  # tests/preflight-cancel-stale-runs.test.sh.
  OUT="$(env -i PATH="$PATH" WORKFLOW_FILE="${WORKFLOW_FILE_FOR_TEST-nightly-full.yaml}" "$@" bash "$TARGET" 2>/tmp/resolve-window-last-green-sha.test.stderr)"
  RC=$?
}

FIXTURE_JSON='[
  {"databaseId": 100, "event": "schedule",         "status": "completed", "conclusion": "success", "headSha": "aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa", "createdAt": "2026-08-05T18:30:00Z"},
  {"databaseId": 150, "event": "workflow_dispatch", "status": "completed", "conclusion": "failure", "headSha": "bbbb0a1b2c3d4e5f6a7b8c9d0e1f2a3b4cbbbb", "createdAt": "2026-08-06T09:00:00Z"},
  {"databaseId": 200, "event": "schedule",         "status": "completed", "conclusion": "success", "headSha": "cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc", "createdAt": "2026-08-06T18:30:00Z"},
  {"databaseId": 250, "event": "pull_request",     "status": "completed", "conclusion": "success", "headSha": "dddd0a1b2c3d4e5f6a7b8c9d0e1f2a3b4cdddd", "createdAt": "2026-08-06T20:00:00Z"},
  {"databaseId": 300, "event": "schedule",         "status": "in_progress", "conclusion": null,     "headSha": "eeee0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ceeee", "createdAt": "2026-08-07T18:30:00Z"}
]'

echo "== Scenario 1: picks the most recent success among schedule/workflow_dispatch runs =="
run LAST_GREEN_RUN_LIST_JSON_OVERRIDE="$FIXTURE_JSON"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert "picks run 200's headSha (latest success), not run 100's (older)" "[ \"$OUT\" = 'cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc' ]"
assert "does not pick the pull_request-event run 250 despite being newer" "[ \"$OUT\" != 'dddd0a1b2c3d4e5f6a7b8c9d0e1f2a3b4cdddd' ]"

echo "== Scenario 2: CURRENT_RUN_ID excludes that run from candidates =="
run CURRENT_RUN_ID="200" LAST_GREEN_RUN_LIST_JSON_OVERRIDE="$FIXTURE_JSON"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert "falls back to the next most recent success (run 100) when the latest is excluded" "[ \"$OUT\" = 'aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa' ]"

echo "== Scenario 3: no matching success run -> empty stdout, exit 0 (fail-open, not an error) =="
NO_SUCCESS_JSON='[
  {"databaseId": 1, "event": "schedule", "status": "completed", "conclusion": "failure", "headSha": "f000", "createdAt": "2026-08-06T18:30:00Z"}
]'
run LAST_GREEN_RUN_LIST_JSON_OVERRIDE="$NO_SUCCESS_JSON"
assert "exit 0 even with no matching run" "[ \"$RC\" -eq 0 ]"
assert "empty stdout when nothing matches" "[ -z \"$OUT\" ]"
assert "explains why on stderr" "grep -q 'no prior successful full-window run found' /tmp/resolve-window-last-green-sha.test.stderr"

echo "== Scenario 4: empty run list -> empty stdout, exit 0 =="
run LAST_GREEN_RUN_LIST_JSON_OVERRIDE="[]"
assert "exit 0 on empty run list" "[ \"$RC\" -eq 0 ]"
assert "empty stdout on empty run list" "[ -z \"$OUT\" ]"

echo "== Scenario 5: real 'gh run list' failure -> fail-open (exit 0, empty stdout, warns) =="
# No LAST_GREEN_RUN_LIST_JSON_OVERRIDE here: this exercises fetch_runs_json()'s actual `gh run
# list` call path. A fake `gh` shim that always exits 1 stands in for a real failure (auth
# expired / API outage / rate limit) -- this is the scenario the issue asks us to verify: a
# last-green resolution failure must never suppress the Slack notification itself.
FAKE_GH_DIR="$(mktemp -d)"
trap 'rm -rf "$FAKE_GH_DIR"' EXIT
cat >"$FAKE_GH_DIR/gh" <<'EOS'
#!/usr/bin/env bash
exit 1
EOS
chmod +x "$FAKE_GH_DIR/gh"
OUT="$(env -i PATH="$FAKE_GH_DIR:$PATH" WORKFLOW_FILE=nightly-full.yaml bash "$TARGET" 2>/tmp/resolve-window-last-green-sha.test.stderr)"
RC=$?
assert "exit 0 despite gh run list failure (fail-open)" "[ \"$RC\" -eq 0 ]"
assert "empty stdout when gh run list fails" "[ -z \"$OUT\" ]"
assert "emits a ::warning:: about the failure" "grep -q '::warning::.*failed to list runs' /tmp/resolve-window-last-green-sha.test.stderr"
rm -rf "$FAKE_GH_DIR"
trap - EXIT

echo "== Scenario 6 (regression guard,  review round 2): the real 'gh run list' query is"
echo "   server-side filtered by --event/--status, not an unfiltered window filtered client-side =="
# Why this scenario exists and why the others can't catch this class of bug: every other scenario
# in this file uses LAST_GREEN_RUN_LIST_JSON_OVERRIDE, which short-circuits fetch_runs_json()
# BEFORE either `gh` call happens -- so those scenarios only ever exercise the selection jq filter
# (event/conclusion/exclude-current), never the actual arguments passed to `gh run list`. A
# regression that reverts fetch_runs_json() back to a single unfiltered `gh run list --limit N`
# call (the exact defect a real checker found via 500 rows of production run history: ~91
# intervening PR runs between a schedule failure and the prior successful schedule
# run, far outside any client-side --limit) would still pass every scenario above, because the
# selection jq filter alone still returns the right answer for a SMALL fixture -- the bug only
# manifests against real, PR-dominated run volume. This scenario instead records the literal argv
# each `gh` invocation received (an argv-recording shim, mirroring Scenario 5's fake-failure shim)
# and asserts on the LOG, not on $OUT -- this is what actually fails if someone reverts to the
# unfiltered form.
GH_ARGV_SHIM_DIR="$(mktemp -d)"
GH_ARGV_LOG="$(mktemp)"
trap 'rm -rf "$GH_ARGV_SHIM_DIR"; rm -f "$GH_ARGV_LOG"' EXIT
cat >"$GH_ARGV_SHIM_DIR/gh" <<'EOS'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_ARGV_LOG"
echo '[]'
EOS
chmod +x "$GH_ARGV_SHIM_DIR/gh"
: >"$GH_ARGV_LOG"
env -i PATH="$GH_ARGV_SHIM_DIR:$PATH" GH_ARGV_LOG="$GH_ARGV_LOG" WORKFLOW_FILE=nightly-full.yaml bash "$TARGET" >/dev/null 2>&1
assert "exactly two 'gh run list' invocations (one per event)" \
  "[ \"\$(wc -l < \"$GH_ARGV_LOG\")\" -eq 2 ]"
assert "one invocation targets --event schedule" \
  "grep -q -- '--event schedule' \"$GH_ARGV_LOG\""
assert "one invocation targets --event workflow_dispatch" \
  "grep -q -- '--event workflow_dispatch' \"$GH_ARGV_LOG\""
assert "both invocations request --status success (server-side, not client-side only)" \
  "[ \"\$(grep -c -- '--status success' \"$GH_ARGV_LOG\")\" -eq 2 ]"
assert "no invocation is missing --event (the regression this guards against: an unfiltered window)" \
  "! grep -qv -- '--event' \"$GH_ARGV_LOG\""
rm -rf "$GH_ARGV_SHIM_DIR"
rm -f "$GH_ARGV_LOG"
trap - EXIT

echo "== Scenario 7 (regression guard): schedule/dispatch results are combined without"
echo "   process substitution (CodeBuild Lambda runners have no /dev/fd) =="
assert "target script contains no process substitution '<('" \
  "! grep -qF '<(' \"$TARGET\""
GH_SPLIT_SHIM_DIR="$(mktemp -d)"
trap 'rm -rf "$GH_SPLIT_SHIM_DIR"' EXIT
cat >"$GH_SPLIT_SHIM_DIR/gh" <<'EOS'
#!/usr/bin/env bash
case "$*" in
  *"--event schedule"*) echo "${GH_SCHEDULE_JSON:-[]}" ;;
  *"--event workflow_dispatch"*) echo "${GH_DISPATCH_JSON:-[]}" ;;
  *) exit 1 ;;
esac
EOS
chmod +x "$GH_SPLIT_SHIM_DIR/gh"
SCHEDULE_ONLY='[{"databaseId": 400, "event": "schedule", "status": "completed", "conclusion": "success", "headSha": "11110a1b2c3d4e5f6a7b8c9d0e1f2a3b4c111111"}]'
DISPATCH_ONLY='[{"databaseId": 500, "event": "workflow_dispatch", "status": "completed", "conclusion": "success", "headSha": "22220a1b2c3d4e5f6a7b8c9d0e1f2a3b4c222222"}]'
run PATH="$GH_SPLIT_SHIM_DIR:$PATH" GH_SCHEDULE_JSON="$SCHEDULE_ONLY" GH_DISPATCH_JSON="$DISPATCH_ONLY"
assert "combined: picks the larger databaseId across both events (dispatch 500)" "[ \"$OUT\" = '22220a1b2c3d4e5f6a7b8c9d0e1f2a3b4c222222' ]"
run PATH="$GH_SPLIT_SHIM_DIR:$PATH" GH_SCHEDULE_JSON="$SCHEDULE_ONLY" GH_DISPATCH_JSON='[]'
assert "dispatch side empty: still resolves schedule 400" "[ \"$OUT\" = '11110a1b2c3d4e5f6a7b8c9d0e1f2a3b4c111111' ]"
run PATH="$GH_SPLIT_SHIM_DIR:$PATH" GH_SCHEDULE_JSON='[]' GH_DISPATCH_JSON="$DISPATCH_ONLY"
assert "schedule side empty: still resolves dispatch 500" "[ \"$OUT\" = '22220a1b2c3d4e5f6a7b8c9d0e1f2a3b4c222222' ]"
rm -rf "$GH_SPLIT_SHIM_DIR"
trap - EXIT

echo ""

echo "== Scenario: required workflow file missing — fails closed with ::error:: (no project default) =="
OUT="$(env -i PATH="$PATH" CURRENT_RUN_ID=999 DRY_RUN=true GH_BIN=/nonexistent bash "$TARGET" 2>&1)"
RC=$?
assert "exits non-zero when no workflow file is given" "[ \"$RC\" -ne 0 ]"
assert "explains the missing input with ::error::" "grep -q '::error::' <<<\"$OUT\""

echo "== Results: ${PASS} passed, ${FAIL} failed =="
rm -f /tmp/resolve-window-last-green-sha.test.stderr
[ "$FAIL" -eq 0 ]
