#!/bin/bash

build_number_is_valid() {
  [[ "${1-}" =~ ^[0-9]+(\.[0-9]+)*$ ]]
}

_build_number_normalize_component() {
  local component="$1"

  while [[ "${#component}" -gt 1 && "${component#0}" != "$component" ]]; do
    component="${component#0}"
  done
  printf '%s' "$component"
}

build_number_compare() {
  local left="${1-}"
  local right="${2-}"
  local left_component
  local right_component
  local component_count
  local index
  local LC_ALL=C
  local -a left_components
  local -a right_components

  if ! build_number_is_valid "$left" || ! build_number_is_valid "$right"; then
    return 2
  fi

  IFS='.' read -r -a left_components <<< "$left"
  IFS='.' read -r -a right_components <<< "$right"
  component_count=${#left_components[@]}
  if (( ${#right_components[@]} > component_count )); then
    component_count=${#right_components[@]}
  fi

  index=0
  while (( index < component_count )); do
    left_component="$(_build_number_normalize_component "${left_components[$index]-0}")"
    right_component="$(_build_number_normalize_component "${right_components[$index]-0}")"

    if (( ${#left_component} < ${#right_component} )); then
      printf '%s\n' '-1'
      return 0
    fi
    if (( ${#left_component} > ${#right_component} )); then
      printf '%s\n' '1'
      return 0
    fi
    if [[ "$left_component" < "$right_component" ]]; then
      printf '%s\n' '-1'
      return 0
    fi
    if [[ "$left_component" > "$right_component" ]]; then
      printf '%s\n' '1'
      return 0
    fi
    index=$((index + 1))
  done

  printf '%s\n' '0'
}

build_number_greater_than_all() {
  local candidate="${1-}"
  local existing
  local comparison

  if ! build_number_is_valid "$candidate"; then
    echo "Invalid candidate build number: $candidate" >&2
    return 2
  fi
  shift

  for existing in "$@"; do
    if ! build_number_is_valid "$existing"; then
      echo "Invalid existing build number: $existing" >&2
      return 2
    fi
    comparison="$(build_number_compare "$candidate" "$existing")" || {
      echo "Could not compare build number $candidate with $existing" >&2
      return 2
    }
    if [[ "$comparison" != "1" ]]; then
      echo "Build number $candidate is not strictly greater than existing value $existing" >&2
      return 1
    fi
  done

  return 0
}
