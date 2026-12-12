#!/usr/bin/env bash
# preflight-cancel-stale-runs.sh — deterministically cancel stale queued/pending sibling runs in
# the full-window concurrency group before running the chain.
#
# Background: a scheduled window workflow (schedule/workflow_dispatch) uses
# `concurrency: { group: <window-group>, cancel-in-progress: false }`. cancel-in-progress:
# false is correct for not killing an actively-running deploy, but it gives no mechanism to evict
# a run that is NOT actually running (stuck at queued/pending, e.g. after a CI runner platform
# migration left a run referencing a stale workflow definition that no runner will ever claim).
# Such a run occupies the front of the concurrency group's FIFO queue indefinitely and blocks
# every subsequent nightly run behind it -- in practice this blocked several consecutive nights
# until a human manually cancelled the wedged run each time.
#
# Fix adopted: once *this* run has actually
# been dequeued and started executing (which is the only way this script itself can run), sweep
# the concurrency group's run history for other queued/pending runs OLDER than this run (smaller
# databaseId) and cancel them. in_progress runs are never touched (cancel-in-progress: false's
# intent is preserved) -- only runs that are not actually doing any work get evicted. This turns
# "N nights of stale runs requires N manual cancellations" into "one natural/manual dequeue self
# -heals the rest of the pile-up" .
#
# Scope: only schedule/workflow_dispatch runs of THIS workflow share the window's
# group (PR runs are expected to use a distinct per-PR group), so filtering candidate runs by `event` is an exact proxy for "same
# concurrency group" -- gh run list's --json output has no direct concurrency-group field.
#
# Required env:
#   CURRENT_RUN_ID   github.run_id of the invoking run (runs with databaseId >= this are never
#                    cancelled -- this excludes the run itself and any newer runs).
# Optional env:
#   WORKFLOW_FILE                       workflow file to scope the run list to (no default; one of
#                                        WORKFLOW_FILE / WORKFLOW_FILES is required). Ignored when
#                                        WORKFLOW_FILES is set.
#   WORKFLOW_FILES                      space-separated list of workflow files that
#                                        share the invoking run's concurrency group. When set,
#                                        each file is queried independently (queued + pending)
#                                        and the results are unioned before the stale-run filter
#                                        runs. Needed when several window workflows share one
#                                        concurrency group -- a single WORKFLOW_FILE would miss a
#                                        wedged run in a sibling file (the same deadlock
#                                        mechanism, across files instead of within one).
#   TARGET_EVENTS                       space-separated list of triggering events that share the
#                                        current run's concurrency group (default:
#                                        "schedule workflow_dispatch")
#   GH_RUN_LIST_LIMIT                   how many recent runs to fetch (default: 100)
#   DRY_RUN                             "true" prints the runs that WOULD be cancelled and exits
#                                        0 without calling `gh run cancel` (default: "false")
#   GH_BIN                              `gh` binary to invoke (default: "gh"). The
#                                        offline testability hook for the multi-file query path
#                                        (tests/preflight-cancel-stale-runs.test.sh points this at
#                                        a fake `gh` that records `--workflow` args per call).
#   PREFLIGHT_RUN_LIST_JSON_OVERRIDE    when set, used verbatim instead of calling
#                                        `gh run list` (no network / no GH_TOKEN needed). This is
#                                        the offline testability hook used by
#                                        tests/preflight-cancel-stale-runs.test.sh for the
#                                        single-fixture scenarios (short-circuits before any
#                                        per-file query, so it cannot exercise WORKFLOW_FILES).
#
# Fail-open: any error listing/cancelling runs is logged as a warning and the script still exits
# 0 -- this preflight step must never block the full-window chain it is meant to protect.
#
# Usage: bash scripts/ci/stale-runs/preflight-cancel-stale-runs.sh
#   exit 0 always (fail-open design).

set -uo pipefail

WORKFLOW_FILE="${WORKFLOW_FILE:-}"
WORKFLOW_FILES="${WORKFLOW_FILES:-}"
if [ -z "$WORKFLOW_FILE" ] && [ -z "${WORKFLOW_FILES//[[:space:]]/}" ]; then
  echo "::error::preflight-cancel-stale-runs: WORKFLOW_FILES (or WORKFLOW_FILE) is required" >&2
  exit 1
fi
CURRENT_RUN_ID="${CURRENT_RUN_ID:?CURRENT_RUN_ID env var is required (pass github.run_id)}"
TARGET_EVENTS="${TARGET_EVENTS:-schedule workflow_dispatch}"
GH_RUN_LIST_LIMIT="${GH_RUN_LIST_LIMIT:-100}"
DRY_RUN="${DRY_RUN:-false}"
GH_BIN="${GH_BIN:-gh}"

# Fetch candidate (queued/pending) runs, unioned across every file in WORKFLOW_FILES (falling
# back to the single WORKFLOW_FILE when WORKFLOW_FILES is unset), as JSON. Prefers
# PREFLIGHT_RUN_LIST_JSON_OVERRIDE (offline testability hook) over real `gh run list` calls.
#
# Uses `gh run list --status queued` / `--status pending` (server-side filter) rather than an
# unfiltered `--limit N` window: these workflows also trigger on nearly every non-docs PR push,
# so an unfiltered newest-first window of N runs is dominated by PR runs and could push an old
# wedged nightly run outside the window, silently missing it.
fetch_runs_json() {
  if [[ -n "${PREFLIGHT_RUN_LIST_JSON_OVERRIDE:-}" ]]; then
    printf '%s' "$PREFLIGHT_RUN_LIST_JSON_OVERRIDE"
    return 0
  fi
  local -a files_to_query
  if [[ -n "$WORKFLOW_FILES" ]]; then
    read -ra files_to_query <<<"$WORKFLOW_FILES"
  else
    files_to_query=("$WORKFLOW_FILE")
  fi
  local wf queued_json pending_json all_json='[]' combined
  for wf in "${files_to_query[@]}"; do
    queued_json="$("$GH_BIN" run list --workflow "$wf" --status queued --limit "$GH_RUN_LIST_LIMIT" --json databaseId,status,event,createdAt)" || return 1
    pending_json="$("$GH_BIN" run list --workflow "$wf" --status pending --limit "$GH_RUN_LIST_LIMIT" --json databaseId,status,event,createdAt)" || return 1
    # /dev/fd 非依存のためパイプで結合する（Lambda ランナーに /dev/fd が無い）。
    combined="$(printf '%s\n%s\n' "$queued_json" "$pending_json" | jq -s 'add')" || return 1
    all_json="$(printf '%s\n%s\n' "$all_json" "$combined" | jq -s 'add')" || return 1
  done
  printf '%s' "$all_json"
}

main() {
  local runs_json
  if ! runs_json="$(fetch_runs_json)"; then
    echo "::warning::preflight-cancel-stale-runs: failed to list runs for workflow=${WORKFLOW_FILE}; skipping (fail-open)" >&2
    return 0
  fi

  local -a target_events_arr
  read -ra target_events_arr <<<"$TARGET_EVENTS"
  local events_jq
  events_jq="$(printf '%s\n' "${target_events_arr[@]}" | jq -R . | jq -s .)"

  # queued/pending runs, triggered by an event sharing this run's concurrency group, strictly
  # older (smaller databaseId) than CURRENT_RUN_ID. in_progress is intentionally excluded.
  local stale_ids
  stale_ids="$(printf '%s' "$runs_json" | jq -r \
    --argjson events "$events_jq" \
    --argjson current "$CURRENT_RUN_ID" \
    '[.[] | select(
        (.status == "queued" or .status == "pending") and
        ((.event as $e | $events | index($e)) != null) and
        (.databaseId < $current)
      ) | .databaseId] | .[]' 2>/dev/null)"

  if [[ -z "$stale_ids" ]]; then
    echo "preflight-cancel-stale-runs: no stale queued/pending runs found for workflow=${WORKFLOW_FILE} older than run ${CURRENT_RUN_ID}."
    return 0
  fi

  echo "preflight-cancel-stale-runs: stale queued/pending run(s) older than current run ${CURRENT_RUN_ID}:"
  echo "$stale_ids"

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "preflight-cancel-stale-runs: [dry-run] would cancel the above run(s); gh run cancel NOT called."
    return 0
  fi

  local id
  while IFS= read -r id; do
    [[ -z "$id" ]] && continue
    echo "preflight-cancel-stale-runs: cancelling stale run ${id} ..."
    if ! "$GH_BIN" run cancel "$id"; then
      echo "::warning::preflight-cancel-stale-runs: failed to cancel run ${id} (may have already completed/been cancelled); continuing" >&2
    fi
  done <<<"$stale_ids"

  return 0
}

main "$@"
