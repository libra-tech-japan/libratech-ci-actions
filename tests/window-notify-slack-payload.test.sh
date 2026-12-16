#!/usr/bin/env bash
# Offline tests for scripts/ci/notify/window-notify-slack-payload.sh.
#
# Fully offline: the script under test never calls curl/gh/network (see its header comment), so
# this file just feeds env-var fixtures and asserts the emitted JSON / exit code. No network, no
# secrets..
#
# Run: bash tests/window-notify-slack-payload.test.sh   (exit 0 = all pass)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$SCRIPT_DIR/scripts/ci/notify/window-notify-slack-payload.sh"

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

# assert_jq DESC FILTER EXPECTED — runs `jq -r FILTER` against $OUT and compares to EXPECTED.
assert_jq() {
  local desc="$1" filter="$2" expected="$3" actual
  actual="$(printf '%s' "$OUT" | jq -r "$filter" 2>/dev/null)"
  if [ "$actual" = "$expected" ]; then
    ok "$desc"
  else
    bad "$desc [filter: $filter -> got '$actual', want '$expected']"
  fi
}

# assert_jq_grep DESC FILTER NEEDLE — runs `jq -r FILTER` against $OUT and greps for NEEDLE.
assert_jq_grep() {
  local desc="$1" filter="$2" needle="$3"
  local text
  # jq の出力を変数に受けてから照合する（パイプ直結だと grep -q の早期終了で上流が SIGPIPE を受けうる）。
  # jq が失敗したら代入が非ゼロになり bad へ落ちる。
  if text="$(printf '%s' "$OUT" | jq -r "$filter" 2>/dev/null)" && grep -qF "$needle" <<<"$text"; then
    ok "$desc"
  else
    bad "$desc [filter: $filter -> missing: $needle]"
  fi
}

# jq_field FILTER — $OUT へ FILTER を適用し、取り出せた値を $JQ_VALUE に置く。
# jq が失敗した場合・値が空/null の場合は非ゼロで返す（$JQ_VALUE には診断用に
# jq の出力をそのまま入れる）。否定アサーションが「jq が壊れて何も出なかった」を
# 「探している文字列が無かった」と取り違えないために分けている（下記参照）。
JQ_VALUE=""
jq_field() {
  local filter="$1"
  JQ_VALUE="$(printf '%s' "$OUT" | jq -r "$filter" 2>&1)" || return 1
  [ -n "$JQ_VALUE" ] && [ "$JQ_VALUE" != "null" ]
}

# assert_jq_not_grep DESC FILTER NEEDLE — inverse of assert_jq_grep.
#
# 実装が assert_jq_grep と非対称なのは意図的である。旧実装は
# `printf | jq -r "$filter" 2>/dev/null | grep -qF "$needle"` を条件にしていたが、
# **否定アサーションでは jq の失敗が黙って PASS になる**（fail-open）。jq がエラーで
# 終われば出力が空になり grep は一致せず、else 側の ok へ落ちる——`2>/dev/null` が
# 原因表示まで消すため、フィルタを 1 文字壊しただけで「秘密は漏れていない」と
# 報告されうる（実測: `.text|` へ壊すと、実際に needle を含む payload でも ok）。
# 肯定側（assert_jq_grep）は同じ状況で bad へ落ちるため大声で失敗する＝安全側であり、
# そちらは変更していない。
assert_jq_not_grep() {
  local desc="$1" filter="$2" needle="$3"
  if ! jq_field "$filter"; then
    bad "$desc [filter: $filter -> jq で値を取得できない（空/null/エラー）: $JQ_VALUE]"
  elif [[ "$JQ_VALUE" == *"$needle"* ]]; then
    bad "$desc [filter: $filter -> unexpectedly contains: $needle]"
  else
    ok "$desc"
  fi
}

run() {
  # Runs the target with only the given env vars set (clean env otherwise) and captures
  # stdout/exit code into OUT/RC. Never inherits ambient secrets.
  OUT="$(env -i PATH="$PATH" "$@" bash "$TARGET" 2>/tmp/window-notify-slack-payload.test.stderr)"
  RC=$?
}

echo "== Scenario 1 (DoD): last-green resolved — body contains BOTH the last-green SHA and the current SHA =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/1" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert "payload is valid JSON" "printf '%s' \"\$OUT\" | jq -e . >/dev/null"
assert_jq_grep "body contains the last-green short SHA" ".text" "aaaa0a1"
assert_jq_grep "body contains the current short SHA" ".text" "cccc0a1"
assert_jq_grep "body contains a compare URL with both full SHAs" ".text" \
  "compare/aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa...cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc"
assert_jq_grep "headline reflects Full E2E window FAILED" ".text" "Full E2E window FAILED"
assert_jq "isDailySummary is false on failure (stays on the notification channel)" ".isDailySummary" "false"

echo "== Scenario 2 (DoD): last-green NOT resolved — payload still generated, range degrades to n/a =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/2" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped"
assert "exit 0 even without WINDOW_LAST_GREEN_SHA" "[ \"$RC\" -eq 0 ]"
assert "payload is still valid JSON" "printf '%s' \"\$OUT\" | jq -e . >/dev/null"
assert_jq_grep "body has a degraded n/a range line" ".text" "commit range: n/a"
assert_jq_not_grep "body does not fabricate a compare URL" ".text" "compare/"

echo "== Scenario 3 (DoD): success daily summary — no misleading range field =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/3" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq_grep "headline is the daily summary" ".text" "Full E2E window succeeded (daily summary)"
assert_jq_not_grep "no 'commit range' field on the green daily summary" ".text" "commit range"
assert_jq_not_grep "no compare URL on the green daily summary" ".text" "compare/"
assert_jq "isDailySummary is true (suppressed by the action)" ".isDailySummary" "true"

echo "== Scenario 4: burn-in/shuffle detection window (MODE_LIST != full), all-green chain — informational, range still included =="
run MODE_LIST="shuffle" RUN_URL="https://example.invalid/run/4" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="failure"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq_grep "uses the detection-window informational headline (not Full E2E)" ".text" \
  "Flaky detection window (shuffle) completed"
assert_jq_not_grep "detection-window informational result never claims Full E2E window" ".text" "Full E2E window"
assert_jq_grep "still carries the commit range (not the daily-summary case)" ".text" "commit range"
assert_jq "isDailySummary is false for a detection window (stays on the notification channel)" ".isDailySummary" "false"

echo "== Scenario 5: burn-in/shuffle detection window, chain failed before test ran =="
run MODE_LIST="burn-in" RUN_URL="https://example.invalid/run/5" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq_grep "headline reflects chain FAILED before test ran" ".text" \
  "Flaky detection window (burn-in) chain FAILED before test ran"

echo "== Scenario 6: existing fields are preserved (emoji/heading/repo/job results/E2E scope/run URL) =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/6" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success" E2E_SCOPE="clinic,booking"
assert_jq_grep "carries the white_check_mark emoji" ".text" ":white_check_mark:"
assert_jq_grep "carries the repo" ".text" "repo: acme/widgets"
assert_jq_grep "carries each job result" ".text" \
  "preflight: success / changes: success / ci: success / deploy: success / test: success"
assert_jq_grep "carries the E2E scope" ".text" "(scope: clinic,booking)"
assert_jq_grep "carries the run URL as a tappable mrkdwn link" ".text" \
  "run: <https://example.invalid/run/6|詳細を見る>"

echo "== Scenario 9: compare URL is a tappable mrkdwn link, not a bare URL =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/9" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped"
assert_jq_grep "compare URL rendered as a tappable mrkdwn link" ".text" \
  "<https://github.com/acme/widgets/compare/aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa...cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc|差分を見る>"

echo "== Scenario 7 (regression guard): MODE_LIST unset entirely — must NOT hard-fail; needs.changes.outputs.mode_list is empty whenever the 'changes' job itself failed/was skipped, and this always()-run notify job must still fire =="
run RUN_URL="https://example.invalid/run/7r" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="" CHANGES_RESULT="" CI_RESULT="" DEPLOY_RESULT="" TEST_RESULT=""
assert "exit 0 with MODE_LIST entirely unset" "[ \"$RC\" -eq 0 ]"
assert "payload is still valid JSON" "printf '%s' \"\$OUT\" | jq -e . >/dev/null"
assert_jq_grep "falls through to the burn-in/shuffle branch (empty mode_list != 'full')" ".text" \
  "chain FAILED before test ran"

echo "== Scenario 10: deploy=skipped + backend_deploy_needed=false — backend paths not touched, intentional skip must NOT be reported as FAILED =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/10" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" BACKEND_DEPLOY_NEEDED="false"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq_not_grep "headline must NOT claim the window FAILED (intentional skip, not a failure)" ".text" "FAILED"
assert_jq "isDailySummary is true (suppressed, same as an all-green day)" ".isDailySummary" "true"
assert_jq_not_grep "no misleading 'commit range' field (nothing to bisect on an intentional skip)" ".text" "commit range"

echo "== Scenario 11 (regression guard): deploy=skipped but backend_deploy_needed is NOT 'false' — stays FAILED =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/11a" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" BACKEND_DEPLOY_NEEDED=""
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq_grep "empty backend_deploy_needed (fail-closed) still reports FAILED" ".text" "Full E2E window FAILED"
assert_jq "isDailySummary is false" ".isDailySummary" "false"

run MODE_LIST="full" RUN_URL="https://example.invalid/run/11b" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" BACKEND_DEPLOY_NEEDED="true"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq_grep "backend_deploy_needed=true but deploy skipped anyway (real failure) still reports FAILED" ".text" "Full E2E window FAILED"
assert_jq "isDailySummary is false" ".isDailySummary" "false"

echo "== Scenario 12: e2e-tests (frontend-e2e) alone failing must NOT flip the full-window daily =="
echo "==   summary to FAILED — E2E_TESTS_RESULT/CSP_CHECK_RESULT are caller-side context only ( already =="
echo "==   dropped the 'needs: [ci]' rollup dependency from nightly-triage/notify-slack-window-result; this =="
echo "==   script never reads E2E_TESTS_RESULT — pinned here so a future change can't silently wire it in) =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/12" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success" \
  VALIDATE_RESULT="success" STATIC_CHECKS_RESULT="success" \
  E2E_TESTS_RESULT="failure" CSP_CHECK_RESULT="success"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq_grep "headline stays the daily summary despite e2e-tests (frontend-e2e) alone failing" ".text" \
  "Full E2E window succeeded (daily summary)"
assert_jq_not_grep "body does not report FAILED because of the e2e-tests-only failure" ".text" "FAILED"
assert_jq "isDailySummary is true (still suppressed)" ".isDailySummary" "true"

echo "== Scenario 13 ( static guard): .github/workflows/{nightly-full,weekly-cold-create}.yaml wiring =="
echo "==   never reintroduces the rollup 'needs.ci.result' dependency that  removed =="

# wiring_facts_of FILE — python3 + PyYAML（yaml.safe_load）で workflow を構造として読み、判定材料を
# key=value で 1 行ずつ出す（行単位の awk/grep は flow マッピングや 1 行式で誤判定した）。
#   rollup_hits=N      全スカラー値に現れる `needs.ci.result` の件数
#   triage_needs=...   nightly-triage job の needs（文字列・リストのどちらも , 区切り。無ければ行を出さない）
#   ci_result_total=N  任意の階層の `CI_RESULT` キーの件数（block / flow / ブロックスカラーを区別しない）
#   ci_result_ok=N     そのうち値が needs.validate.outputs.validate_result を含む件数
# パース失敗・python3 / PyYAML 不在は exit 非 0（呼び出し側が fail-closed で bad にする）。
wiring_facts_of() {
  python3 - "$1" <<'PY'
import sys
try:
    import yaml
except ImportError:
    print("PyYAML is not available", file=sys.stderr)
    sys.exit(2)

try:
    with open(sys.argv[1]) as f:
        doc = yaml.safe_load(f)
except (OSError, yaml.YAMLError) as e:
    print(f"cannot parse: {e}", file=sys.stderr)
    sys.exit(3)
if not isinstance(doc, dict):
    print("top level is not a mapping", file=sys.stderr)
    sys.exit(3)

rollup = 0
ci_total = 0
ci_ok = 0


def walk(node):
    global rollup, ci_total, ci_ok
    if isinstance(node, dict):
        for k, v in node.items():
            if k == "CI_RESULT":
                ci_total += 1
                if isinstance(v, str) and "needs.validate.outputs.validate_result" in v:
                    ci_ok += 1
            walk(k)
            walk(v)
    elif isinstance(node, list):
        for v in node:
            walk(v)
    elif isinstance(node, str):
        rollup += node.count("needs.ci.result")


walk(doc)
print(f"rollup_hits={rollup}")
jobs = doc.get("jobs")
triage = jobs.get("nightly-triage") if isinstance(jobs, dict) else None
needs = triage.get("needs") if isinstance(triage, dict) else None
if isinstance(needs, str):
    needs = [needs]
if isinstance(needs, list) and needs:
    print("triage_needs=" + ",".join(str(n) for n in needs))
print(f"ci_result_total={ci_total}")
print(f"ci_result_ok={ci_ok}")
PY
}

# assert_no_rollup_wiring FILE — three fail-closed checks against one full/cold-create window workflow file:
#   (a) zero occurrences of the old rollup reference `needs.ci.result`
#   (b) the `nightly-triage` job's `needs` does not list `frontend-e2e` (an e2e-tests-only failure
#       must not trip the triage annotation/issue path either — same  intent as Scenario 12)
#   (c) every `CI_RESULT` env value is still derived from `needs.validate.outputs.validate_result`
#       (the  replacement), not some other job's rollup
# A missing / unparsable file fails closed (sub-checks report bad) rather than being silently skipped.
assert_no_rollup_wiring() {
  local file="$1"
  local rel="${file#"$SCRIPT_DIR"/}"

  if [ ! -f "$file" ]; then
    bad "$rel exists"
    bad "$rel: nightly-triage needs: excludes frontend-e2e (file missing)"
    bad "$rel: every CI_RESULT: expression uses needs.validate.outputs.validate_result (file missing)"
    return
  fi
  ok "$rel exists"

  local facts
  if ! facts="$(wiring_facts_of "$file")"; then
    bad "$rel: parsed as YAML by python3 + PyYAML (fail-closed)"
    return
  fi
  local rollup_hits triage_needs ci_result_total ci_result_ok
  rollup_hits="$(sed -n 's/^rollup_hits=//p' <<<"$facts")"
  triage_needs="$(sed -n 's/^triage_needs=//p' <<<"$facts")"
  ci_result_total="$(sed -n 's/^ci_result_total=//p' <<<"$facts")"
  ci_result_ok="$(sed -n 's/^ci_result_ok=//p' <<<"$facts")"

  assert "$rel: no rollup 'needs.ci.result' references ( removed the ci-summary/rollup job)" \
    "[ \"$rollup_hits\" -eq 0 ]"
  assert "$rel: nightly-triage job's needs is present" "[ -n \"$triage_needs\" ]"
  assert "$rel: nightly-triage needs excludes frontend-e2e (e2e-tests-only failure must not trip triage)" \
    "! grep -qxF 'frontend-e2e' <<<\"\$(tr ',' '\\n' <<<\"$triage_needs\")\""
  assert "$rel: every CI_RESULT: expression derives from needs.validate.outputs.validate_result (found ${ci_result_total})" \
    "[ \"$ci_result_total\" -gt 0 ] && [ \"$ci_result_ok\" -eq \"$ci_result_total\" ]"
}

# 構造照合の自己テスト。block / flow マッピング（#2773 の 1 行 flow 形を含む）で同じ判定になり、
# needs が文字列・リストのどちらでも、ブロックスカラーの CI_RESULT も読めることを確かめる。
wiring_fx_dir="$(mktemp -d)"
# shellcheck disable=SC2016 # GitHub Actions の式をリテラルとして書き込む
printf '%s\n' 'on: workflow_dispatch' 'jobs:' '  nightly-triage:' '    needs:' '      - validate' '      - deploy' \
  '    runs-on: x' '    steps:' '      - env:' '          CI_RESULT: ${{ needs.validate.outputs.validate_result }}' \
  '        run: echo' '      - env:' '          CI_RESULT: >-' \
  "            \${{ needs.validate.outputs.validate_result == 'success' && 'success' || 'failure' }}" \
  '        run: echo' >"$wiring_fx_dir/good-block.yaml"
# shellcheck disable=SC2016 # GitHub Actions の式をリテラルとして書き込む
printf '%s\n' 'on: workflow_dispatch' 'jobs:' '  nightly-triage:' '    needs: [validate, deploy]' '    runs-on: x' '    steps:' \
  "      - { env: { CI_RESULT: '\${{ needs.validate.outputs.validate_result }}', DEPLOY_RESULT: x }, run: echo }" \
  '      - uses: ./x' "        with: { checks: 'without-vuln-scan' }" \
  '        env: { CI_RESULT: "${{ needs.validate.outputs.validate_result }}" }' >"$wiring_fx_dir/good-flow.yaml"
# shellcheck disable=SC2016 # GitHub Actions の式をリテラルとして書き込む
printf '%s\n' 'on: workflow_dispatch' 'jobs:' '  nightly-triage:' '    needs: validate' '    runs-on: x' '    steps:' \
  '      - env: { CI_RESULT: "${{ needs.validate.outputs.validate_result }}" }' '        run: echo' >"$wiring_fx_dir/good-needs-string.yaml"
# shellcheck disable=SC2016 # GitHub Actions の式をリテラルとして書き込む
printf '%s\n' 'on: workflow_dispatch' 'jobs:' '  nightly-triage:' '    needs:' '      - validate' '      - frontend-e2e' '    runs-on: x' '    steps:' \
  '      - env: { CI_RESULT: "${{ needs.validate.outputs.validate_result }}" }' '        run: echo' >"$wiring_fx_dir/bad-needs-list.yaml"
# shellcheck disable=SC2016 # GitHub Actions の式をリテラルとして書き込む
printf '%s\n' 'on: workflow_dispatch' 'jobs:' '  nightly-triage:' '    needs: [validate]' '    runs-on: x' '    steps:' \
  "      - { env: { CI_RESULT: '\${{ needs.validate.outputs.validate_result }}' }, run: echo }" \
  "      - { env: { CI_RESULT: '\${{ needs.other.result }}' }, run: echo }" >"$wiring_fx_dir/bad-flow-ci.yaml"
# shellcheck disable=SC2016 # GitHub Actions の式をリテラルとして書き込む
printf '%s\n' 'on: workflow_dispatch' 'jobs:' '  nightly-triage:' '    needs: [validate]' "    if: \${{ needs.ci.result == 'failure' }}" '    runs-on: x' '    steps:' \
  '      - env: { CI_RESULT: "${{ needs.validate.outputs.validate_result }}" }' '        run: echo' >"$wiring_fx_dir/bad-rollup.yaml"
printf '%s\n' 'on: workflow_dispatch' 'jobs:' '  nightly-triage: { needs: [validate' >"$wiring_fx_dir/bad-unparsable.yaml"

# expect_wiring_ok / expect_wiring_bad FILE — assert_no_rollup_wiring をサブシェルで走らせ、✗ の有無で判定する
expect_wiring_ok() {
  local out
  out="$(assert_no_rollup_wiring "$1")"
  if grep -q '✗' <<<"$out"; then bad "self-test: $(basename "$1") passes the wiring checks"$'\n'"$out"; else ok "self-test: $(basename "$1") passes the wiring checks"; fi
}
expect_wiring_bad() {
  local out
  out="$(assert_no_rollup_wiring "$1")"
  if grep -q '✗' <<<"$out"; then ok "self-test: $(basename "$1") is rejected by the wiring checks"; else bad "self-test: $(basename "$1") is rejected by the wiring checks"; fi
}
expect_wiring_ok "$wiring_fx_dir/good-block.yaml"
expect_wiring_ok "$wiring_fx_dir/good-flow.yaml"
expect_wiring_ok "$wiring_fx_dir/good-needs-string.yaml"
expect_wiring_bad "$wiring_fx_dir/bad-needs-list.yaml"
expect_wiring_bad "$wiring_fx_dir/bad-flow-ci.yaml"
expect_wiring_bad "$wiring_fx_dir/bad-rollup.yaml"
expect_wiring_bad "$wiring_fx_dir/bad-unparsable.yaml"
rm -rf "$wiring_fx_dir"

# 呼び出し側のワークフローの配線は呼び出し側のリポジトリで検査する（ここでは検査器の自己テストだけを流す）。

echo "== Scenario 14: CADENCE_SKIPPED=true, CI/DEPLOY/TEST failure-shaped — reported as a daily-summary skip, not a failure =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/14" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" CADENCE_SKIPPED="true"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq "isDailySummary is true (cadence-skipped day is suppressed)" ".isDailySummary" "true"
assert_jq_grep "headline reflects the cadence skip, not a failure" ".text" \
  "Full E2E window skipped — not scheduled at the current CI cadence level (daily summary)"
assert_jq_not_grep "body does not claim FAILED" ".text" "FAILED"
assert_jq_not_grep "no misleading 'commit range' field (nothing to bisect on a cadence skip)" ".text" "commit range"

echo "== Scenario 15 ( regression guard): same failure-shaped inputs but CADENCE_SKIPPED unset — stays a reported failure =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/15" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq "isDailySummary is false when CADENCE_SKIPPED is unset (fail-closed)" ".isDailySummary" "false"
assert_jq_grep "headline still reports FAILED" ".text" "Full E2E window FAILED"

echo "== Scenario 16 ( regression guard): CADENCE_SKIPPED set to a non-'true' value — stays a reported failure (fail-closed) =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/16" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" CADENCE_SKIPPED="yes"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq "isDailySummary is false when CADENCE_SKIPPED is not exactly 'true' (fail-closed)" ".isDailySummary" "false"
assert_jq_grep "headline still reports FAILED" ".text" "Full E2E window FAILED"

echo "== Scenario 17 ( regression guard): PREFLIGHT_RESULT=failure + CADENCE_SKIPPED=true — cadence skip branch requires preflight=success, must stay FAILED =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/17" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="failure" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" CADENCE_SKIPPED="true"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq "isDailySummary is false when preflight failed even if CADENCE_SKIPPED=true" ".isDailySummary" "false"
assert_jq_grep "headline still reports FAILED" ".text" "Full E2E window FAILED"

echo "== Scenario 18 ( regression guard): CHANGES_RESULT=failure + CADENCE_SKIPPED=true — cadence skip branch requires changes=success, must stay FAILED =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/18" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="failure" CI_RESULT="failure" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" CADENCE_SKIPPED="true"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq "isDailySummary is false when changes failed even if CADENCE_SKIPPED=true" ".isDailySummary" "false"
assert_jq_grep "headline still reports FAILED" ".text" "Full E2E window FAILED"

REPRO_CMD='CI=1 TZ=UTC pnpm --filter @acme/webapi exec vitest --run --sequence.shuffle --sequence.seed=1727300000'
SHUFFLE_FILES=$'src/a/a.test.ts\nsrc/b/b.test.ts'

echo "== Scenario 19: all-green window + webapi unit shuffle failure — sent, carries seed/files/repro =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/19" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success" \
  WEBAPI_SHUFFLE_RESULT="failure" WEBAPI_SHUFFLE_SEED="1727300000" \
  WEBAPI_SHUFFLE_FAILED_FILES="$SHUFFLE_FILES" WEBAPI_SHUFFLE_REPRO="$REPRO_CMD"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq "isDailySummary is false so the action does not suppress it" ".isDailySummary" "false"
assert_jq_not_grep "headline is not the green daily summary" ".text" "succeeded (daily summary)"
assert_jq_grep "body carries the seed" ".text" "seed=1727300000"
assert_jq_grep "body carries the first failed file" ".text" "src/a/a.test.ts"
assert_jq_grep "body carries the second failed file" ".text" "src/b/b.test.ts"
assert_jq_grep "body carries the one-line repro command" ".text" "$REPRO_CMD"

echo "== Scenario 20: cadence-skip day + shuffle failure — not suppressed =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/20" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" CADENCE_SKIPPED="true" \
  WEBAPI_SHUFFLE_RESULT="failure" WEBAPI_SHUFFLE_SEED="42" \
  WEBAPI_SHUFFLE_FAILED_FILES="src/a/a.test.ts" WEBAPI_SHUFFLE_REPRO="$REPRO_CMD"
assert_jq "isDailySummary is false on cadence-skip day with shuffle failure" ".isDailySummary" "false"
assert_jq_grep "body carries the seed" ".text" "seed=42"

echo "== Scenario 21: backend-deploy intentional skip + shuffle failure — not suppressed =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/21" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" BACKEND_DEPLOY_NEEDED="false" \
  WEBAPI_SHUFFLE_RESULT="failure" WEBAPI_SHUFFLE_SEED="43" \
  WEBAPI_SHUFFLE_FAILED_FILES="src/a/a.test.ts" WEBAPI_SHUFFLE_REPRO="$REPRO_CMD"
assert_jq "isDailySummary is false on backend-skip day with shuffle failure" ".isDailySummary" "false"
assert_jq_grep "body carries the seed" ".text" "seed=43"

echo "== Scenario 22: window FAILED + shuffle failure — both reported =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/22" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" \
  WEBAPI_SHUFFLE_RESULT="failure" WEBAPI_SHUFFLE_SEED="44" \
  WEBAPI_SHUFFLE_FAILED_FILES="src/a/a.test.ts" WEBAPI_SHUFFLE_REPRO="$REPRO_CMD"
assert_jq_grep "headline still reports Full E2E window FAILED" ".text" "Full E2E window FAILED"
assert_jq_grep "body carries the seed" ".text" "seed=44"
assert_jq_grep "body carries the repro command" ".text" "$REPRO_CMD"

echo "== Scenario 23: shuffle success / skipped / unset — no shuffle line, daily summary unchanged =="
for sr in success skipped ""; do
  run MODE_LIST="full" RUN_URL="https://example.invalid/run/23" WINDOW_REPO="acme/widgets" \
    WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
    PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
    DEPLOY_RESULT="success" TEST_RESULT="success" \
    WEBAPI_SHUFFLE_RESULT="$sr" WEBAPI_SHUFFLE_SEED="999" \
    WEBAPI_SHUFFLE_FAILED_FILES="src/a/a.test.ts" WEBAPI_SHUFFLE_REPRO="$REPRO_CMD"
  assert_jq "isDailySummary stays true (shuffle='$sr')" ".isDailySummary" "true"
  assert_jq_not_grep "no seed in body (shuffle='$sr')" ".text" "seed=999"
  assert_jq_not_grep "no repro command in body (shuffle='$sr')" ".text" "sequence.seed"
done

echo "== Scenario 24: more than 5 failed files — truncated with remainder count =="
MANY=$'f1.test.ts\nf2.test.ts\nf3.test.ts\nf4.test.ts\nf5.test.ts\nf6.test.ts\nf7.test.ts'
run MODE_LIST="full" RUN_URL="https://example.invalid/run/24" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success" \
  WEBAPI_SHUFFLE_RESULT="failure" WEBAPI_SHUFFLE_SEED="45" \
  WEBAPI_SHUFFLE_FAILED_FILES="$MANY" WEBAPI_SHUFFLE_REPRO="$REPRO_CMD"
assert_jq_grep "shows the 5th file" ".text" "f5.test.ts"
assert_jq_not_grep "does not list the 6th file" ".text" "f6.test.ts"
assert_jq_grep "states the remainder count" ".text" "他 2 件"
assert_jq_grep "states the total count" ".text" "7 件"

echo "== Scenario 25: shuffle failure carries a dispatch link to re-run with the seed =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/25" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" WINDOW_SERVER_URL="https://github.example" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success" \
  WEBAPI_SHUFFLE_RESULT="failure" WEBAPI_SHUFFLE_SEED="46" \
  WEBAPI_SHUFFLE_FAILED_FILES="src/a/a.test.ts" WEBAPI_SHUFFLE_REPRO="$REPRO_CMD"
assert_jq_grep "dispatch link to _webapi-unit-shuffle.yaml" ".text" "<https://github.example/acme/widgets/actions/workflows/_webapi-unit-shuffle.yaml|seed=46 で再実行>"

echo "== Scenario 26: shuffle cancelled (timeout/cancel) — sent, not suppressed =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/26" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success" \
  WEBAPI_SHUFFLE_RESULT="cancelled" WEBAPI_SHUFFLE_SEED="47"
assert_jq "isDailySummary is false when shuffle was cancelled" ".isDailySummary" "false"
assert_jq_grep "body states the shuffle result" ".text" "cancelled"
assert_jq_grep "body carries the seed" ".text" "seed=47"

echo "== Scenario 22: deploy failed — body states backend E2E did NOT run (not an E2E red) =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/22" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="failure" TEST_RESULT="skipped"
assert_jq "isDailySummary is false" ".isDailySummary" "false"
assert_jq_grep "body says backend E2E 未実行 with the deploy result as the reason" ".text" "backend E2E 未実行（deploy=failure / test=skipped）"

echo "== Scenario 23: E2E ran and failed — no 未実行 line =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/23" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="failure"
assert_jq_not_grep "no 未実行 line when E2E actually ran" ".text" "backend E2E 未実行"

echo "== Scenario 24: shuffle failure is labelled as observation-mode step outcome =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/24" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success" WEBAPI_SHUFFLE_RESULT="failure" WEBAPI_SHUFFLE_JOB_RESULT="success"
assert_jq_grep "body says the observation-mode step outcome is failure even though the job is green" ".text" "観測モードの step outcome=failure"

echo "== Scenario 25 ( S1/Q2): intentional backend-deploy skip + shuffle failure — no 未実行 / 上流の失敗 line =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/25" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" BACKEND_DEPLOY_NEEDED="false" \
  WEBAPI_SHUFFLE_RESULT="failure" WEBAPI_SHUFFLE_JOB_RESULT="success"
assert_jq_not_grep "no 未実行 line on an intentional skip day" ".text" "backend E2E 未実行"
assert_jq_not_grep "no instruction to fix an upstream failure that does not exist" ".text" "上流の失敗"

echo "== Scenario 26: cadence-skip day + shuffle failure — no 未実行 line =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/26" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="skipped" CADENCE_SKIPPED="true" \
  DEPLOY_RESULT="skipped" TEST_RESULT="skipped" \
  WEBAPI_SHUFFLE_RESULT="failure" WEBAPI_SHUFFLE_JOB_RESULT="success"
assert_jq_not_grep "no 未実行 line on a cadence-skip day" ".text" "backend E2E 未実行"

echo "== Scenario 27: test cancelled — says 中断, not 未実行 =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/27" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="cancelled"
assert_jq_grep "cancelled is reported as 中断" ".text" "backend E2E 中断（deploy=success / test=cancelled）"
assert_jq_not_grep "cancelled is not reported as 未実行" ".text" "backend E2E 未実行"

echo "== Scenario 28: shuffle job itself failed — not labelled as observation-mode / green job =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/28" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success" \
  WEBAPI_SHUFFLE_RESULT="failure" WEBAPI_SHUFFLE_JOB_RESULT="failure"
assert_jq_not_grep "does not claim the job is green" ".text" "conclusion は緑のまま"
assert_jq_grep "says the job itself failed" ".text" "webapi 単体シャッフル job failure"

echo "== Scenario 29: lint-checks failure — body carries the runner-image recovery hint =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/29" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="success" TEST_RESULT="success" LINT_CHECKS_RESULT="failure"
assert_jq_grep "hint names the image-drift case" ".text" "イメージ版ズレの場合"
assert_jq_grep "hint links the runner-image.yaml dispatch page" ".text" "acme/widgets/actions/workflows/runner-image.yaml"

echo "== Scenario 30: lint-checks success — no recovery hint =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/30" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="failure" \
  DEPLOY_RESULT="success" TEST_RESULT="success" LINT_CHECKS_RESULT="success"
assert_jq_not_grep "no image-drift hint when lint-checks passed" ".text" "イメージ版ズレの場合"

LIGHT_BASE=(MODE_LIST="light" RUN_URL="https://example.invalid/run/40" WINDOW_REPO="acme/widgets"
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" WINDOW_LAST_GREEN_SHA="aaaa0a1b2c3d4e5f6a7b8c9d0e1f2a3b4caaaa")

echo "== Scenario 40: light window — both static checks success → daily summary (not sent) =="
run "${LIGHT_BASE[@]}" SECURITY_CHECKS_RESULT="success" LINT_CHECKS_RESULT="success"
assert_jq "isDailySummary is true" ".isDailySummary" "true"

echo "== Scenario 41: light window — security-checks failure → FAILED with breakdown and rerun link =="
run "${LIGHT_BASE[@]}" SECURITY_CHECKS_RESULT="failure" LINT_CHECKS_RESULT="success"
assert_jq "isDailySummary is false" ".isDailySummary" "false"
assert_jq_grep "headline names the light static-analysis window" ".text" "Light window (static analysis) FAILED"
assert_jq_grep "security-checks line carries its result" ".text" "security-checks: failure"
assert_jq_grep "lint-checks line is separate" ".text" "lint-checks (shellcheck,shell-test-suite,runtime-version-drift): success"
assert_jq_grep "rerun link points at light-window.yaml" ".text" "https://github.com/acme/widgets/actions/workflows/light-window.yaml"
assert_jq_grep "run link is mrkdwn" ".text" "<https://example.invalid/run/40|"
assert_jq_grep "commit range line present" ".text" "commit range (bisect from last green): aaaa0a1...cccc0a1"
assert_jq_not_grep "no full-window headline" ".text" "Full E2E window"
assert_jq_not_grep "no deploy/test chain line" ".text" "deploy:"

echo "== Scenario 42: light window — lint-checks failure → FAILED =="
run "${LIGHT_BASE[@]}" SECURITY_CHECKS_RESULT="success" LINT_CHECKS_RESULT="failure"
assert_jq "isDailySummary is false" ".isDailySummary" "false"
assert_jq_grep "headline is light FAILED" ".text" "Light window (static analysis) FAILED"

echo "== Scenario 43: light window — cadence skip → daily summary =="
run "${LIGHT_BASE[@]}" CADENCE_SKIPPED="true" SECURITY_CHECKS_RESULT="skipped" LINT_CHECKS_RESULT="skipped"
assert_jq "isDailySummary is true" ".isDailySummary" "true"

echo "== Scenario 44: light window — security-checks skipped without cadence skip → FAILED (fail-closed) =="
run "${LIGHT_BASE[@]}" SECURITY_CHECKS_RESULT="skipped" LINT_CHECKS_RESULT="success"
assert_jq "isDailySummary is false" ".isDailySummary" "false"
assert_jq_grep "headline is light FAILED" ".text" "Light window (static analysis) FAILED"

echo "== Scenario 45: light window — results empty → FAILED (fail-closed) =="
run "${LIGHT_BASE[@]}"
assert_jq "isDailySummary is false" ".isDailySummary" "false"

echo "== Scenario 46: light window — lint-checks cancelled (e.g. timeout) → FAILED (fail-closed) =="
run "${LIGHT_BASE[@]}" SECURITY_CHECKS_RESULT="success" LINT_CHECKS_RESULT="cancelled"
assert_jq "isDailySummary is false" ".isDailySummary" "false"
assert_jq_grep "headline is light FAILED" ".text" "Light window (static analysis) FAILED"

echo "== Scenario D1: flaky detection window, chain all-green AND test=success — isDetectionSuccess=true =="
run MODE_LIST="shuffle" RUN_URL="https://example.invalid/run/d1" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success"
assert "exit 0" "[ \"$RC\" -eq 0 ]"
assert_jq "isDetectionSuccess is true" ".isDetectionSuccess" "true"
assert_jq "isDailySummary stays false (never silently dropped when no digest webhook)" ".isDailySummary" "false"
assert_jq_grep "headline is the detection-window informational one" ".text" "Flaky detection window (shuffle) completed — test result: success"

echo "== Scenario D2: flaky detection window, test failure/cancelled/skipped/empty — isDetectionSuccess=false =="
for tr in failure cancelled skipped ""; do
  run MODE_LIST="burn-in" RUN_URL="https://example.invalid/run/d2" WINDOW_REPO="acme/widgets" \
    WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
    PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
    DEPLOY_RESULT="success" TEST_RESULT="$tr"
  assert_jq "isDetectionSuccess is false (test='$tr')" ".isDetectionSuccess" "false"
done

echo "== Scenario D3: flaky detection window, chain failed (ci cancelled) even with test=success — false =="
run MODE_LIST="burn-in" RUN_URL="https://example.invalid/run/d3" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="cancelled" \
  DEPLOY_RESULT="success" TEST_RESULT="success"
assert_jq "isDetectionSuccess is false when the chain was cancelled" ".isDetectionSuccess" "false"

echo "== Scenario D4: flaky detection window all-green but webapi shuffle failed — false =="
run MODE_LIST="shuffle" RUN_URL="https://example.invalid/run/d4" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success" WEBAPI_SHUFFLE_RESULT="failure"
assert_jq "isDetectionSuccess is false when the webapi shuffle failed" ".isDetectionSuccess" "false"

echo "== Scenario D5: full window all-green — isDetectionSuccess stays false (handled by isDailySummary) =="
run MODE_LIST="full" RUN_URL="https://example.invalid/run/d5" WINDOW_REPO="acme/widgets" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  PREFLIGHT_RESULT="success" CHANGES_RESULT="success" CI_RESULT="success" \
  DEPLOY_RESULT="success" TEST_RESULT="success"
assert_jq "isDailySummary is true" ".isDailySummary" "true"
assert_jq "isDetectionSuccess is false" ".isDetectionSuccess" "false"

echo "== Scenario 8: missing required env (WINDOW_REPO) — usage error, no payload =="
set +e
env -i PATH="$PATH" MODE_LIST="full" RUN_URL="https://example.invalid/run/7" \
  WINDOW_COMMIT_SHA="cccc0a1b2c3d4e5f6a7b8c9d0e1f2a3b4ccccc" \
  bash "$TARGET" >/tmp/window-notify-slack-payload.test.stdout 2>/tmp/window-notify-slack-payload.test.stderr
RC=$?
set -e
assert "exit non-zero when WINDOW_REPO is missing" "[ \"$RC\" -ne 0 ]"
assert "no stdout payload on usage error" "[ ! -s /tmp/window-notify-slack-payload.test.stdout ]"

echo
echo "== result: ${PASS} passed, ${FAIL} failed =="
rm -f /tmp/window-notify-slack-payload.test.stderr /tmp/window-notify-slack-payload.test.stdout
[ "$FAIL" -eq 0 ]
