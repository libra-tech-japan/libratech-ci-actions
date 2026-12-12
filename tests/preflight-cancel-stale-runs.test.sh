#!/usr/bin/env bash
# Offline dry-run tests for scripts/ci/stale-runs/preflight-cancel-stale-runs.sh.
#
# Fully offline: PREFLIGHT_RUN_LIST_JSON_OVERRIDE feeds a fixed `gh run list --json` payload
# instead of calling `gh run list`, and DRY_RUN=true prevents any `gh run cancel` call. No
# network, no GH_TOKEN.
#
# Run: bash tests/preflight-cancel-stale-runs.test.sh   (exit 0 = all pass)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$SCRIPT_DIR/scripts/ci/stale-runs/preflight-cancel-stale-runs.sh"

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
  # shellcheck disable=SC2034  # OUT is consumed via `eval` inside assert() below (not a direct
  # $OUT reference shellcheck can trace statically).
  OUT="$(env -i PATH="$PATH" WORKFLOW_FILE="${WORKFLOW_FILE_FOR_TEST-nightly-full.yaml}" "$@" bash "$TARGET" 2>/tmp/preflight-cancel-stale-runs.test.stderr)"
  RC=$?
}

FIXTURE_JSON='[
  {"databaseId": 100, "status": "queued",     "event": "schedule",         "createdAt": "2026-07-23T18:30:00Z"},
  {"databaseId": 150, "status": "in_progress","event": "workflow_dispatch","createdAt": "2026-07-24T09:00:00Z"},
  {"databaseId": 200, "status": "pending",    "event": "schedule",         "createdAt": "2026-07-25T18:30:00Z"},
  {"databaseId": 250, "status": "completed",  "event": "schedule",         "createdAt": "2026-07-25T18:31:00Z"},
  {"databaseId": 300, "status": "queued",     "event": "pull_request",     "createdAt": "2026-07-26T01:00:00Z"},
  {"databaseId": 400, "status": "queued",     "event": "schedule",         "createdAt": "2026-07-26T18:30:00Z"}
]'

echo "== Scenario 1: dry-run reports only older queued/pending schedule|workflow_dispatch runs =="
run CURRENT_RUN_ID="400" DRY_RUN="true" PREFLIGHT_RUN_LIST_JSON_OVERRIDE="$FIXTURE_JSON"
assert "exit 0 on dry-run" "[ \"$RC\" -eq 0 ]"
assert "includes stale queued run 100" "grep -qE '^100\$' <<<\"\$OUT\""
assert "includes stale pending run 200" "grep -qE '^200\$' <<<\"\$OUT\""
assert "excludes in_progress run 150" "! grep -qE '^150\$' <<<\"\$OUT\""
assert "excludes completed run 250" "! grep -qE '^250\$' <<<\"\$OUT\""
assert "excludes pull_request-event run 300 (different concurrency group)" "! grep -qE '^300\$' <<<\"\$OUT\""
assert "excludes the current run itself (400)" "! grep -qE '^400\$' <<<\"\$OUT\""
assert "dry-run never calls gh run cancel" "grep -q '\[dry-run\] would cancel' <<<\"\$OUT\""

echo "== Scenario 2: no stale runs older than current -> clean no-op, exit 0 =="
run CURRENT_RUN_ID="1" DRY_RUN="true" PREFLIGHT_RUN_LIST_JSON_OVERRIDE="$FIXTURE_JSON"
assert "exit 0 with nothing to cancel" "[ \"$RC\" -eq 0 ]"
assert "reports no stale runs found" "grep -q 'no stale queued/pending runs found' <<<\"\$OUT\""

echo "== Scenario 3: empty run list -> clean no-op, exit 0 =="
run CURRENT_RUN_ID="400" DRY_RUN="true" PREFLIGHT_RUN_LIST_JSON_OVERRIDE="[]"
assert "exit 0 on empty run list" "[ \"$RC\" -eq 0 ]"

echo "== Scenario 4: missing CURRENT_RUN_ID -> non-zero exit (fails closed on caller bug) =="
run DRY_RUN="true" PREFLIGHT_RUN_LIST_JSON_OVERRIDE="$FIXTURE_JSON"
assert "non-zero exit without CURRENT_RUN_ID" "[ \"$RC\" -ne 0 ]"

echo "== Scenario 5: real 'gh run list' failure -> fail-open (exit 0, warns, no override) =="
# No PREFLIGHT_RUN_LIST_JSON_OVERRIDE here: this exercises fetch_runs_json()'s actual `gh run
# list` call path, which the other 4 scenarios never touch. A fake `gh` shim that always exits 1
# stands in for a real failure (auth expired / API outage / rate limit).
FAKE_GH_DIR="$(mktemp -d)"
trap 'rm -rf "$FAKE_GH_DIR"' EXIT
cat >"$FAKE_GH_DIR/gh" <<'EOS'
#!/usr/bin/env bash
exit 1
EOS
chmod +x "$FAKE_GH_DIR/gh"
# shellcheck disable=SC2034  # OUT is consumed via `eval` inside assert() below, same pattern as
# run() above.
OUT="$(env -i PATH="$FAKE_GH_DIR:$PATH" CURRENT_RUN_ID="999" WORKFLOW_FILE=nightly-full.yaml bash "$TARGET" 2>&1)"
RC=$?
assert "exit 0 despite gh run list failure (fail-open)" "[ \"$RC\" -eq 0 ]"
assert "emits a ::warning:: about the failure" "grep -q '::warning::.*failed to list runs' <<<\"\$OUT\""
rm -rf "$FAKE_GH_DIR"
trap - EXIT

echo "== Scenario 6: TARGET_EVENTS=push scopes to push-triggered runs only =="
# A push-triggered window's preflight job sets TARGET_EVENTS="push" when the invoking run itself is a
# push(dev) run (its own group), so this run's stale-eviction must only ever touch other
# push runs -- never schedule/workflow_dispatch runs, which share a different, unrelated
# concurrency group (the scheduled window's) that this run was never blocking or blocked by.
PUSH_FIXTURE_JSON='[
  {"databaseId": 500, "status": "queued",     "event": "push",              "createdAt": "2026-08-08T04:05:45Z"},
  {"databaseId": 550, "status": "pending",    "event": "push",              "createdAt": "2026-08-08T04:33:21Z"},
  {"databaseId": 600, "status": "queued",     "event": "schedule",          "createdAt": "2026-08-08T18:30:00Z"},
  {"databaseId": 650, "status": "queued",     "event": "workflow_dispatch", "createdAt": "2026-08-08T18:35:00Z"},
  {"databaseId": 700, "status": "in_progress","event": "push",              "createdAt": "2026-08-08T06:26:00Z"},
  {"databaseId": 800, "status": "queued",     "event": "push",              "createdAt": "2026-08-08T06:28:32Z"}
]'
run CURRENT_RUN_ID="800" TARGET_EVENTS="push" DRY_RUN="true" PREFLIGHT_RUN_LIST_JSON_OVERRIDE="$PUSH_FIXTURE_JSON"
assert "exit 0 on push-scoped dry-run" "[ \"$RC\" -eq 0 ]"
assert "includes stale queued push run 500" "grep -qE '^500\$' <<<\"\$OUT\""
assert "includes stale pending push run 550" "grep -qE '^550\$' <<<\"\$OUT\""
assert "excludes schedule run 600 (unrelated concurrency group)" "! grep -qE '^600\$' <<<\"\$OUT\""
assert "excludes workflow_dispatch run 650 (unrelated concurrency group)" "! grep -qE '^650\$' <<<\"\$OUT\""
assert "excludes in_progress push run 700 (never evict a running deploy)" "! grep -qE '^700\$' <<<\"\$OUT\""
assert "excludes the current run itself (800)" "! grep -qE '^800\$' <<<\"\$OUT\""

echo "== Scenario 7: default TARGET_EVENTS (nightly-scoped run) still excludes push runs =="
# The inverse of Scenario 6: a schedule/workflow_dispatch run (TARGET_EVENTS left at its default)
# must not treat push runs as stale siblings either -- the two concurrency groups never block
# each other in either direction.
run CURRENT_RUN_ID="800" DRY_RUN="true" PREFLIGHT_RUN_LIST_JSON_OVERRIDE="$PUSH_FIXTURE_JSON"
assert "exit 0 on nightly-scoped dry-run" "[ \"$RC\" -eq 0 ]"
assert "includes stale queued schedule run 600" "grep -qE '^600\$' <<<\"\$OUT\""
assert "includes stale queued workflow_dispatch run 650" "grep -qE '^650\$' <<<\"\$OUT\""
assert "excludes push run 500 (unrelated concurrency group)" "! grep -qE '^500\$' <<<\"\$OUT\""
assert "excludes push run 550 (unrelated concurrency group)" "! grep -qE '^550\$' <<<\"\$OUT\""
assert "excludes in_progress push run 700" "! grep -qE '^700\$' <<<\"\$OUT\""

echo "== Scenario 8: WORKFLOW_FILES queries multiple workflow files independently =="
# Several window workflows (nightly-full.yaml / weekly-cold-create.yaml /
# weekly-flaky.yaml in the fixtures) share one concurrency group. A single
# WORKFLOW_FILE would only see stale runs of its own file and miss stuck siblings in the
# other two -- exactly the  deadlock mechanism, just across files instead of within
# one. WORKFLOW_FILES (space-separated) must query every listed file and union the results.
# PREFLIGHT_RUN_LIST_JSON_OVERRIDE is intentionally NOT set here: it short-circuits
# fetch_runs_json() before any per-file `gh run list` call, so it cannot exercise per-file
# querying. Instead GH_BIN points at a fake `gh` that records every `--workflow` value it was
# invoked with and returns a fixture keyed on that value.
FAKE_GH_DIR2="$(mktemp -d)"
trap 'rm -rf "$FAKE_GH_DIR2"' EXIT
GH_CALL_LOG="$FAKE_GH_DIR2/calls.log"
cat >"$FAKE_GH_DIR2/gh" <<EOS
#!/usr/bin/env bash
set -uo pipefail
if [ "\$1" = "run" ] && [ "\$2" = "list" ]; then
  workflow=""
  status=""
  args=("\$@")
  for ((i = 0; i < \${#args[@]}; i++)); do
    if [ "\${args[i]}" = "--workflow" ]; then workflow="\${args[i+1]}"; fi
    if [ "\${args[i]}" = "--status" ]; then status="\${args[i+1]}"; fi
  done
  echo "\$workflow \$status" >>"$GH_CALL_LOG"
  case "\$workflow" in
    nightly-full.yaml)
      if [ "\$status" = "queued" ]; then
        echo '[{"databaseId": 111, "status": "queued", "event": "schedule", "createdAt": "2026-09-01T00:00:00Z"}]'
      else
        echo '[]'
      fi
      ;;
    weekly-cold-create.yaml)
      if [ "\$status" = "queued" ]; then
        echo '[{"databaseId": 222, "status": "queued", "event": "schedule", "createdAt": "2026-09-01T00:00:00Z"}]'
      else
        echo '[]'
      fi
      ;;
    *)
      echo '[]'
      ;;
  esac
  exit 0
fi
exit 1
EOS
chmod +x "$FAKE_GH_DIR2/gh"
# shellcheck disable=SC2034  # OUT is consumed via `eval` inside assert() below, same pattern as
# run() above.
OUT="$(env -i PATH="$FAKE_GH_DIR2:$PATH" CURRENT_RUN_ID="999" DRY_RUN="true" GH_BIN="$FAKE_GH_DIR2/gh" WORKFLOW_FILES='nightly-full.yaml weekly-cold-create.yaml' bash "$TARGET" 2>&1)"
RC=$?
assert "exit 0 with WORKFLOW_FILES set" "[ \"$RC\" -eq 0 ]"
assert "includes stale run from nightly-full.yaml (111)" "grep -qE '^111\$' <<<\"\$OUT\""
assert "includes stale run from weekly-cold-create.yaml (222)" "grep -qE '^222\$' <<<\"\$OUT\""
assert "queried nightly-full.yaml queued and pending (2 calls)" "[ \"\$(grep -c '^nightly-full.yaml ' \"$GH_CALL_LOG\")\" -eq 2 ]"
assert "queried weekly-cold-create.yaml queued and pending (2 calls)" "[ \"\$(grep -c '^weekly-cold-create.yaml ' \"$GH_CALL_LOG\")\" -eq 2 ]"
rm -rf "$FAKE_GH_DIR2"
trap - EXIT

echo "== Scenario 9: WORKFLOW_FILES unset falls back to the single WORKFLOW_FILE query =="
# Negative case for the same feature: when WORKFLOW_FILES is not set, behavior must be
# unchanged from before this feature existed -- exactly one file (WORKFLOW_FILE) is queried,
# via GH_BIN (defaulting to "gh" in production; pointed at the fake here).
FAKE_GH_DIR3="$(mktemp -d)"
trap 'rm -rf "$FAKE_GH_DIR3"' EXIT
GH_CALL_LOG3="$FAKE_GH_DIR3/calls.log"
cat >"$FAKE_GH_DIR3/gh" <<EOS
#!/usr/bin/env bash
set -uo pipefail
if [ "\$1" = "run" ] && [ "\$2" = "list" ]; then
  workflow=""
  args=("\$@")
  for ((i = 0; i < \${#args[@]}; i++)); do
    if [ "\${args[i]}" = "--workflow" ]; then workflow="\${args[i+1]}"; fi
  done
  echo "\$workflow" >>"$GH_CALL_LOG3"
  echo '[]'
  exit 0
fi
exit 1
EOS
chmod +x "$FAKE_GH_DIR3/gh"
# Scenario 9 asserts only on the exit code and the gh call log (not on stdout), so the output is
# discarded rather than captured -- an unused OUT here would trip shellcheck SC2034.
env -i PATH="$FAKE_GH_DIR3:$PATH" CURRENT_RUN_ID="999" DRY_RUN="true" GH_BIN="$FAKE_GH_DIR3/gh" WORKFLOW_FILE="nightly-full.yaml" bash "$TARGET" >/dev/null 2>&1
RC=$?
assert "exit 0 without WORKFLOW_FILES" "[ \"$RC\" -eq 0 ]"
assert "queries exactly 2 times (queued+pending) for the single file" "[ \"\$(wc -l <\"$GH_CALL_LOG3\")\" -eq 2 ]"
assert "never queries a file other than nightly-full.yaml" "! grep -qv '^nightly-full.yaml\$' \"$GH_CALL_LOG3\""
rm -rf "$FAKE_GH_DIR3"
trap - EXIT

echo ""
echo "== Scenario 10 (regression guard): run lists are combined without process"
echo "   substitution (CodeBuild Lambda runners have no /dev/fd) =="
assert "target script contains no process substitution '<('" \
  "! grep -qF '<(' \"$TARGET\""
echo ""

echo "== Scenario: required workflow file missing — fails closed with ::error:: (no project default) =="
OUT="$(env -i PATH="$PATH" CURRENT_RUN_ID=999 DRY_RUN=true GH_BIN=/nonexistent bash "$TARGET" 2>&1)"
RC=$?
assert "exits non-zero when no workflow file is given" "[ \"$RC\" -ne 0 ]"
assert "explains the missing input with ::error::" "grep -q '::error::' <<<\"$OUT\""

echo "== Results: ${PASS} passed, ${FAIL} failed =="
[ "$FAIL" -eq 0 ]
