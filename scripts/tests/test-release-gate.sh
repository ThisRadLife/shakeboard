#!/bin/bash
set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/tests/lib.sh
source "$TESTS_DIR/lib.sh"

require_darwin
test_temp_create
git_fixture_env

GATE="$REPO_ROOT/scripts/release-gate.sh"
FIXTURE_INDEX=0
FIXTURE_DIR=""
PUBLIC_REPO=""
WORK_REPO=""

write_project() {
  local path="$1"
  local build="$2"
  cat > "$path" <<EOF
let settings = [
    "CURRENT_PROJECT_VERSION": "$build",
    "CFBundleVersion": "\$(CURRENT_PROJECT_VERSION)",
]
EOF
}

new_fixture() {
  local build="${1:-1}"
  FIXTURE_INDEX=$((FIXTURE_INDEX + 1))
  FIXTURE_DIR="$TEST_TMPDIR/fixture-$FIXTURE_INDEX"
  PUBLIC_REPO="$FIXTURE_DIR/public.git"
  WORK_REPO="$FIXTURE_DIR/work"
  mkdir -p "$FIXTURE_DIR"
  git init --bare -q "$PUBLIC_REPO"
  git init -q "$WORK_REPO"
  git -C "$WORK_REPO" checkout -q -b master
  write_project "$WORK_REPO/Project.swift" "$build"
  git -C "$WORK_REPO" add Project.swift
  git -C "$WORK_REPO" commit -q -s -m "build $build"
  git -C "$WORK_REPO" remote add origin "$PUBLIC_REPO"
  git -C "$WORK_REPO" push -q -u origin master
}

commit_build() {
  local build="$1"
  local tag="${2:-}"
  write_project "$WORK_REPO/Project.swift" "$build"
  git -C "$WORK_REPO" add Project.swift
  git -C "$WORK_REPO" commit -q -s -m "build $build"
  if [[ -n "$tag" ]]; then
    git -C "$WORK_REPO" tag "$tag"
  fi
}

run_gate() {
  # The variables intentionally expand in the child bash, not this shell.
  # shellcheck disable=SC2016
  run_capture bash -c 'cd "$1" && shift && exec "$@"' _ "$WORK_REPO" "$GATE" "$@"
}

assert_private_ref_absent() {
  local message="$1"
  local refs
  refs="$(git -C "$WORK_REPO" for-each-ref --format='%(refname)' refs/release-gate/)"
  assert_eq "" "$refs" "$message"
}

new_fixture
git -C "$WORK_REPO" tag v1.0.0
run_gate tag-at-tip v1.0.0 "$PUBLIC_REPO" master
assert_eq "0" "$RUN_STATUS" "tag at remote tip passes"
assert_private_ref_absent "tag-at-tip removes its private ref after success"

new_fixture
git -C "$WORK_REPO" tag -a v1.0.0 -m "annotated"
run_gate tag-at-tip v1.0.0 "$PUBLIC_REPO" master
assert_eq "0" "$RUN_STATUS" "annotated tag at remote tip passes"
assert_private_ref_absent "annotated tag success removes its private ref"

new_fixture
git -C "$WORK_REPO" tag v1.0.0
TAGGED_COMMIT="$(git -C "$WORK_REPO" rev-parse HEAD)"
commit_build 2
git -C "$WORK_REPO" push -q origin master
git -C "$WORK_REPO" checkout -q --detach "$TAGGED_COMMIT"
run_gate tag-at-tip v1.0.0 "$PUBLIC_REPO" master
assert_eq "1" "$RUN_STATUS" "remote master advancement fails"
assert_contains "$RUN_STDERR" "master has moved ahead" "advancement names moved-ahead condition"
assert_contains "$RUN_STDERR" "docs/RELEASING.md" "advancement points to recovery documentation"
assert_private_ref_absent "advancement failure removes its private ref"

new_fixture
git -C "$WORK_REPO" tag v1.0.0
ANCESTOR="$(git -C "$WORK_REPO" rev-parse HEAD)"
commit_build 2
git -C "$WORK_REPO" push -q origin master
git -C "$WORK_REPO" checkout -q --detach "$ANCESTOR"
run_gate tag-at-tip v1.0.0 "$PUBLIC_REPO" master
assert_eq "1" "$RUN_STATUS" "historical ancestor tag is rejected"
assert_private_ref_absent "historical ancestor failure removes its private ref"

new_fixture
MASTER_TIP="$(git -C "$WORK_REPO" rev-parse HEAD)"
git -C "$WORK_REPO" checkout -q -b side
commit_build 2 v1.0.0
run_gate tag-at-tip v1.0.0 "$PUBLIC_REPO" master
assert_eq "1" "$RUN_STATUS" "tag on a non-master branch is rejected"
assert_contains "$RUN_STDERR" "tag is not on master" "non-master failure explains topology"
assert_private_ref_absent "non-master failure removes its private ref"
git -C "$WORK_REPO" rev-parse --verify "$MASTER_TIP" >/dev/null

new_fixture
git -C "$WORK_REPO" tag v1.0.0
commit_build 2
run_gate tag-at-tip v1.0.0 "$PUBLIC_REPO" master
assert_eq "1" "$RUN_STATUS" "HEAD differing from tag is rejected"
assert_contains "$RUN_STDERR" "Checked-out commit" "HEAD mismatch is explicit"
assert_private_ref_absent "HEAD mismatch leaves no private ref"

new_fixture
run_gate tag-at-tip v1.0.0 "$PUBLIC_REPO" master
assert_eq "1" "$RUN_STATUS" "missing tag is rejected"
assert_private_ref_absent "missing tag leaves no private ref"

new_fixture
git -C "$WORK_REPO" tag v1.0.0
run_gate tag-at-tip v1.0.0 "$FIXTURE_DIR/missing.git" master
assert_eq "1" "$RUN_STATUS" "unreachable remote fails closed"
assert_contains "$RUN_STDERR" "refusing to release" "unreachable remote explains refusal"
assert_private_ref_absent "unreachable remote leaves no private ref"

new_fixture
run_gate tag-at-tip release-1 "$PUBLIC_REPO" master
assert_eq "2" "$RUN_STATUS" "malformed tag name is usage failure"
run_gate mystery v1.0.0
assert_eq "2" "$RUN_STATUS" "unknown subcommand is usage failure"

new_fixture 1
run_gate build-number v1.0.0
assert_eq "0" "$RUN_STATUS" "first release build passes"

new_fixture 2
git -C "$WORK_REPO" tag v0.9.0
run_gate build-number v1.0.0
assert_eq "1" "$RUN_STATUS" "build equal to previous tag fails"

new_fixture 3
git -C "$WORK_REPO" tag v0.9.0
commit_build 2
run_gate build-number v1.0.0
assert_eq "1" "$RUN_STATUS" "build lower than previous tag fails"

new_fixture 2
git -C "$WORK_REPO" tag v0.9.0
commit_build 3
run_gate build-number v1.0.0
assert_eq "0" "$RUN_STATUS" "build higher than previous tag passes"

new_fixture 1
git -C "$WORK_REPO" tag v0.9.0
commit_build 2 v1.0.0
run_gate build-number v1.0.0
assert_eq "0" "$RUN_STATUS" "tag being released is excluded from comparison"

new_fixture 3
git -C "$WORK_REPO" tag v0.9.0
commit_build 5 v0.9.1
commit_build 4
run_gate build-number v1.0.0
assert_eq "1" "$RUN_STATUS" "candidate 4 loses to highest earlier build 5"
commit_build 6
run_gate build-number v1.0.0
assert_eq "0" "$RUN_STATUS" "candidate 6 beats all earlier builds"

new_fixture 1.9
git -C "$WORK_REPO" tag v0.9.0
commit_build 1.10
run_gate build-number v1.0.0
assert_eq "0" "$RUN_STATUS" "dotted build 1.10 beats 1.9"
git -C "$WORK_REPO" tag v1.0.0
commit_build 1.9
run_gate build-number v1.1.0
assert_eq "1" "$RUN_STATUS" "dotted build 1.9 loses to 1.10"

new_fixture 5
git -C "$WORK_REPO" tag v1
git -C "$WORK_REPO" tag latest
git -C "$WORK_REPO" tag test-5
run_gate build-number v1.0.0
assert_eq "0" "$RUN_STATUS" "non-release tags are ignored"

new_fixture 1
printf 'let settings = [:]\n' > "$WORK_REPO/Project.swift"
git -C "$WORK_REPO" add Project.swift
git -C "$WORK_REPO" commit -q -s -m "unparsable old build"
git -C "$WORK_REPO" tag v0.9.0
commit_build 2
run_gate build-number v1.0.0
assert_eq "1" "$RUN_STATUS" "unparsable previous tag fails closed"
assert_contains "$RUN_STDERR" "v0.9.0" "unparsable previous tag is named"

new_fixture 1
printf 'let settings = [:]\n' > "$WORK_REPO/Project.swift"
run_gate build-number v1.0.0
assert_eq "1" "$RUN_STATUS" "candidate with no definition fails"

new_fixture 1
printf '%s\n' \
  '"CURRENT_PROJECT_VERSION": "2",' \
  '"CURRENT_PROJECT_VERSION": "3",' > "$WORK_REPO/Project.swift"
run_gate build-number v1.0.0
assert_eq "1" "$RUN_STATUS" "candidate with two definitions fails"

finish_tests

