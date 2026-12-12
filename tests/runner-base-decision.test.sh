#!/usr/bin/env bash
# cspell:ignore aaaabbbb aaaabbbbcccc
# Offline tests for scripts/ci-runner/runner-base-decision.sh.
#
# EC2 ランナーのベース追従の判定（「ベースイメージを
# 標準イメージの最新へ追従させる」の「倒す向き」）を純関数として固定する。AWS もネットワークも
# 使わない。
#
# Run: bash tests/runner-base-decision.test.sh   (exit 0 = all pass)

set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="$ROOT_DIR/scripts/ci-runner/runner-base-decision.sh"

PASS=0 FAIL=0
ok() {
  PASS=$((PASS + 1))
  printf '  ✓ %s\n' "$1"
}
bad() {
  FAIL=$((FAIL + 1))
  printf '  ✗ %s\n' "$1"
}

D_NEW="sha256:$(printf '1%.0s' $(seq 64))"
D_OLD="sha256:$(printf '2%.0s' $(seq 64))"

# expect <name> <expected stdout> <mode> [VAR=value ...]
expect() {
  local name="$1" want="$2" mode="$3"
  shift 3
  local got rc=0
  got="$(env -i PATH="$PATH" "$@" bash "$TARGET" "$mode" 2>/dev/null)" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$got" = "$want" ]; then
    ok "$name"
  else
    bad "$name (want='${want}' got='${got}' rc=${rc})"
  fi
}

echo "candidate（新イメージのラベルと保留の照合。全経路）"
expect "新イメージのベースが保留中なら止める" held candidate \
  NEW_BASE_DIGEST="$D_NEW" HELD_STATUS=ok HELD_DIGEST="$D_NEW"
expect "保留が無ければ切り替える" allowed candidate \
  NEW_BASE_DIGEST="$D_NEW" HELD_STATUS=absent
expect "保留が別の digest なら切り替える" allowed candidate \
  NEW_BASE_DIGEST="$D_NEW" HELD_STATUS=ok HELD_DIGEST="$D_OLD"
expect "保留の読み取りに失敗したら止める" held-unknown candidate \
  NEW_BASE_DIGEST="$D_NEW" HELD_STATUS=error
expect "ラベルが空の新イメージは保留と照合できないので止める（held-unknown）" held-unknown candidate \
  NEW_BASE_DIGEST="" HELD_STATUS=ok HELD_DIGEST="$D_NEW"
expect "保留が無くてもラベルが空なら止める" held-unknown candidate \
  NEW_BASE_DIGEST="" HELD_STATUS=absent

echo "applied（適用中イメージのベースが保留中か。保留中なら直前の protected-* へ戻す）"
expect "適用中のベースが保留中なら held" held applied \
  APPLIED_BASE_DIGEST="$D_NEW" HELD_STATUS=ok HELD_DIGEST="$D_NEW"
expect "保留が別の digest なら clear" clear applied \
  APPLIED_BASE_DIGEST="$D_NEW" HELD_STATUS=ok HELD_DIGEST="$D_OLD"
expect "保留が無ければ clear" clear applied \
  APPLIED_BASE_DIGEST="$D_NEW" HELD_STATUS=absent
expect "ラベルの無い適用中イメージは戻さない（clear）" clear applied \
  APPLIED_BASE_DIGEST="" HELD_STATUS=ok HELD_DIGEST="$D_NEW"
expect "保留を読めなければ戻さない（clear。誤って戻さない側に倒す）" clear applied \
  APPLIED_BASE_DIGEST="$D_NEW" HELD_STATUS=error
expect "自前タグなのに適用中のラベルを読めなければ unknown（何も deploy しない）" unknown applied \
  APPLIED_LABEL_STATUS=error APPLIED_BASE_DIGEST="" HELD_STATUS=ok HELD_DIGEST="$D_NEW"
expect "ラベルを読めず保留も無くても unknown" unknown applied \
  APPLIED_LABEL_STATUS=error APPLIED_BASE_DIGEST="" HELD_STATUS=absent

LG="$(printf '%012d' 7).dkr.ecr.ap-northeast-1.amazonaws.com/repo:protected-good"
echo "rollback-target（戻し先は verify 済みの last-good だけ）"
expect "last-good へ戻す" "$LG" rollback-target \
  LAST_GOOD_STATUS=ok LAST_GOOD_IMAGE="$LG" LAST_GOOD_BASE_DIGEST="$D_OLD" HELD_DIGEST="$D_NEW"
expect "last-good が無ければ none" none rollback-target \
  LAST_GOOD_STATUS=absent HELD_DIGEST="$D_NEW"
expect "last-good を読めなければ none" none rollback-target \
  LAST_GOOD_STATUS=error HELD_DIGEST="$D_NEW"
expect "last-good 自身が保留中の digest なら none" none rollback-target \
  LAST_GOOD_STATUS=ok LAST_GOOD_IMAGE="$LG" LAST_GOOD_BASE_DIGEST="$D_NEW" HELD_DIGEST="$D_NEW"
expect "last-good のラベルが空なら none" none rollback-target \
  LAST_GOOD_STATUS=ok LAST_GOOD_IMAGE="$LG" LAST_GOOD_BASE_DIGEST="" HELD_DIGEST="$D_NEW"

echo "push-verify-failure（push 経路の verify 失敗で hold するか。ベースが last-good と違うときだけ。 案 A）"
expect "ベースが last-good と違えば hold" hold push-verify-failure \
  NEW_BASE_DIGEST="$D_NEW" LAST_GOOD_BASE_DIGEST="$D_OLD"
expect "ベースが last-good と同じなら manual（原因でないベースを保留しない）" manual push-verify-failure \
  NEW_BASE_DIGEST="$D_OLD" LAST_GOOD_BASE_DIGEST="$D_OLD"
expect "NEW_BASE_DIGEST が空なら manual" manual push-verify-failure \
  NEW_BASE_DIGEST="" LAST_GOOD_BASE_DIGEST="$D_OLD"
expect "LAST_GOOD_BASE_DIGEST が空（last-good が無い・読めない）なら manual" manual push-verify-failure \
  NEW_BASE_DIGEST="$D_NEW" LAST_GOOD_BASE_DIGEST=""

echo "pick-candidate（経路は起動元が EC2_PATH で渡す。ECR のタグの有無からは推定しない）"
expect "定時経路は最も新しい定時タグを選ぶ" aaaabbbbcccc-base22222222 pick-candidate \
  EC2_PATH=scheduled SHA12=aaaabbbbcccc TAGS=$'protected-x\naaaabbbbcccc-base22222222\naaaabbbbcccc-base11111111\naaaabbbbcccc'
expect "EC2_PATH 未指定なら定時タグがあっても push 経路の <SHA12>" aaaabbbbcccc pick-candidate \
  SHA12=aaaabbbbcccc TAGS=$'aaaabbbbcccc-base22222222\naaaabbbbcccc'
expect "EC2_PATH=push なら <SHA12>" aaaabbbbcccc pick-candidate \
  EC2_PATH=push SHA12=aaaabbbbcccc TAGS=$'aaaabbbbcccc-base22222222'
rc=0
env -i PATH="$PATH" EC2_PATH=scheduled SHA12=aaaabbbbcccc TAGS=$'aaaabbbbcccc\naaaabbbbcccc-baseXYZ' \
  bash "$TARGET" pick-candidate >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then ok "定時経路で定時タグが無ければ失敗する"; else bad "定時経路で定時タグが無ければ失敗する"; fi
rc=0
env -i PATH="$PATH" EC2_PATH=bogus SHA12=aaaabbbbcccc bash "$TARGET" pick-candidate >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then ok "未知の EC2_PATH は失敗する"; else bad "未知の EC2_PATH は失敗する"; fi

echo "from-ref（追従するタグの正本は Dockerfile の FROM 行。base-image-ref.ts と同じ規則）"
FX_DOCKERFILE="$(mktemp)"
printf '%s\n' '# c' 'ARG X=1' 'FROM --platform=linux/amd64 public.ecr.aws/codebuild/x-standard:6.0 AS base' 'FROM busybox' >"$FX_DOCKERFILE"
expect "最初の FROM のイメージ参照（オプション・AS 句を除く）" public.ecr.aws/codebuild/x-standard:6.0 from-ref \
  DOCKERFILE="$FX_DOCKERFILE"
printf 'RUN true\n' >"$FX_DOCKERFILE"
rc=0
env -i PATH="$PATH" DOCKERFILE="$FX_DOCKERFILE" bash "$TARGET" from-ref >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then ok "FROM が無ければ失敗する"; else bad "FROM が無ければ失敗する"; fi
rm -f "$FX_DOCKERFILE"
FX_DOCKERFILE="$(mktemp)"
printf '%s\n' 'FROM public.ecr.aws/codebuild/amazonlinux-x86_64-standard:5.0' >"$FX_DOCKERFILE"
REAL_REF="$(env -i PATH="$PATH" DOCKERFILE="$FX_DOCKERFILE" bash "$TARGET" from-ref 2>/dev/null || true)"
rm -f "$FX_DOCKERFILE"
if [[ "$REAL_REF" =~ ^public\.ecr\.aws/codebuild/[^:]+:[0-9]+\.[0-9]+$ ]]; then
  ok "Dockerfile から major.minor の移動タグを読む"
else
  bad "Dockerfile から major.minor の移動タグを読む (got='${REAL_REF}')"
fi

echo "scheduled-tag（定時ビルドのタグ）"
expect "<SHA12>-base<digest 先頭 8 桁>" aaaabbbbcccc-base11111111 scheduled-tag \
  SHA12=aaaabbbbcccc RESOLVED_DIGEST="$D_NEW"

rc=0
env -i PATH="$PATH" SHA12=aaaabbbbcccc bash "$TARGET" scheduled-tag >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then ok "scheduled-tag は digest が無ければ失敗する"; else bad "scheduled-tag は digest が無ければ失敗する"; fi
rc=0
env -i PATH="$PATH" bash "$TARGET" bogus >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then ok "未知のモードは失敗する"; else bad "未知のモードは失敗する"; fi

echo ""
echo "PASS=${PASS} FAIL=${FAIL}"
[ "$FAIL" -eq 0 ]
