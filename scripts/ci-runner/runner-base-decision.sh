#!/usr/bin/env bash
# =============================================================================
# EC2 ランナーのベース追従の判定。AWS もネットワークも呼ばない純関数。
# =============================================================================
#
# 「ベースイメージを標準イメージの最新へ追従させる」ときの「倒す向き」を判定する。
# 回帰テスト: tests/runner-base-decision.test.sh
#
# 使い方: bash runner-base-decision.sh <mode>（入力は環境変数・判定結果を stdout に 1 語）
#
#   candidate: 切り替えようとする新イメージのラベルを保留と照合する（全経路）。
#     入力: NEW_BASE_DIGEST（空＝ラベル無し）/ HELD_STATUS / HELD_DIGEST
#     出力: allowed / held / held-unknown（ラベルが空なら照合できないので held-unknown）
#
#   rollback-target: 適用中のベースが保留中のときの戻し先。verify に合格した last-good だけを使う。
#     入力: LAST_GOOD_STATUS（ok | absent | error）/ LAST_GOOD_IMAGE / LAST_GOOD_BASE_DIGEST / HELD_DIGEST
#     出力: 戻し先の URI、または none（戻さずに失敗する）
#
#   pick-candidate: 切り替える EC2 のタグ。経路は起動元が EC2_PATH で渡す（ECR のタグの有無から推定しない）。
#     入力: EC2_PATH（scheduled | push | 空＝push）/ SHA12 / TAGS（改行区切り・新しい順）。
#     出力: scheduled なら最も新しい定時タグ `<SHA12>-base<8 桁 hex>`（無ければ exit 1）、push なら `<SHA12>`
#
#   applied: 適用中イメージのベースが保留中か。入力: APPLIED_LABEL_STATUS（error＝自前タグなのにラベルを
#     読めない）/ APPLIED_BASE_DIGEST / HELD_STATUS / HELD_DIGEST
#     出力: held（last-good へ戻す）/ unknown（何も deploy せずに失敗する）/ clear
#
#   from-ref: Dockerfile（DOCKERFILE）の最初の FROM 行のイメージ参照。追従するタグの正本は FROM 行だけ。
#
#   push-verify-failure: push 経路の verify 失敗で保留（hold）するか。push の切替は
#     lockfile・mise の変更が主な契機でベースが last-good と同じことが多く、それを保留すると戻し先が
#     none になり、原因でないベースが保留として残る。両方読めて値が違うときだけ hold。
#     入力: NEW_BASE_DIGEST / LAST_GOOD_BASE_DIGEST　出力: hold / manual（人手の戻しを依頼する）
#
#   scheduled-tag: 定時ビルドのタグ `<SHA12>-base<digest 先頭 8 桁>` を出す。
#     入力: SHA12 / RESOLVED_DIGEST（どちらか空なら exit 1）
set -euo pipefail

mode="${1:-}"

# 保留の照合結果: held / held-unknown / clear
held_state() {
  local digest="$1"
  case "${HELD_STATUS:-}" in
    absent) echo clear ;;
    ok)
      if [ -n "$digest" ] && [ "${HELD_DIGEST:-}" = "$digest" ]; then
        echo held
      else
        echo clear
      fi
      ;;
    *) echo held-unknown ;;
  esac
}

case "$mode" in
  candidate)
    if [ -z "${NEW_BASE_DIGEST:-}" ]; then
      echo held-unknown
      exit 0
    fi
    state="$(held_state "$NEW_BASE_DIGEST")"
    if [ "$state" = clear ]; then
      echo allowed
    else
      echo "$state"
    fi
    ;;
  applied)
    # 適用中イメージのベースが保留中か（保留中なら切替は last-good へ戻す）。
    # 自前リポジトリのタグなのにラベルを読めない（APPLIED_LABEL_STATUS=error）は unknown（何も deploy
    # しない）。保留を読めない（error）・ラベル無しは clear（誤って戻さない側に倒す。
    # 戻しは保留を書く関数が書いた直後に起動するので、読めない状態では戻さない）。
    if [ "${APPLIED_LABEL_STATUS:-}" = error ]; then
      echo unknown
    elif [ "${HELD_STATUS:-}" = ok ] && [ -n "${APPLIED_BASE_DIGEST:-}" ] &&
      [ "${HELD_DIGEST:-}" = "$APPLIED_BASE_DIGEST" ]; then
      echo held
    else
      echo clear
    fi
    ;;
  rollback-target)
    if [ "${LAST_GOOD_STATUS:-}" = ok ] && [ -n "${LAST_GOOD_IMAGE:-}" ] &&
      [ -n "${LAST_GOOD_BASE_DIGEST:-}" ] && [ "$LAST_GOOD_BASE_DIGEST" != "${HELD_DIGEST:-}" ]; then
      echo "$LAST_GOOD_IMAGE"
    else
      echo none
    fi
    ;;
  push-verify-failure)
    if [ -n "${NEW_BASE_DIGEST:-}" ] && [ -n "${LAST_GOOD_BASE_DIGEST:-}" ] &&
      [ "$NEW_BASE_DIGEST" != "$LAST_GOOD_BASE_DIGEST" ]; then
      echo hold
    else
      echo manual
    fi
    ;;
  pick-candidate)
    : "${SHA12:?SHA12 is required}"
    case "${EC2_PATH:-push}" in
      push) echo "$SHA12" ;;
      scheduled)
        while IFS= read -r t; do
          if [[ "$t" =~ ^${SHA12}-base[0-9a-f]{8}$ ]]; then
            echo "$t"
            exit 0
          fi
        done <<<"${TAGS:-}"
        echo "no scheduled tag for ${SHA12}" >&2
        exit 1
        ;;
      *)
        echo "unknown EC2_PATH: ${EC2_PATH}" >&2
        exit 1
        ;;
    esac
    ;;
  from-ref)
    # 最初の FROM 行の、`--` で始まるオプションを除いた最初の語（base-image-ref.ts と同じ規則）。
    : "${DOCKERFILE:?DOCKERFILE is required}"
    ref="$(awk 'toupper($1)=="FROM" { for (i = 2; i <= NF; i++) if ($i !~ /^--/) { print $i; exit } }' "$DOCKERFILE")"
    [ -n "$ref" ] || {
      echo "no FROM line in ${DOCKERFILE}" >&2
      exit 1
    }
    echo "$ref"
    ;;
  scheduled-tag)
    : "${SHA12:?SHA12 is required}"
    : "${RESOLVED_DIGEST:?RESOLVED_DIGEST is required}"
    hex="${RESOLVED_DIGEST#sha256:}"
    printf '%s-base%s\n' "$SHA12" "${hex:0:8}"
    ;;
  *)
    echo "usage: runner-base-decision.sh candidate|applied|rollback-target|push-verify-failure|pick-candidate|from-ref|scheduled-tag" >&2
    exit 2
    ;;
esac
