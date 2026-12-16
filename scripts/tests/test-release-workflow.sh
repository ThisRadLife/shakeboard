#!/bin/bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/tests/lib.sh
source "$TESTS_DIR/lib.sh"

require_darwin

WORKFLOW="$REPO_ROOT/.github/workflows/release.yml"
WORKFLOW_CONTENT="$(<"$WORKFLOW")"

assert_contains \
  "$WORKFLOW_CONTENT" \
  "DEVELOPER_ID_CA_SHA256: 7afc9d01a62f03a2de9637936d4afe68090d2de18d03f29c88cfb0b1ba63587f" \
  "release workflow pins the Developer ID intermediate SHA-256"
assert_contains \
  "$WORKFLOW_CONTENT" \
  "https://www.apple.com/certificateauthority/DeveloperIDCA.cer" \
  "release workflow downloads Apple's Developer ID intermediate"
assert_contains \
  "$WORKFLOW_CONTENT" \
  'echo "${DEVELOPER_ID_CA_SHA256}  ${DEVELOPER_ID_CA_PATH}" | shasum -a 256 -c -' \
  "release workflow verifies the intermediate before import"
assert_contains \
  "$WORKFLOW_CONTENT" \
  'security import "$DEVELOPER_ID_CA_PATH" -k "$KEYCHAIN_PATH"' \
  "release workflow imports the intermediate into the release keychain"
assert_contains \
  "$WORKFLOW_CONTENT" \
  'security find-identity -v -p codesigning "$KEYCHAIN_PATH"' \
  "release workflow checks valid code-signing identities"
assert_contains \
  "$WORKFLOW_CONTENT" \
  'grep -Fq "(DQ9FW5YXUQ)"' \
  "release workflow requires the expected signing team"

P12_IMPORT_LINE="$(grep -nF 'security import "$P12_PATH"' "$WORKFLOW" | cut -d: -f1)"
CA_VERIFY_LINE="$(grep -nF 'shasum -a 256 -c -' "$WORKFLOW" | tail -n 1 | cut -d: -f1)"
CA_IMPORT_LINE="$(grep -nF 'security import "$DEVELOPER_ID_CA_PATH"' "$WORKFLOW" | cut -d: -f1)"
PARTITION_LINE="$(grep -nF 'security set-key-partition-list' "$WORKFLOW" | cut -d: -f1)"
if (( P12_IMPORT_LINE < CA_VERIFY_LINE \
  && CA_VERIFY_LINE < CA_IMPORT_LINE \
  && CA_IMPORT_LINE < PARTITION_LINE )); then
  pass "release workflow verifies and imports the intermediate after the P12"
else
  fail "release workflow verifies and imports the intermediate after the P12"
fi

finish_tests
