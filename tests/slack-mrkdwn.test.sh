#!/usr/bin/env bash
# Offline tests for scripts/lib/slack-mrkdwn.sh.
#
# Pure formatting helper -- no network, no external commands.
#
# Run: bash tests/slack-mrkdwn.test.sh   (exit 0 = all pass)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/slack-mrkdwn.sh
source "$SCRIPT_DIR/scripts/lib/slack-mrkdwn.sh"

PASS=0 FAIL=0
ok() {
  PASS=$((PASS + 1))
  printf '  ✓ %s\n' "$1"
}
bad() {
  FAIL=$((FAIL + 1))
  printf '  ✗ %s\n' "$1"
}

assert_eq() {
  local desc="$1" actual="$2" expected="$3"
  if [ "$actual" = "$expected" ]; then
    ok "$desc"
  else
    bad "$desc [got: '$actual', want: '$expected']"
  fi
}

echo "== Scenario 1: plain url/label -> mrkdwn link with no escaping needed =="
out="$(mrkdwn_link 'https://example.invalid/run/1' '詳細を見る')"
assert_eq "renders <url|label>" "$out" '<https://example.invalid/run/1|詳細を見る>'

echo "== Scenario 2: label containing mrkdwn-reserved characters is escaped =="
out="$(mrkdwn_link 'https://example.invalid' 'A & B <C> test')"
assert_eq "escapes &, <, > in the label only" "$out" '<https://example.invalid|A &amp; B &lt;C&gt; test>'

echo "== Scenario 3: url is left untouched (Slack does not require escaping inside the URL) =="
out="$(mrkdwn_link 'https://example.invalid/a&b' 'label')"
assert_eq "url segment is not escaped" "$out" '<https://example.invalid/a&b|label>'

echo
echo "== result: ${PASS} passed, ${FAIL} failed =="
[ "$FAIL" -eq 0 ]
