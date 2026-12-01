#!/bin/bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/tests/lib.sh
source "$TESTS_DIR/lib.sh"
# shellcheck source=../lib/build-number.sh
# REPO_ROOT is resolved at runtime so this test can also run standalone.
# shellcheck disable=SC1091
source "$REPO_ROOT/scripts/lib/build-number.sh"

require_darwin
test_temp_create

check_compare() {
  local left="$1"
  local right="$2"
  local expected="$3"
  local description="$4"
  run_capture build_number_compare "$left" "$right"
  assert_eq "0" "$RUN_STATUS" "$description returns success"
  assert_eq "$expected" "$RUN_STDOUT" "$description compares correctly"
}

check_invalid() {
  local value="$1"
  local label="$2"
  run_capture build_number_compare "$value" "1"
  assert_eq "2" "$RUN_STATUS" "$label compare is invalid"
  run_capture build_number_greater_than_all "$value" "0"
  assert_eq "2" "$RUN_STATUS" "$label candidate fails closed"
  run_capture build_number_greater_than_all "2" "$value"
  assert_eq "2" "$RUN_STATUS" "$label existing value fails closed"
}

check_compare "1.10" "1.9" "1" "dotted 1.10 versus 1.9"
check_compare "2" "1.99.99" "1" "major 2 versus 1.99.99"
check_compare "1.0" "1" "0" "trailing zero"
check_compare "01" "1" "0" "leading zero"
check_compare "10" "9" "1" "numeric 10 versus 9"
check_compare "123456789012345678901234567890" "99999999999999999999999999999" "1" \
  "30-digit component"
check_compare "1.2.3" "1.2.4" "-1" "lower patch component"

check_invalid "" "empty input"
check_invalid "abc" "alphabetic input"
check_invalid "1..2" "empty component"
check_invalid "1.2b" "mixed component"
check_invalid "-1" "negative input"

run_capture build_number_greater_than_all "2" "2"
assert_eq "1" "$RUN_STATUS" "equal candidate is refused"
run_capture build_number_greater_than_all "1"
assert_eq "0" "$RUN_STATUS" "candidate with no existing values is accepted"

finish_tests

