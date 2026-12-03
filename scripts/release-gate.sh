#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/build-number.sh
source "$SCRIPT_DIR/lib/build-number.sh"

usage() {
  cat >&2 <<'EOF'
Usage: scripts/release-gate.sh tag-at-tip TAG [REMOTE] [BRANCH]
       scripts/release-gate.sh build-number TAG
EOF
}

fail_usage() {
  echo "$1" >&2
  usage
  exit 2
}

extract_build_number() {
  local source_name="$1"
  local line
  local match_count=0
  local value=""

  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" =~ ^[[:space:]]*\"CURRENT_PROJECT_VERSION\"[[:space:]]*:[[:space:]]*\"([0-9.]+)\" ]]; then
      match_count=$((match_count + 1))
      value="${BASH_REMATCH[1]}"
    fi
  done

  if [[ "$match_count" != "1" ]]; then
    echo "$source_name must contain exactly one CURRENT_PROJECT_VERSION setting definition (found $match_count)" >&2
    return 1
  fi
  if ! build_number_is_valid "$value"; then
    echo "$source_name contains an invalid CURRENT_PROJECT_VERSION: $value" >&2
    return 1
  fi
  printf '%s\n' "$value"
}

if (( $# < 2 )); then
  fail_usage "Missing subcommand or tag"
fi

SUBCOMMAND="$1"
TAG="$2"
shift 2

if [[ ! "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  fail_usage "Tag must have the form vX.Y.Z"
fi

ROOT_DIR="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "release-gate.sh must run inside a git checkout" >&2
  exit 1
}

case "$SUBCOMMAND" in
  tag-at-tip)
    if (( $# > 2 )); then
      fail_usage "tag-at-tip accepts at most REMOTE and BRANCH"
    fi
    REMOTE="${1:-origin}"
    BRANCH="${2:-master}"
    PRIVATE_REF="refs/release-gate/$BRANCH"

    cleanup() {
      git -C "$ROOT_DIR" update-ref -d "$PRIVATE_REF" >/dev/null 2>&1 || true
    }
    trap cleanup EXIT

    TAG_COMMIT="$(git -C "$ROOT_DIR" rev-parse --verify --quiet "refs/tags/$TAG^{commit}")" || {
      echo "Release tag $TAG does not exist or does not point to a commit" >&2
      exit 1
    }
    HEAD_COMMIT="$(git -C "$ROOT_DIR" rev-parse HEAD)"
    if [[ "$HEAD_COMMIT" != "$TAG_COMMIT" ]]; then
      echo "Checked-out commit $(git -C "$ROOT_DIR" rev-parse --short HEAD) is not tag $TAG commit $(git -C "$ROOT_DIR" rev-parse --short "$TAG_COMMIT")" >&2
      exit 1
    fi

    if ! git -C "$ROOT_DIR" fetch --no-tags "$REMOTE" "+refs/heads/$BRANCH:$PRIVATE_REF"; then
      echo "Could not fetch $BRANCH from $REMOTE; refusing to release" >&2
      exit 1
    fi
    BRANCH_TIP="$(git -C "$ROOT_DIR" rev-parse --verify "$PRIVATE_REF")"
    if [[ "$TAG_COMMIT" != "$BRANCH_TIP" ]]; then
      TAG_SHORT="$(git -C "$ROOT_DIR" rev-parse --short "$TAG_COMMIT")"
      TIP_SHORT="$(git -C "$ROOT_DIR" rev-parse --short "$BRANCH_TIP")"
      if git -C "$ROOT_DIR" merge-base --is-ancestor "$TAG_COMMIT" "$BRANCH_TIP"; then
        AHEAD_COUNT="$(git -C "$ROOT_DIR" rev-list --count "$TAG_COMMIT..$BRANCH_TIP")"
        echo "Release tag $TAG ($TAG_SHORT) is not the current $BRANCH tip ($TIP_SHORT): $BRANCH has moved ahead by $AHEAD_COUNT commits since the tag. See 'If master moves before the release runs' in docs/RELEASING.md." >&2
      else
        echo "Release tag $TAG ($TAG_SHORT) is not the current $BRANCH tip ($TIP_SHORT): the tag is not on $BRANCH. See 'If master moves before the release runs' in docs/RELEASING.md." >&2
      fi
      exit 1
    fi

    echo "Release tag $TAG is the current $BRANCH tip at $(git -C "$ROOT_DIR" rev-parse --short "$TAG_COMMIT")"
    ;;
  build-number)
    if (( $# != 0 )); then
      fail_usage "build-number accepts only TAG"
    fi

    CANDIDATE="$(extract_build_number "Project.swift" < "$ROOT_DIR/Project.swift")" || exit 1
    PREVIOUS_VALUES=()
    while IFS= read -r PREVIOUS_TAG; do
      [[ -n "$PREVIOUS_TAG" ]] || continue
      [[ "$PREVIOUS_TAG" != "$TAG" ]] || continue
      if ! PROJECT_CONTENT="$(git -C "$ROOT_DIR" show "refs/tags/$PREVIOUS_TAG:Project.swift")"; then
        echo "Could not read Project.swift from previous release tag $PREVIOUS_TAG" >&2
        exit 1
      fi
      if ! PREVIOUS_VALUE="$(printf '%s\n' "$PROJECT_CONTENT" | extract_build_number "$PREVIOUS_TAG:Project.swift")"; then
        echo "Could not parse build number from previous release tag $PREVIOUS_TAG" >&2
        exit 1
      fi
      PREVIOUS_VALUES+=("$PREVIOUS_VALUE")
    done < <(git -C "$ROOT_DIR" tag --list | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' || true)

    if (( ${#PREVIOUS_VALUES[@]} == 0 )); then
      echo "Build number $CANDIDATE passes for $TAG: this is the first release"
      exit 0
    fi

    if ! build_number_greater_than_all "$CANDIDATE" "${PREVIOUS_VALUES[@]}"; then
      echo "Release build number $CANDIDATE must be strictly greater than every previous release tag" >&2
      exit 1
    fi

    HIGHEST_VALUE="${PREVIOUS_VALUES[0]}"
    INDEX=1
    while (( INDEX < ${#PREVIOUS_VALUES[@]} )); do
      if [[ "$(build_number_compare "${PREVIOUS_VALUES[$INDEX]}" "$HIGHEST_VALUE")" == "1" ]]; then
        HIGHEST_VALUE="${PREVIOUS_VALUES[$INDEX]}"
      fi
      INDEX=$((INDEX + 1))
    done
    echo "Build number $CANDIDATE passes for $TAG; highest previous release build number is $HIGHEST_VALUE"
    ;;
  *)
    fail_usage "Unknown subcommand: $SUBCOMMAND"
    ;;
esac
