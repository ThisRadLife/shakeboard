#!/bin/bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/tests/lib.sh
source "$TESTS_DIR/lib.sh"

require_darwin
test_temp_create
compile_test_tools

TOTAL=0
FAILED=0
for TEST_SCRIPT in "$TESTS_DIR"/test-*.sh; do
  TOTAL=$((TOTAL + 1))
  printf '\n==> %s\n' "$(basename "$TEST_SCRIPT")"
  if "$TEST_SCRIPT"; then
    printf 'PASS: %s\n' "$(basename "$TEST_SCRIPT")"
  else
    FAILED=$((FAILED + 1))
    printf 'FAIL: %s\n' "$(basename "$TEST_SCRIPT")" >&2
  fi
done

printf '\nSuite summary: %d passed, %d failed\n' "$((TOTAL - FAILED))" "$FAILED"
if (( FAILED > 0 )); then
  exit 1
fi

