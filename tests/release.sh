#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
config="${1:-$root/release-please-config.json}"
failed=0

expect_value() {
  local name="$1" expected="$2" filter="$3" output
  output="$(jq -r ".packages[\".\"] | $filter" "$config")" || true
  if [ "$output" = "$expected" ]; then
    printf 'ok   %s\n' "$name"
  else
    failed=1
    printf "FAIL %s\n     expected '%s', got '%s'\n" "$name" "$expected" "$output"
  fi
}

expect_value wp007_first_version_is_0_1_0 0.1.0 '."initial-version"'
expect_value wp007_tags_carry_only_the_version false '."include-component-in-tag"'
expect_value wp007_commit_types_that_can_change_the_image_release build,deps,feat,fix,perf,refactor,revert \
  '[."changelog-sections"[] | select(.hidden != true) | .type] | sort | join(",")'
expect_value wp007_other_commit_types_do_not_release chore,ci,docs,style,test \
  '[."changelog-sections"[] | select(.hidden == true) | .type] | sort | join(",")'

exit "$failed"
