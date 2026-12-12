#!/usr/bin/env bash
#
# Tests for scripts/ci/decide/ci-cadence.sh.
#
# Table-driven: every (level, window, event_name, jst_weekday) combination the
# resolver is expected to handle is exercised here, with the expected output
# written out by hand from the .github/ci-cadence.yaml level tables — not
# copied from the implementation — so a bug that only exists in the
# implementation still gets caught.
#
# Run: bash scripts/ci/decide/ci-cadence.test.sh   (exit 0 = all pass)
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUT="$HERE/ci-cadence.sh"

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

# expected_line <level> <window> <event_name> <weekday>
# Prints the 5-line expected output for a (level, window, event, weekday)
# combination, written independently from .github/ci-cadence.yaml's level
# tables (lean / standard / release). Exits non-zero for combinations the
# resolver itself is expected to reject.
expected_line() {
  local level="$1" window="$2" event="$3" weekday="$4"

  case "$window" in
    light-window | nightly-full | weekly-cold-create | weekly-coverage) ;;
    *) return 1 ;;
  esac
  case "$level" in
    lean | standard | release) ;;
    *) return 1 ;;
  esac
  case "$weekday" in
    1 | 2 | 3 | 4 | 5 | 6 | 7) ;;
    *) return 1 ;;
  esac

  # workflow_dispatch always behaves like `standard`, regardless of level.
  local effective_level="$level"
  [ "$event" = "workflow_dispatch" ] && effective_level="standard"

  case "$effective_level" in
    standard)
      case "$window" in
        light-window) printf 'run_static_checks=true\nrun_validate=false\nrun_frontend_e2e=false\nrun_coverage=false\nrun_deploy_test=false\n' ;;
        nightly-full) printf 'run_static_checks=true\nrun_validate=true\nrun_frontend_e2e=true\nrun_coverage=false\nrun_deploy_test=true\n' ;;
        weekly-cold-create) printf 'run_static_checks=true\nrun_validate=true\nrun_frontend_e2e=true\nrun_coverage=false\nrun_deploy_test=true\n' ;;
        weekly-coverage) printf 'run_static_checks=false\nrun_validate=false\nrun_frontend_e2e=false\nrun_coverage=true\nrun_deploy_test=false\n' ;;
      esac
      ;;
    lean)
      case "$window" in
        light-window)
          if [ "$weekday" = "7" ]; then
            printf 'run_static_checks=true\nrun_validate=false\nrun_frontend_e2e=false\nrun_coverage=false\nrun_deploy_test=false\n'
          else
            printf 'run_static_checks=false\nrun_validate=false\nrun_frontend_e2e=false\nrun_coverage=false\nrun_deploy_test=false\n'
          fi
          ;;
        nightly-full)
          case "$weekday" in
            2 | 4 | 6) printf 'run_static_checks=true\nrun_validate=true\nrun_frontend_e2e=true\nrun_coverage=false\nrun_deploy_test=true\n' ;;
            *) printf 'run_static_checks=false\nrun_validate=false\nrun_frontend_e2e=false\nrun_coverage=false\nrun_deploy_test=false\n' ;;
          esac
          ;;
        weekly-cold-create) printf 'run_static_checks=true\nrun_validate=true\nrun_frontend_e2e=true\nrun_coverage=false\nrun_deploy_test=true\n' ;;
        weekly-coverage) printf 'run_static_checks=false\nrun_validate=false\nrun_frontend_e2e=false\nrun_coverage=true\nrun_deploy_test=false\n' ;;
      esac
      ;;
    release)
      case "$window" in
        light-window)
          if [ "$weekday" = "7" ]; then
            printf 'run_static_checks=true\nrun_validate=true\nrun_frontend_e2e=true\nrun_coverage=false\nrun_deploy_test=false\n'
          else
            printf 'run_static_checks=true\nrun_validate=true\nrun_frontend_e2e=true\nrun_coverage=true\nrun_deploy_test=false\n'
          fi
          ;;
        nightly-full) printf 'run_static_checks=true\nrun_validate=true\nrun_frontend_e2e=true\nrun_coverage=false\nrun_deploy_test=true\n' ;;
        weekly-cold-create) printf 'run_static_checks=true\nrun_validate=true\nrun_frontend_e2e=true\nrun_coverage=false\nrun_deploy_test=true\n' ;;
        weekly-coverage) printf 'run_static_checks=false\nrun_validate=false\nrun_frontend_e2e=false\nrun_coverage=true\nrun_deploy_test=false\n' ;;
      esac
      ;;
  esac
}

LEVELS='lean standard release'
WINDOWS='light-window nightly-full weekly-cold-create weekly-coverage'
EVENTS='schedule workflow_dispatch'
WEEKDAYS='1 2 3 4 5 6 7'

printf '=== full matrix: 3 levels x 4 windows x 2 events x 7 weekdays ===\n'
for level in $LEVELS; do
  for window in $WINDOWS; do
    for event in $EVENTS; do
      for weekday in $WEEKDAYS; do
        expected="$(expected_line "$level" "$window" "$event" "$weekday")"
        actual="$(bash "$SUT" "$level" "$window" "$event" "$weekday" 2>/dev/null)"
        rc=$?
        desc="ci-cadence.sh $level $window $event $weekday"
        if [ "$rc" -ne 0 ]; then
          ng "$desc -> resolver exited $rc, expected 0"
        elif [ "$actual" = "$expected" ]; then
          ok "$desc"
        else
          ng "$desc"$'\n'"    expected: $(printf '%s' "$expected" | tr '\n' ' ')"$'\n'"    actual:   $(printf '%s' "$actual" | tr '\n' ' ')"
        fi

        # Invariant: run_deploy_test=true must never appear with
        # run_validate=false (deploy's if: requires validate_result ==
        # 'success', so that combination would silently skip deploy while
        # cadence claims it should run).
        deploy_true="$(printf '%s\n' "$actual" | grep -c '^run_deploy_test=true$' || true)"
        validate_false="$(printf '%s\n' "$actual" | grep -c '^run_validate=false$' || true)"
        if [ "$deploy_true" -eq 1 ] && [ "$validate_false" -eq 1 ]; then
          ng "$desc -> run_deploy_test=true with run_validate=false (deploy would be starved of its precondition)"
        fi

        # Invariant ( checker指摘): when a level thins out this window's
        # validate/deploy/test entirely (run_validate=false AND
        # run_deploy_test=false), static-checks must be thinned out too for
        # nightly-full / weekly-cold-create -- otherwise the fail-open `if:`
        # change on static-checks would leave the security scan
        # (gitleaks/shellcheck/trivy/semgrep) running on a day the
        # window is nominally "off", silently changing the window's shape from
        # "fully skipped" to "static-checks only" without anyone deciding that.
        case "$window" in
          nightly-full | weekly-cold-create)
            deploy_test_false="$(printf '%s\n' "$actual" | grep -c '^run_deploy_test=false$' || true)"
            static_false="$(printf '%s\n' "$actual" | grep -c '^run_static_checks=false$' || true)"
            if [ "$validate_false" -eq 1 ] && [ "$deploy_test_false" -eq 1 ] && [ "$static_false" -eq 0 ]; then
              ng "$desc -> run_validate=false and run_deploy_test=false but run_static_checks is not false (window should be fully skipped, not security-scan-only)"
            fi
            ;;
        esac
      done
    done
  done
done

printf '\n=== unknown level ===\n'
if err="$(bash "$SUT" bogus light-window schedule 1 2>&1 >/dev/null)"; then
  ng "unknown level should exit non-zero, got 0 (stderr: $err)"
else
  rc=$?
  if [ "$rc" -eq 2 ]; then
    ok "unknown level exits 2 (stderr: $err)"
  else
    ng "unknown level should exit 2, got $rc"
  fi
fi

printf '\n=== unknown window ===\n'
if err="$(bash "$SUT" standard bogus-window schedule 1 2>&1 >/dev/null)"; then
  ng "unknown window should exit non-zero, got 0 (stderr: $err)"
else
  rc=$?
  if [ "$rc" -eq 2 ]; then
    ok "unknown window exits 2 (stderr: $err)"
  else
    ng "unknown window should exit 2, got $rc"
  fi
fi

printf '\n=== unknown weekday (0, 8, non-numeric) ===\n'
for bad_weekday in 0 8 mon ''; do
  if err="$(bash "$SUT" standard light-window schedule "$bad_weekday" 2>&1 >/dev/null)"; then
    ng "weekday '$bad_weekday' should exit non-zero, got 0 (stderr: $err)"
  else
    rc=$?
    if [ "$rc" -eq 2 ]; then
      ok "weekday '$bad_weekday' exits 2 (stderr: $err)"
    else
      ng "weekday '$bad_weekday' should exit 2, got $rc"
    fi
  fi
done

printf '\n=== missing args ===\n'
if err="$(bash "$SUT" standard light-window schedule 2>&1 >/dev/null)"; then
  ng "missing weekday arg should exit non-zero, got 0 (stderr: $err)"
else
  rc=$?
  if [ "$rc" -eq 2 ]; then
    ok "missing weekday arg exits 2 (stderr: $err)"
  else
    ng "missing weekday arg should exit 2, got $rc"
  fi
fi

printf '\n%s: %d passed, %d failed\n' "$(basename "$0")" "$pass" "$fail"
[ "$fail" -eq 0 ]
