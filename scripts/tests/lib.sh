#!/bin/bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TESTS_DIR/../.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0
TEST_TMPDIR=""
RUN_STATUS=0
RUN_STDOUT=""
RUN_STDERR=""

require_darwin() {
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "SKIP: ShakeBoard release script tests require macOS"
    exit 0
  fi
}

test_temp_create() {
  TEST_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/shakeboard-test.XXXXXX")"
  trap 'rm -rf "$TEST_TMPDIR"' EXIT
}

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'ok %d - %s\n' "$((PASS_COUNT + FAIL_COUNT))" "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'not ok %d - %s\n' "$((PASS_COUNT + FAIL_COUNT))" "$1" >&2
  if (( $# > 1 )); then
    printf '  %s\n' "$2" >&2
  fi
}

assert_eq() {
  local expected="$1"
  local actual="$2"
  local message="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass "$message"
  else
    fail "$message" "expected [$expected], got [$actual]"
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local message="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$message"
  else
    fail "$message" "missing text [$needle]"
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local message="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    pass "$message"
  else
    fail "$message" "unexpected text [$needle]"
  fi
}

assert_file_exists() {
  local path="$1"
  local message="$2"
  if [[ -e "$path" ]]; then
    pass "$message"
  else
    fail "$message" "missing file: $path"
  fi
}

assert_file_absent() {
  local path="$1"
  local message="$2"
  if [[ ! -e "$path" ]]; then
    pass "$message"
  else
    fail "$message" "unexpected file: $path"
  fi
}

run_capture() {
  local output_file="$TEST_TMPDIR/run.stdout"
  local error_file="$TEST_TMPDIR/run.stderr"
  set +e
  "$@" >"$output_file" 2>"$error_file"
  # These globals are consumed by whichever test sources this helper.
  # shellcheck disable=SC2034
  RUN_STATUS=$?
  set -e
  # shellcheck disable=SC2034
  RUN_STDOUT="$(<"$output_file")"
  # shellcheck disable=SC2034
  RUN_STDERR="$(<"$error_file")"
}

git_fixture_env() {
  export GIT_CONFIG_GLOBAL=/dev/null
  export GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME="ShakeBoard Tests"
  export GIT_AUTHOR_EMAIL="shakeboard-tests@example.invalid"
  export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
  export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
}

compile_test_tools() {
  if [[ -n "${SHAKEBOARD_TEST_BIN:-}" \
    && -x "$SHAKEBOARD_TEST_BIN/edtool" \
    && -x "$SHAKEBOARD_TEST_BIN/verify-ed-signature" ]]; then
    return 0
  fi
  if [[ -z "$TEST_TMPDIR" ]]; then
    echo "compile_test_tools requires test_temp_create first" >&2
    return 1
  fi
  SHAKEBOARD_TEST_BIN="$TEST_TMPDIR/bin"
  export SHAKEBOARD_TEST_BIN
  SHAKEBOARD_TEST_MODULE_CACHE="$TEST_TMPDIR/module-cache"
  export SHAKEBOARD_TEST_MODULE_CACHE
  mkdir -p "$SHAKEBOARD_TEST_BIN" "$SHAKEBOARD_TEST_MODULE_CACHE"
  CLANG_MODULE_CACHE_PATH="$SHAKEBOARD_TEST_MODULE_CACHE" \
    SWIFT_MODULECACHE_PATH="$SHAKEBOARD_TEST_MODULE_CACHE" \
    swiftc -O -o "$SHAKEBOARD_TEST_BIN/edtool" "$TESTS_DIR/edtool.swift"
  CLANG_MODULE_CACHE_PATH="$SHAKEBOARD_TEST_MODULE_CACHE" \
    SWIFT_MODULECACHE_PATH="$SHAKEBOARD_TEST_MODULE_CACHE" \
    swiftc -O -o "$SHAKEBOARD_TEST_BIN/verify-ed-signature" \
    "$REPO_ROOT/scripts/verify-ed-signature.swift"
}

finish_tests() {
  printf '# %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
  if (( FAIL_COUNT > 0 )); then
    return 1
  fi
  return 0
}

