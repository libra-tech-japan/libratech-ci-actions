# shellcheck shell=bash
# scripts/ci/lib/event-name.sh — single place to read the triggering GitHub
# Actions event name.
#
# WHY: `GITHUB_EVENT_NAME` is already a default environment variable the
# Actions runner sets on every step -- including composite-action steps --
# with no `env:`/`with:` plumbing required. Previously, 13 workflow
# files re-derived the same value from the `github.event_name` expression
# context and threaded it through `env:` values or composite-action `with:`
# inputs by hand. This file replaces all of that: every consumer (scripts
# under scripts/ci/, composite actions, and the couple of inline workflow
# steps for which a composite action isn't warranted) sources this file and
# calls `ci_event_name` instead of re-deriving the value its own way.
#
# Precedence: EVENT_NAME and GH_EVENT_NAME are the two override names
# scripts/workflows in this repo already used before this change (e.g.
# scripts/ci/decide/scheduled-deploy-targets.sh's caller, and the
# deploy-*/demo-smoke "Determine environment" steps). They are honored ahead
# of GITHUB_EVENT_NAME so a caller mid-migration (or a test) that still sets
# one of them keeps working unchanged. If none of the three are set, this
# prints an empty string -- the same as an unset github.event_name -- and
# leaves the fail-open/fail-closed choice for that case to the caller, as
# before.
#
# Usage: source scripts/ci/lib/event-name.sh; EVENT_NAME="$(ci_event_name)"
#
# Not `set -e`/`set -u` here: this file is sourced into callers that already
# set their own shell options (see scripts/lib/slack-mrkdwn.sh for the same
# rationale), and a library file changing the caller's options is a surprise
# callers shouldn't have to guard against.

# ci_event_name -- prints the resolved triggering event name (may be empty).
ci_event_name() {
  printf '%s' "${EVENT_NAME:-${GH_EVENT_NAME:-${GITHUB_EVENT_NAME:-}}}"
}
