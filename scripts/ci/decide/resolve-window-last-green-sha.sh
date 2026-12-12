#!/usr/bin/env bash
# resolve-window-last-green-sha.sh — find the headSha of the most recent full-window
# (schedule/workflow_dispatch) nightly-full.yaml run that concluded "success".
#
# Background:  collapsed the shared e2e environment's deploy+E2E from every push(dev) to
# a once-daily window, so when the window goes red the failure could be caused by any of the day's
# merges (a whole day's worth of bisection instead of one). Two of the three mitigations already
# exist (workflow_dispatch's target_bc input as the bisection entry point; the test job already
# uses per-BC scripts). This script provides the third: resolving "the last known-good commit" so
# the Slack notification (window-notify-slack-payload.sh) can print a concrete commit range to
# start bisecting from, without a human first hunting through run history.
#
# This script ONLY queries `gh run list` and prints a single headSha (or an empty string) to
# stdout — it never touches Slack, never posts anywhere, and performs no formatting (that is
# window-notify-slack-payload.sh's job; the two are intentionally split so the pure formatting
# logic stays offline-testable without a `gh`/network dependency — see that script's header).
#
# Query design (fixed in review): nightly-full.yaml also triggers on
# nearly every non-docs pull_request, so an UNFILTERED `--limit N` window of recent runs is
# dominated by PR runs and can push the last schedule/workflow_dispatch success far outside the
# window. This was measured empirically against real run history: one schedule failure
# had its most recent prior successful schedule run 91 runs back, and per-day run counts (25 / 87
# / 124+ observed across three days) regularly exceed any reasonable client-side --limit. A
# client-side jq filter over an unfiltered window therefore silently degrades to "no last-green
# found" on most real days -- fail-open masks this as a quiet, undetected loss of the feature
# rather than an error. Fixed by filtering server-side: two `gh run list` calls, one per event
# (--event accepts only a single value), each with --status success (gh's --status flag also
# accepts conclusion values, matching scripts/ci/stale-runs/preflight-cancel-stale-runs.sh's `--status
# queued`/`--status pending` idiom for the same reason -- narrow the query at the source instead
# of over-fetching and filtering client-side). Results are piped into `jq -s add`, the same
# combine preflight-cancel-stale-runs.sh uses for its queued/pending calls (both use a pipe, not
# process substitution: the CodeBuild Lambda runner has no /dev/fd). `gh run list`
# emits `[]` (not empty output) for a query with zero matches, so `add` over two array arguments
# is always well-defined even when one side is empty.
#
# The client-side event/conclusion filter is intentionally KEPT after adding the server-side
# flags (defense in depth): it costs nothing, keeps the existing offline fixtures meaningful, and
# guards against a `gh` version whose `--status success` semantics might differ from what this
# script assumes.
#
# Fail-open (important): resolution failure (auth issue, API outage, no matching run, `gh` not on
# PATH, ...) must NEVER prevent the caller's Slack notification from firing — that would reintroduce
# the "masking via silence" failure mode already fixed once previously. This script
# therefore always exits 0 and treats "could not resolve" as a valid, expected result: it prints an
# empty string to stdout and a `::warning::` to stderr instead of a non-zero exit. Callers must not
# gate the notification step on this script's exit code (there is deliberately nothing to gate on).
#
# Optional env:
#   WORKFLOW_FILE                        workflow file to scope the run list to (default:
#                                         nightly-full.yaml)
#   GH_RUN_LIST_LIMIT                    how many recent successful runs to fetch PER EVENT
#                                         (default: 5 -- each `gh run list` call is already
#                                         server-side filtered to a single event and
#                                         status=success, so only a small buffer is needed to
#                                         cover the CURRENT_RUN_ID-exclusion edge case; this is
#                                         NOT the same knob as the pre-fix unfiltered window).
#   CURRENT_RUN_ID                       when set, runs with this databaseId are excluded from
#                                         candidates (excludes the invoking run itself; it can
#                                         never have concluded "success" yet anyway, but this
#                                         guards against a same-second race).
#   LAST_GREEN_RUN_LIST_JSON_OVERRIDE    when set, used verbatim instead of calling `gh run list`
#                                         (no network / no GH_TOKEN needed, and bypasses BOTH `gh`
#                                         calls). This is the offline testability hook used by
#                                         tests/resolve-window-last-green-sha.test.sh for
#                                         selection-logic fixtures, mirroring
#                                         PREFLIGHT_RUN_LIST_JSON_OVERRIDE in
#                                         scripts/ci/stale-runs/preflight-cancel-stale-runs.sh. It does NOT
#                                         exercise the server-side --event/--status query
#                                         construction itself -- that is covered separately by an
#                                         argv-recording `gh` shim (see the test file's "server-side
#                                         filter" scenario), since a fixture short-circuits
#                                         fetch_runs_json() before either `gh` call happens.
#
# Usage: bash scripts/ci/decide/resolve-window-last-green-sha.sh
#   stdout: the resolved headSha, or an empty string if none could be resolved
#   exit 0: always (fail-open design, matching scripts/ci/stale-runs/preflight-cancel-stale-runs.sh)

set -uo pipefail

WORKFLOW_FILE="${WORKFLOW_FILE:-}"
if [ -z "$WORKFLOW_FILE" ]; then
  echo "::error::resolve-window-last-green-sha: WORKFLOW_FILE is required" >&2
  exit 1
fi
GH_RUN_LIST_LIMIT="${GH_RUN_LIST_LIMIT:-5}"
CURRENT_RUN_ID="${CURRENT_RUN_ID:-}"

# Fetch candidate (server-side: event=schedule|workflow_dispatch, status=success) runs for
# WORKFLOW_FILE as JSON. Prefers LAST_GREEN_RUN_LIST_JSON_OVERRIDE (offline testability hook) over
# real `gh run list` calls.
#
# `--event` only accepts a single value, so this is necessarily two calls (one per event) --
# same shape as preflight-cancel-stale-runs.sh's two `--status` calls, combined the same way
# (piped into `jq -s 'add'`).
fetch_runs_json() {
  if [[ -n "${LAST_GREEN_RUN_LIST_JSON_OVERRIDE:-}" ]]; then
    printf '%s' "$LAST_GREEN_RUN_LIST_JSON_OVERRIDE"
    return 0
  fi
  local schedule_json dispatch_json
  schedule_json="$(gh run list --workflow "$WORKFLOW_FILE" --event schedule --status success \
    --limit "$GH_RUN_LIST_LIMIT" --json databaseId,event,status,conclusion,headSha,createdAt)" || return 1
  dispatch_json="$(gh run list --workflow "$WORKFLOW_FILE" --event workflow_dispatch --status success \
    --limit "$GH_RUN_LIST_LIMIT" --json databaseId,event,status,conclusion,headSha,createdAt)" || return 1
  # /dev/fd 非依存のためパイプで結合する（Lambda ランナーに /dev/fd が無い）。
  printf '%s\n%s\n' "$schedule_json" "$dispatch_json" | jq -s 'add'
}

main() {
  local runs_json
  if ! runs_json="$(fetch_runs_json)"; then
    echo "::warning::resolve-window-last-green-sha: failed to list runs for workflow=${WORKFLOW_FILE}; commit-range triage will be omitted (fail-open)" >&2
    printf ''
    return 0
  fi

  # Most recent (largest databaseId) run triggered by schedule/workflow_dispatch that concluded
  # "success", excluding CURRENT_RUN_ID when given. This re-applies the event/conclusion filter
  # client-side even though fetch_runs_json() already filters server-side (defense in depth --
  # see header comment). sort_by + last (rather than a jq --sort/-s convenience) matches the
  # selection style already used by preflight-cancel-stale-runs.sh.
  local sha
  sha="$(printf '%s' "$runs_json" | jq -r \
    --argjson current "${CURRENT_RUN_ID:-null}" \
    '[.[] | select(
        (.event == "schedule" or .event == "workflow_dispatch") and
        .conclusion == "success" and
        ($current == null or .databaseId != $current)
      )] | sort_by(.databaseId) | last | .headSha // empty' 2>/dev/null)"

  if [[ -z "$sha" ]]; then
    echo "resolve-window-last-green-sha: no prior successful full-window run found for workflow=${WORKFLOW_FILE}" >&2
  fi

  printf '%s' "$sha"
  return 0
}

main "$@"
