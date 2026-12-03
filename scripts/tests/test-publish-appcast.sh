#!/bin/bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/tests/lib.sh
source "$TESTS_DIR/lib.sh"

require_darwin
test_temp_create
git_fixture_env
compile_test_tools

FAKES="$TESTS_DIR/fakes"
SCENARIO_INDEX=0
SCENARIO_DIR=""
SCENARIO_REMOTE=""
SCENARIO_CHECKOUT=""
SCENARIO_RELEASE=""
SCENARIO_LOG=""
SCENARIO_PUBLIC_KEY=""
SCENARIO_PRIVATE_SEED=""
SCENARIO_BEFORE_TIP=""
SCENARIO_AFTER_TIP=""
SCENARIO_OLD_ITEMS=""
SCENARIO_COMBINED_OUTPUT=""

write_appcast() {
  local path="$1"
  local fixture="$2"
  local items=""
  case "$fixture" in
    none) return 0 ;;
    one-2) items='<item><title>Old 2</title><sparkle:version>2</sparkle:version><enclosure url="https://old/2" /></item>' ;;
    one-3) items='<item><title>Old 3</title><sparkle:version>3</sparkle:version><enclosure url="https://old/3" /></item>' ;;
    two-through-2)
      items='<item><title>Old 2</title><sparkle:version>2</sparkle:version><enclosure url="https://old/2" /></item><item><title>Old 1</title><sparkle:version>1</sparkle:version><enclosure url="https://old/1" /></item>'
      ;;
    one-1.9) items='<item><title>Old dotted</title><sparkle:version>1.9</sparkle:version><enclosure url="https://old/1.9" /></item>' ;;
    one-1.10) items='<item><title>Old dotted</title><sparkle:version>1.10</sparkle:version><enclosure url="https://old/1.10" /></item>' ;;
    enclosure-2) items='<item><title>Old enclosure</title><enclosure url="https://old/enclosure" sparkle:version="2" /></item>' ;;
    no-version) items='<item><title>Broken old item</title><enclosure url="https://old/broken" /></item>' ;;
    *) echo "unknown appcast fixture: $fixture" >&2; return 1 ;;
  esac
  cat > "$path" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><title>Existing</title>${items}</channel></rss>
EOF
}

make_info_plist() {
  local path="$1"
  local build="$2"
  local public_key="$3"
  cat > "$path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleVersion</key><string>${build}</string>
<key>CFBundleShortVersionString</key><string>1.0.0</string>
<key>CFBundleIdentifier</key><string>com.thisradlife.shakeboard</string>
<key>SUPublicEDKey</key><string>${public_key}</string>
</dict></plist>
EOF
}

make_sparkle_archive() {
  local archive_root="$SCENARIO_DIR/archive-root"
  local sign_update="$archive_root/Sparkle-2.10.1/bin/sign_update"
  mkdir -p "$(dirname "$sign_update")"
  cat > "$sign_update" <<'EOF'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$1" >> "$FAKE_LOG_DIR/sign_update.calls"
SIGN_FILE="$1"
CORRUPT_FILE=""
cleanup() {
  if [[ -n "$CORRUPT_FILE" ]]; then
    rm -f "$CORRUPT_FILE"
  fi
}
trap cleanup EXIT
if [[ "${FAKE_CORRUPT_SIGNATURE:-0}" == "1" ]]; then
  CORRUPT_FILE="$(mktemp "${TMPDIR:-/tmp}/shakeboard-test.XXXXXX")"
  cp "$1" "$CORRUPT_FILE"
  printf 'x' >> "$CORRUPT_FILE"
  SIGN_FILE="$CORRUPT_FILE"
fi
SIGNATURE="$("$SHAKEBOARD_TEST_BIN/edtool" sign "$FAKE_SEED_FILE" "$SIGN_FILE")"
LENGTH="$(stat -f '%z' "$1")"
printf 'sparkle:edSignature="%s" length="%s"\n' "$SIGNATURE" "$LENGTH"
EOF
  chmod +x "$sign_update"
  FAKE_SPARKLE_ARCHIVE="$SCENARIO_DIR/Sparkle-2.10.1.tar.xz"
  export FAKE_SPARKLE_ARCHIVE
  tar -cJf "$FAKE_SPARKLE_ARCHIVE" -C "$archive_root" Sparkle-2.10.1
}

copy_and_pin_scripts() {
  local actual_sha
  local diff_summary
  local sparkle_changes
  cp -R "$REPO_ROOT/scripts" "$SCENARIO_DIR/scripts"
  actual_sha="$(shasum -a 256 "$FAKE_SPARKLE_ARCHIVE" | awk '{print $1}')"
  sed "s/^SPARKLE_ARCHIVE_SHA256=.*/SPARKLE_ARCHIVE_SHA256=\"$actual_sha\"/" \
    "$SCENARIO_DIR/scripts/publish-appcast.sh" > "$SCENARIO_DIR/publish-appcast.new"
  mv "$SCENARIO_DIR/publish-appcast.new" "$SCENARIO_DIR/scripts/publish-appcast.sh"
  chmod +x "$SCENARIO_DIR/scripts/publish-appcast.sh"
  diff_summary="$(diff -qr "$REPO_ROOT/scripts" "$SCENARIO_DIR/scripts" || true)"
  assert_eq "Files $REPO_ROOT/scripts/publish-appcast.sh and $SCENARIO_DIR/scripts/publish-appcast.sh differ" \
    "$diff_summary" "scenario copy differs in publish-appcast.sh only"
  sparkle_changes="$(diff -u "$REPO_ROOT/scripts/publish-appcast.sh" \
    "$SCENARIO_DIR/scripts/publish-appcast.sh" | grep -Ec '^[+-]SPARKLE_ARCHIVE_SHA256=' || true)"
  assert_eq "2" "$sparkle_changes" "scenario copy changes exactly the pinned SHA line"
}

create_scenario() {
  local name="$1"
  local appcast_fixture="$2"
  local build="$3"
  local key_mode="$4"
  local missing_branch="$5"
  local key_a key_b app_key
  SCENARIO_INDEX=$((SCENARIO_INDEX + 1))
  SCENARIO_DIR="$TEST_TMPDIR/scenario-${SCENARIO_INDEX}-${name}"
  SCENARIO_REMOTE="$SCENARIO_DIR/remote.git"
  SCENARIO_CHECKOUT="$SCENARIO_DIR/fixture-checkout"
  SCENARIO_RELEASE="$SCENARIO_DIR/release"
  SCENARIO_LOG="$SCENARIO_DIR/log"
  mkdir -p "$SCENARIO_DIR" "$SCENARIO_RELEASE" "$SCENARIO_LOG" "$SCENARIO_DIR/tmp"

  key_a="$SCENARIO_DIR/key-a"
  key_b="$SCENARIO_DIR/key-b"
  mkdir -p "$key_a" "$key_b"
  "$SHAKEBOARD_TEST_BIN/edtool" gen "$key_a"
  "$SHAKEBOARD_TEST_BIN/edtool" gen "$key_b"
  SCENARIO_PUBLIC_KEY="$(<"$key_a/public.b64")"
  SCENARIO_PRIVATE_SEED="$(<"$key_a/seed.b64")"
  app_key="$SCENARIO_PUBLIC_KEY"
  case "$key_mode" in
    valid) ;;
    wrong) app_key="$(<"$key_b/public.b64")" ;;
    empty) app_key="" ;;
    unset) app_key="UNSET_SPARKLE_PUBLIC_ED_KEY" ;;
    *) echo "unknown key mode: $key_mode" >&2; return 1 ;;
  esac

  mkdir -p "$SCENARIO_DIR/app/ShakeBoard.app/Contents"
  make_info_plist "$SCENARIO_DIR/app/ShakeBoard.app/Contents/Info.plist" "$build" "$app_key"
  dd if=/dev/urandom of="$SCENARIO_RELEASE/ShakeBoard-1.0.0.dmg" bs=128 count=1 2>/dev/null
  (
    cd "$SCENARIO_RELEASE"
    shasum -a 256 ShakeBoard-1.0.0.dmg > ShakeBoard-1.0.0.dmg.sha256
  )

  make_sparkle_archive
  copy_and_pin_scripts

  git init --bare -q "$SCENARIO_REMOTE"
  if [[ "$missing_branch" == "0" ]]; then
    mkdir "$SCENARIO_DIR/pages"
    git init -q "$SCENARIO_DIR/pages"
    git -C "$SCENARIO_DIR/pages" checkout -q -b gh-pages
    printf '<h1>ShakeBoard</h1>\n' > "$SCENARIO_DIR/pages/index.html"
    write_appcast "$SCENARIO_DIR/pages/appcast.xml" "$appcast_fixture"
    git -C "$SCENARIO_DIR/pages" add .
    git -C "$SCENARIO_DIR/pages" commit -q -s -m "pages fixture"
    git -C "$SCENARIO_DIR/pages" remote add origin "$SCENARIO_REMOTE"
    git -C "$SCENARIO_DIR/pages" push -q origin gh-pages
    SCENARIO_BEFORE_TIP="$(git --git-dir="$SCENARIO_REMOTE" rev-parse refs/heads/gh-pages)"
    if [[ -f "$SCENARIO_DIR/pages/appcast.xml" ]]; then
      SCENARIO_OLD_ITEMS="$(xmllint --xpath \
        "/*[local-name()='rss']/*[local-name()='channel']/*[local-name()='item']" \
        "$SCENARIO_DIR/pages/appcast.xml" 2>/dev/null || true)"
    else
      SCENARIO_OLD_ITEMS=""
    fi
  else
    SCENARIO_BEFORE_TIP=""
    SCENARIO_OLD_ITEMS=""
  fi

  git init -q "$SCENARIO_CHECKOUT"
  printf 'fixture\n' > "$SCENARIO_CHECKOUT/README"
  git -C "$SCENARIO_CHECKOUT" add README
  git -C "$SCENARIO_CHECKOUT" commit -q -s -m "fixture checkout"
}

sign_call_count() {
  if [[ -f "$SCENARIO_LOG/sign_update.calls" ]]; then
    wc -l < "$SCENARIO_LOG/sign_update.calls" | tr -d ' '
  else
    printf '0'
  fi
}

run_publish() {
  local corrupt="$1"
  local dry_run="$2"
  local -a arguments
  arguments=(--yes v1.0.0)
  if [[ "$dry_run" == "1" ]]; then
    arguments=(--dry-run --yes v1.0.0)
  fi
  run_capture env \
    PATH="$FAKES:$PATH" \
    TMPDIR="$SCENARIO_DIR/tmp" \
    SHAKEBOARD_PUBLISH_URL="$SCENARIO_REMOTE" \
    SHAKEBOARD_REPO="example/shakeboard" \
    SHAKEBOARD_TEST_BIN="$SHAKEBOARD_TEST_BIN" \
    CLANG_MODULE_CACHE_PATH="${SHAKEBOARD_TEST_MODULE_CACHE:-$SCENARIO_DIR/tmp/module-cache}" \
    SWIFT_MODULECACHE_PATH="${SHAKEBOARD_TEST_MODULE_CACHE:-$SCENARIO_DIR/tmp/module-cache}" \
    FAKE_EXPECTED_REPO="example/shakeboard" \
    FAKE_EXPECTED_TAG="v1.0.0" \
    FAKE_RELEASE_DIR="$SCENARIO_RELEASE" \
    FAKE_SPARKLE_ARCHIVE="$FAKE_SPARKLE_ARCHIVE" \
    FAKE_APP_SRC="$SCENARIO_DIR/app" \
    FAKE_LOG_DIR="$SCENARIO_LOG" \
    FAKE_SEED_FILE="$SCENARIO_DIR/key-a/seed.b64" \
    FAKE_CORRUPT_SIGNATURE="$corrupt" \
    bash -c "cd \"\$1\" && shift && exec \"\$@\"" _ "$SCENARIO_CHECKOUT" \
    "$SCENARIO_DIR/scripts/publish-appcast.sh" "${arguments[@]}"
  if git --git-dir="$SCENARIO_REMOTE" rev-parse --verify refs/heads/gh-pages >/dev/null 2>&1; then
    SCENARIO_AFTER_TIP="$(git --git-dir="$SCENARIO_REMOTE" rev-parse refs/heads/gh-pages)"
  else
    SCENARIO_AFTER_TIP=""
  fi
  SCENARIO_COMBINED_OUTPUT="$RUN_STDOUT$RUN_STDERR"
}

assert_common_safety() {
  local name="$1"
  assert_not_contains "$SCENARIO_COMBINED_OUTPUT" "$SCENARIO_PRIVATE_SEED" \
    "$name does not print the private seed"
  assert_file_absent "$SCENARIO_LOG/gh.unexpected" "$name makes no unexpected gh call"
}

assert_remote_state() {
  local changed="$1"
  local name="$2"
  if [[ "$changed" == "1" ]]; then
    if [[ -n "$SCENARIO_BEFORE_TIP" && "$SCENARIO_AFTER_TIP" != "$SCENARIO_BEFORE_TIP" ]]; then
      pass "$name advances gh-pages"
    else
      fail "$name advances gh-pages" "before=$SCENARIO_BEFORE_TIP after=$SCENARIO_AFTER_TIP"
    fi
  else
    assert_eq "$SCENARIO_BEFORE_TIP" "$SCENARIO_AFTER_TIP" "$name leaves gh-pages unchanged"
  fi
}

create_scenario first none 1 valid 0
run_publish 0 0
assert_eq "0" "$RUN_STATUS" "first release succeeds"
assert_contains "$RUN_STDOUT" "Sparkle signature verified" "first release reports signature verification"
assert_remote_state 1 "first release"
assert_eq "1" "$(sign_call_count)" "first release signs exactly once"
FIRST_PARENT="$(git --git-dir="$SCENARIO_REMOTE" rev-parse "$SCENARIO_AFTER_TIP^")"
assert_eq "$SCENARIO_BEFORE_TIP" "$FIRST_PARENT" "first release advances by exactly one commit"
FIRST_CHANGED="$(git --git-dir="$SCENARIO_REMOTE" diff-tree --no-commit-id --name-only -r "$SCENARIO_AFTER_TIP")"
assert_eq "appcast.xml" "$FIRST_CHANGED" "first release commit adds only appcast.xml"
git --git-dir="$SCENARIO_REMOTE" show gh-pages:appcast.xml > "$SCENARIO_DIR/result.xml"
FIRST_COUNT="$(xmllint --xpath "count(/*[local-name()='rss']/*[local-name()='channel']/*[local-name()='item'])" "$SCENARIO_DIR/result.xml")"
assert_eq "1" "$FIRST_COUNT" "first release feed has one item"
FIRST_VERSION="$(xmllint --xpath "string((//*[local-name()='item'])[1]/*[local-name()='version'])" "$SCENARIO_DIR/result.xml")"
assert_eq "1" "$FIRST_VERSION" "first release feed records build 1"
FIRST_SIGNATURE="$(xmllint --xpath "string((//*[local-name()='item'])[1]/*[local-name()='enclosure']/@*[local-name()='edSignature'])" "$SCENARIO_DIR/result.xml")"
run_capture "$SHAKEBOARD_TEST_BIN/verify-ed-signature" "$SCENARIO_PUBLIC_KEY" "$FIRST_SIGNATURE" \
  "$SCENARIO_RELEASE/ShakeBoard-1.0.0.dmg"
assert_eq "0" "$RUN_STATUS" "first release feed signature verifies independently"
assert_common_safety "first release"

create_scenario equal one-2 2 valid 0
run_publish 0 0
assert_eq "1" "$RUN_STATUS" "equal appcast build fails"
assert_contains "$RUN_STDERR" "strictly greater" "equal build explains strict ordering"
assert_remote_state 0 "equal build"
assert_eq "0" "$(sign_call_count)" "equal build never invokes signing"
assert_common_safety "equal build"

create_scenario lower one-3 2 valid 0
run_publish 0 0
assert_eq "1" "$RUN_STATUS" "lower appcast build fails"
assert_remote_state 0 "lower build"
assert_eq "0" "$(sign_call_count)" "lower build never invokes signing"
assert_common_safety "lower build"

create_scenario higher two-through-2 3 valid 0
run_publish 0 0
assert_eq "0" "$RUN_STATUS" "higher appcast build succeeds"
assert_remote_state 1 "higher build"
assert_eq "1" "$(sign_call_count)" "higher build signs exactly once"
git --git-dir="$SCENARIO_REMOTE" show gh-pages:appcast.xml > "$SCENARIO_DIR/result.xml"
HIGHER_COUNT="$(xmllint --xpath "count(/*[local-name()='rss']/*[local-name()='channel']/*[local-name()='item'])" "$SCENARIO_DIR/result.xml")"
assert_eq "3" "$HIGHER_COUNT" "higher build prepends to two old items"
assert_contains "$(<"$SCENARIO_DIR/result.xml")" "$SCENARIO_OLD_ITEMS" "higher build preserves old items byte-for-byte"
assert_common_safety "higher build"

create_scenario dotted-up one-1.9 1.10 valid 0
run_publish 0 0
assert_eq "0" "$RUN_STATUS" "dotted 1.10 beats 1.9"
assert_remote_state 1 "dotted higher build"
assert_eq "1" "$(sign_call_count)" "dotted higher build signs once"
assert_common_safety "dotted higher build"

create_scenario dotted-down one-1.10 1.9 valid 0
run_publish 0 0
assert_eq "1" "$RUN_STATUS" "dotted 1.9 loses to 1.10"
assert_remote_state 0 "dotted lower build"
assert_eq "0" "$(sign_call_count)" "dotted lower build never signs"
assert_common_safety "dotted lower build"

create_scenario enclosure enclosure-2 2 valid 0
run_publish 0 0
assert_eq "1" "$RUN_STATUS" "enclosure-only equal version is honored"
assert_remote_state 0 "enclosure version gate"
assert_eq "0" "$(sign_call_count)" "enclosure version refusal never signs"
assert_common_safety "enclosure version gate"

create_scenario missing-version no-version 3 valid 0
run_publish 0 0
assert_eq "1" "$RUN_STATUS" "appcast item without version fails closed"
assert_contains "$RUN_STDERR" "has no sparkle:version" "missing item version is explicit"
assert_remote_state 0 "missing item version"
assert_eq "0" "$(sign_call_count)" "missing item version never signs"
assert_common_safety "missing item version"

create_scenario wrong-key none 1 wrong 0
run_publish 0 0
assert_eq "1" "$RUN_STATUS" "wrong embedded public key fails"
assert_contains "$RUN_STDERR" "does not verify against the SUPublicEDKey" "wrong key explains signature mismatch"
assert_remote_state 0 "wrong key"
assert_eq "1" "$(sign_call_count)" "wrong key attempts signing exactly once"
WRONG_WORKTREES="$(git -C "$SCENARIO_CHECKOUT" worktree list --porcelain | grep -c '^worktree ' || true)"
assert_eq "1" "$WRONG_WORKTREES" "wrong key cleans temporary worktree"
WRONG_REFS="$(git -C "$SCENARIO_CHECKOUT" for-each-ref --format='%(refname)' refs/shakeboard-appcast/)"
assert_eq "" "$WRONG_REFS" "wrong key cleans private refs"
assert_common_safety "wrong key"

create_scenario corrupt none 1 valid 0
run_publish 1 0
assert_eq "1" "$RUN_STATUS" "corrupt signature fails"
assert_contains "$RUN_STDERR" "does not verify against the SUPublicEDKey" "corrupt signature explains mismatch"
assert_remote_state 0 "corrupt signature"
assert_eq "1" "$(sign_call_count)" "corrupt signature attempts signing exactly once"
CORRUPT_WORKTREES="$(git -C "$SCENARIO_CHECKOUT" worktree list --porcelain | grep -c '^worktree ' || true)"
assert_eq "1" "$CORRUPT_WORKTREES" "corrupt signature cleans temporary worktree"
CORRUPT_REFS="$(git -C "$SCENARIO_CHECKOUT" for-each-ref --format='%(refname)' refs/shakeboard-appcast/)"
assert_eq "" "$CORRUPT_REFS" "corrupt signature cleans private refs"
assert_common_safety "corrupt signature"

create_scenario empty-key none 1 empty 0
run_publish 0 0
assert_eq "1" "$RUN_STATUS" "empty SUPublicEDKey fails"
assert_contains "$RUN_STDERR" "no usable SUPublicEDKey" "empty key failure is explicit"
assert_remote_state 0 "empty public key"
assert_eq "0" "$(sign_call_count)" "empty public key fails before signing"
assert_common_safety "empty public key"

create_scenario unset-key none 1 unset 0
run_publish 0 0
assert_eq "1" "$RUN_STATUS" "unset SUPublicEDKey fails"
assert_remote_state 0 "unset public key"
assert_eq "0" "$(sign_call_count)" "unset public key fails before signing"
assert_common_safety "unset public key"

create_scenario dry-run one-2 3 valid 0
run_publish 0 1
assert_eq "0" "$RUN_STATUS" "valid higher dry run succeeds"
assert_remote_state 0 "dry run"
assert_file_exists "$SCENARIO_DIR/tmp/ShakeBoard-appcast-1.0.0.xml" "dry run writes appcast under scenario TMPDIR"
assert_eq "1" "$(sign_call_count)" "dry run signs exactly once"
assert_common_safety "dry run"

create_scenario no-gh-pages none 1 valid 1
run_publish 0 0
assert_eq "1" "$RUN_STATUS" "missing gh-pages branch fails"
assert_contains "$RUN_STDERR" "gh-pages does not exist" "missing branch retains existing message"
assert_remote_state 0 "missing gh-pages branch"
assert_eq "0" "$(sign_call_count)" "missing gh-pages branch fails before signing"
assert_common_safety "missing gh-pages branch"

finish_tests

