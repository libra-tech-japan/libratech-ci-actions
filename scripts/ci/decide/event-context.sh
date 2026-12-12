#!/usr/bin/env bash
#
# Pure event-context decisions derived from the triggering event name
#.
#
# WHY a dedicated decision script instead of comparing `github.event_name`
# inline in YAML: two `with:`/`env:` values across this repo's workflows were
# nothing but `github.event_name == 'schedule'` (window-deadman-heartbeat's
# `should-run` input) or its negation (scheduled-dev-deploy.yaml's
# `FORCE_ALL`) -- nine bytes of logic duplicated at each call site with no
# test coverage of its own. This collapses both into one tested function,
# reading the event name via scripts/ci/lib/event-name.sh's `ci_event_name`
# (which itself reads the runner's `GITHUB_EVENT_NAME`, no `env:` plumbing
# needed) instead of the `github` context.
#
# Usage:
#   event-context.sh is-schedule
#     -> exit 0 if the triggering event is `schedule`, exit 1 otherwise.
#   event-context.sh schedule-status-for-exit-code <exit_code>
#     -> prints the tri-state schedule status (true/false/unknown) an
#        `is-schedule` exit code maps to. Callers that cannot
#        tell an ordinary "not schedule" (exit 1) apart from a script
#        failure (e.g. exit 127) run `is-schedule`, capture its exit code,
#        and pass that code here instead of branching on it directly.
#
# An unknown/missing subcommand is a caller bug and fails closed: usage on
# stderr, exit 2.
#
# Run the tests: bash scripts/ci/decide/event-context.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# load_event_name_lib -- source scripts/ci/lib/event-name.sh (ci_event_name).
#
# the source happens only inside the `is-schedule` branch, never at
# file load. `schedule-status-for-exit-code` is a pure mapping that needs no
# dependency; if the source ran unconditionally, a broken/missing
# event-name.sh would also abort that second call in window-deadman-heartbeat's
# `determine-schedule` step, so `is-schedule` would never be emitted and the
# warn step would stay silent. Sourcing this file (functions only) likewise
# must not exit the caller. This file has no `-e`, so a failed source would
# otherwise leave `ci_event_name` undefined and round "cannot tell" down to
# "not schedule" (exit 1); the dedicated exit 3 maps to `unknown` instead.
load_event_name_lib() {
  # shellcheck source=scripts/ci/lib/event-name.sh
  . "$SCRIPT_DIR/../lib/event-name.sh"
}

# is_schedule -- exit 0 if the triggering event is `schedule`, 1 otherwise,
# 3 if `ci_event_name` is not a defined function (an external command of the
# same name on PATH does not count). When this file is sourced, callers must
# call `load_event_name_lib` first; without it, `[ "" = "schedule" ]` would
# round "cannot tell" down to "not schedule" (exit 1), so the guard returns
# the same exit 3 the CLI uses for a failed source (-> `unknown`).
is_schedule() {
  declare -F ci_event_name >/dev/null 2>&1 || return 3
  [ "$(ci_event_name)" = "schedule" ]
}

# schedule_status_for_exit_code <exit_code> -- pure mapping from an exit
# code to the tri-state schedule status window-deadman-heartbeat's
# `determine-schedule` step emits: 0 -> true, 1 -> false, anything else
# (2 usage error, 127 command-not-found, etc.) -> unknown. Extracted as its
# own function/subcommand so the mapping is unit-testable without
# needing a caller that actually fails to produce those codes: before this,
# the step folded any non-zero exit into `false`, silently masking a script
# failure instead of warning about it.
schedule_status_for_exit_code() {
  case "$1" in
    0) printf 'true\n' ;;
    1) printf 'false\n' ;;
    *) printf 'unknown\n' ;;
  esac
}

usage() {
  printf 'usage: %s is-schedule\n' "$0" >&2
  printf '       %s schedule-status-for-exit-code <exit_code>\n' "$0" >&2
}

# Sourcing the file (BASH_SOURCE[0] != $0) exposes the functions without
# running anything, the same convention scripts/ci/decide/scheduled-deploy-targets.sh
# uses for its own test file.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    is-schedule)
      load_event_name_lib || exit 3
      is_schedule
      ;;
    schedule-status-for-exit-code)
      shift
      schedule_status_for_exit_code "${1:-}"
      ;;
    *)
      usage
      exit 2
      ;;
  esac
fi
