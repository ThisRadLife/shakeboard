#!/bin/bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/tests/lib.sh
source "$TESTS_DIR/lib.sh"

require_darwin
test_temp_create
compile_test_tools

KEY_A="$TEST_TMPDIR/key-a"
KEY_B="$TEST_TMPDIR/key-b"
mkdir -p "$KEY_A" "$KEY_B"
"$SHAKEBOARD_TEST_BIN/edtool" gen "$KEY_A"
"$SHAKEBOARD_TEST_BIN/edtool" gen "$KEY_B"
printf 'release fixture bytes\n' > "$TEST_TMPDIR/payload"
PUBLIC_A="$(<"$KEY_A/public.b64")"
PUBLIC_B="$(<"$KEY_B/public.b64")"
SIGNATURE="$("$SHAKEBOARD_TEST_BIN/edtool" sign "$KEY_A/seed.b64" "$TEST_TMPDIR/payload")"
VERIFIER="$SHAKEBOARD_TEST_BIN/verify-ed-signature"

run_capture "$VERIFIER" "$PUBLIC_A" "$SIGNATURE" "$TEST_TMPDIR/payload"
assert_eq "0" "$RUN_STATUS" "good signature succeeds"

run_capture "$VERIFIER" "$PUBLIC_B" "$SIGNATURE" "$TEST_TMPDIR/payload"
assert_eq "1" "$RUN_STATUS" "signature from a different key is rejected"

cp "$TEST_TMPDIR/payload" "$TEST_TMPDIR/changed"
printf 'x' >> "$TEST_TMPDIR/changed"
run_capture "$VERIFIER" "$PUBLIC_A" "$SIGNATURE" "$TEST_TMPDIR/changed"
assert_eq "1" "$RUN_STATUS" "one-byte-changed file is rejected"

printf '%s' "$SIGNATURE" | /usr/bin/base64 -D > "$TEST_TMPDIR/signature.bin"
FIRST_BYTE="$(od -An -tu1 -N1 "$TEST_TMPDIR/signature.bin" | tr -d ' ')"
FLIPPED_BYTE=$((FIRST_BYTE ^ 1))
FLIPPED_OCTAL="$(printf '%03o' "$FLIPPED_BYTE")"
printf '%b' "\\$FLIPPED_OCTAL" > "$TEST_TMPDIR/flipped.bin"
dd if="$TEST_TMPDIR/signature.bin" bs=1 skip=1 2>/dev/null >> "$TEST_TMPDIR/flipped.bin"
FLIPPED_SIGNATURE="$(/usr/bin/base64 < "$TEST_TMPDIR/flipped.bin" | tr -d '\n')"
run_capture "$VERIFIER" "$PUBLIC_A" "$FLIPPED_SIGNATURE" "$TEST_TMPDIR/payload"
assert_eq "1" "$RUN_STATUS" "one-bit-flipped signature is rejected"

run_capture "$VERIFIER" 'not-base64!' "$SIGNATURE" "$TEST_TMPDIR/payload"
assert_eq "2" "$RUN_STATUS" "malformed public-key base64 is usage failure"
run_capture "$VERIFIER" "$PUBLIC_A" 'not-base64!' "$TEST_TMPDIR/payload"
assert_eq "2" "$RUN_STATUS" "malformed signature base64 is usage failure"

dd if=/dev/zero of="$TEST_TMPDIR/key31" bs=31 count=1 2>/dev/null
dd if=/dev/zero of="$TEST_TMPDIR/key33" bs=33 count=1 2>/dev/null
KEY31="$(/usr/bin/base64 < "$TEST_TMPDIR/key31" | tr -d '\n')"
KEY33="$(/usr/bin/base64 < "$TEST_TMPDIR/key33" | tr -d '\n')"
run_capture "$VERIFIER" "$KEY31" "$SIGNATURE" "$TEST_TMPDIR/payload"
assert_eq "2" "$RUN_STATUS" "31-byte public key is rejected"
run_capture "$VERIFIER" "$KEY33" "$SIGNATURE" "$TEST_TMPDIR/payload"
assert_eq "2" "$RUN_STATUS" "33-byte public key is rejected"

dd if=/dev/zero of="$TEST_TMPDIR/sig63" bs=63 count=1 2>/dev/null
SIG63="$(/usr/bin/base64 < "$TEST_TMPDIR/sig63" | tr -d '\n')"
run_capture "$VERIFIER" "$PUBLIC_A" "$SIG63" "$TEST_TMPDIR/payload"
assert_eq "2" "$RUN_STATUS" "wrong signature length is rejected"

run_capture "$VERIFIER" "$PUBLIC_A" "$SIGNATURE" "$TEST_TMPDIR/missing"
assert_eq "2" "$RUN_STATUS" "missing file is usage failure"
run_capture "$VERIFIER" "$PUBLIC_A" "$SIGNATURE"
assert_eq "2" "$RUN_STATUS" "wrong argument count is usage failure"
assert_not_contains "$RUN_STDERR" "private" "usage text does not offer a private key"

PRIVATE_KEY_MATCHES="$(grep -c 'PrivateKey' "$REPO_ROOT/scripts/verify-ed-signature.swift" || true)"
assert_eq "0" "$PRIVATE_KEY_MATCHES" "verifier source never accepts a private key"

finish_tests

