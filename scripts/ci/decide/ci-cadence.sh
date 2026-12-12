#!/usr/bin/env bash
#
# Pure decision logic for the CI cadence level declared in .github/ci-cadence.yaml
#.
#
# WHY a single entry-guard script instead of an `if:` per job scattered across 4
# window files:  already showed that CI cadence is worth tuning
# down when the run count itself (not any single guard) drives the residual
# cost. Before this script, "lower the cadence" meant editing cron expressions
# and job-level `if:` conditions across several workflow files by hand. This
# script collapses that into one decision function per window, driven by one
# value (`level` in .github/ci-cadence.yaml), so switching cadence is a
# 1-line/1-file PR instead of a multi-file workflow edit.
#
# No I/O: this script never reads .github/ci-cadence.yaml itself (the caller
# reads the `level:` line and passes it in) and never calls gh/git/curl. That
# keeps it fully offline-testable (scripts/ci/decide/ci-cadence.test.sh).
#
# Usage:
#   ci-cadence.sh <level> <window> <event_name> <jst_weekday>
#
#   level:        lean | standard | release (the value of .github/ci-cadence.yaml's
#                 `level:` line)
#   window:       light-window | nightly-full | weekly-cold-create | weekly-coverage
#   event_name:   the triggering github.event_name. workflow_dispatch (a human
#                 pressed the button) always gets the `standard` cadence for the
#                 window, regardless of `level` -- an explicit manual run is
#                 never second-guessed by an automated cadence throttle.
#   jst_weekday:  1-7 (ISO-8601, as produced by `TZ=Asia/Tokyo date +%u`;
#                 1=Monday .. 7=Sunday)
#
# stdout (5 lines, in this order):
#   run_static_checks=true|false
#   run_validate=true|false
#   run_frontend_e2e=true|false
#   run_coverage=true|false
#   run_deploy_test=true|false
#
# An unknown level, an unknown window, or a jst_weekday outside 1-7 is a caller
# bug (drift between this script and .github/ci-cadence.yaml / the workflow
# files) and fails closed: a message on stderr, exit 2, nothing on stdout.
#
# Run the tests: bash scripts/ci/decide/ci-cadence.test.sh
set -euo pipefail

usage() {
  printf 'usage: %s <level> <window> <event_name> <jst_weekday>\n' "$0" >&2
  printf '  level:       lean | standard | release\n' >&2
  printf '  window:      light-window | nightly-full | weekly-cold-create | weekly-coverage\n' >&2
  printf '  event_name:  github.event_name (workflow_dispatch forces the standard cadence)\n' >&2
  printf '  jst_weekday: 1-7 (TZ=Asia/Tokyo date +%%u; 1=Mon .. 7=Sun)\n' >&2
}

# emit <static> <validate> <frontend_e2e> <coverage> <deploy_test>
emit() {
  printf 'run_static_checks=%s\n' "$1"
  printf 'run_validate=%s\n' "$2"
  printf 'run_frontend_e2e=%s\n' "$3"
  printf 'run_coverage=%s\n' "$4"
  printf 'run_deploy_test=%s\n' "$5"
}

# standard_line <window> -- the current (pre-cadence) behavior, unchanged by
# this script's introduction. Also what every window falls back to on
# workflow_dispatch, and what weekly-cold-create / weekly-coverage always use
# (both windows are exempt from cadence throttling: weekly-cold-create exists
# to detect AWS-side drift even in a code-quiet week, and weekly-coverage
# already runs only 1x/week so there is nothing left to thin out).
standard_line() {
  case "$1" in
    light-window) emit true false false false false ;;
    nightly-full) emit true true true false true ;;
    weekly-cold-create) emit true true true false true ;;
    weekly-coverage) emit false false false true false ;;
    *) return 1 ;;
  esac
}

if [ "$#" -ne 4 ]; then
  usage
  exit 2
fi

level="$1"
window="$2"
event_name="$3"
weekday="$4"

case "$window" in
  light-window | nightly-full | weekly-cold-create | weekly-coverage) ;;
  *)
    printf 'unknown window: %s\n' "$window" >&2
    exit 2
    ;;
esac

case "$level" in
  lean | standard | release) ;;
  *)
    printf 'unknown level: %s\n' "$level" >&2
    exit 2
    ;;
esac

case "$weekday" in
  1 | 2 | 3 | 4 | 5 | 6 | 7) ;;
  *)
    printf 'invalid jst_weekday (must be 1-7): %s\n' "$weekday" >&2
    exit 2
    ;;
esac

# A human pressed "Run workflow": deploy the standard cadence and let the
# throttle never apply to a manual run.
if [ "$event_name" = "workflow_dispatch" ]; then
  standard_line "$window"
  exit 0
fi

if [ "$level" = "standard" ]; then
  standard_line "$window"
  exit 0
fi

# weekly-cold-create and weekly-coverage are not throttled at any level (see
# standard_line's comment above).
case "$window" in
  weekly-cold-create | weekly-coverage)
    standard_line "$window"
    exit 0
    ;;
esac

if [ "$level" = "lean" ]; then
  case "$window" in
    light-window)
      # lean: light window only runs once a week (JST Sunday), instead of daily.
      if [ "$weekday" = "7" ]; then
        emit true false false false false
      else
        emit false false false false false
      fi
      ;;
    nightly-full)
      # lean: full window runs on JST Tue/Thu/Sat, the same days as the cron.
      case "$weekday" in
        2 | 4 | 6) emit true true true false true ;;
        *) emit false false false false false ;;
      esac
      ;;
  esac
  exit 0
fi

# level=release
case "$window" in
  light-window)
    # release: light window also runs validate/frontend-e2e (not just static
    # checks), and adds a daily coverage run -- except on JST Sunday, when
    # weekly-coverage.yaml already runs coverage at the same time (13:00 JST)
    # and running it twice would be redundant. deploy_test stays false: the
    # light window has no deploy job to gate.
    if [ "$weekday" = "7" ]; then
      emit true true true false false
    else
      emit true true true true false
    fi
    ;;
  nightly-full)
    # release: full window cadence is unchanged from standard.
    standard_line "$window"
    ;;
esac
