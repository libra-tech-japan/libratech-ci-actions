#!/usr/bin/env bash
# runner-codebuild-run アクションの本体。入力は env で受ける（action.yml と、同じリポジトリの他アクションから共用）。
set -euo pipefail
for v in "${BUILD_ID:-}" "${PROJECT:-}" "${SOURCE_VERSION:-}"; do
  case "$v" in *$'\n'* | *$'\r'*) echo "::error::runner-codebuild-run: inputs must not contain a newline" >&2; exit 1 ;; esac
done
echo "exported={}" >> "$GITHUB_OUTPUT"
if [ -z "$BUILD_ID" ]; then
  args=(--project-name "$PROJECT" --source-version "$SOURCE_VERSION")
  [ -n "$ENV_OVERRIDE" ] && args+=(--environment-variables-override "$ENV_OVERRIDE")
  BUILD_ID="$(aws codebuild start-build "${args[@]}" --query 'build.id' --output text)"
  echo "Started $BUILD_ID"
fi
echo "build-id=$BUILD_ID" >> "$GITHUB_OUTPUT"
STATUS="IN_PROGRESS"
for _ in $(seq 1 90); do
  STATUS="$(aws codebuild batch-get-builds --ids "$BUILD_ID" --query 'builds[0].buildStatus' --output text)"
  [ "$STATUS" != "IN_PROGRESS" ] && break
  sleep 20
done
echo "status=$STATUS" >> "$GITHUB_OUTPUT"
EXPORTED="$(aws codebuild batch-get-builds --ids "$BUILD_ID" \
  --query 'builds[0].exportedEnvironmentVariables' --output json \
  | jq -c 'map({(.name): (.value // "")}) | add // {}' 2>/dev/null)" || EXPORTED=""
[ -n "$EXPORTED" ] && echo "exported=${EXPORTED}" >> "$GITHUB_OUTPUT"
LOGS="$(aws codebuild batch-get-builds --ids "$BUILD_ID" --query 'builds[0].logs.deepLink' --output text 2>/dev/null || true)"
echo "- build: \`${BUILD_ID}\` / status: \`${STATUS}\` / logs: ${LOGS} / exported: \`${EXPORTED}\`" | tee -a "$GITHUB_STEP_SUMMARY"
if [ "$STATUS" = "SUCCEEDED" ] && { [ -z "$EXPORTED" ] || [ "$EXPORTED" = '{}' ]; }; then
  echo "::error::build ${BUILD_ID} は SUCCEEDED ですが exportedEnvironmentVariables を読めません" >&2
  exit 1
fi
[ "$STATUS" = "SUCCEEDED" ]
