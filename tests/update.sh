#!/usr/bin/env bash
set -euo pipefail

updater=$1
test_root=$(mktemp -d)
trap 'rm -rf -- "$test_root"' EXIT
trap 'echo "updater test failed at line $LINENO: ${TEST_SCENARIO:-setup}" >&2; cat "$test_root/output" >&2' ERR
export TEST_REPO="$test_root/repo"
mkdir -p "$TEST_REPO"
touch "$TEST_REPO/flake.nix"

# Exercise the generated application without network access or real builds.
# Exported functions take precedence over its packaged runtime executables.
git() {
  case "$1" in
    rev-parse) echo "$TEST_REPO" ;;
    diff) cat "$TEST_REPO/diff" ;;
    *) return 99 ;;
  esac
}
nix-update() {
  [[ "$1" == --flake ]] || return 99
  local name=$2
  echo "$name" >> "$TEST_REPO/updates"
  [[ -e "$TEST_REPO/lock-updated" ]] || return 99
  if [[ "$name" == jellium-desktop ]]; then
    shift 2
    while [[ $# -gt 0 && "$1" != --custom-dep ]]; do shift; done
    if [[ "${2:-}" != cefArchive ]]; then
      echo 'Jellium update must refresh the CEF archive hash' >&2
      return 99
    fi
  fi
  if [[ "$TEST_SCENARIO" != unchanged ]]; then
    echo "$name" >> "$TEST_REPO/diff"
  fi
  if [[ "$TEST_SCENARIO" == update-failure && ! -e "$TEST_REPO/failed" ]]; then
    touch "$TEST_REPO/failed"
    echo 'simulated update failure' >&2
    return 1
  fi
}
nix() {
  if [[ "$#" == 2 && "$1" == flake && "$2" == update ]]; then
    [[ "$PWD" == "$TEST_REPO" && ! -e "$TEST_REPO/lock-updated" ]] || return 99
    if [[ "$TEST_SCENARIO" == lock-failure ]]; then
      echo 'simulated lock update failure' >&2
      return 1
    fi
    touch "$TEST_REPO/lock-updated"
    echo 'flake.lock' >> "$TEST_REPO/diff"
    return 0
  fi
  [[ "$#" == 3 && "$1" == build && "$2" == --no-link && "$3" == .#* ]] || return 99
  echo "${3#.\#}" >> "$TEST_REPO/builds"
  [[ -e "$TEST_REPO/lock-updated" ]] || return 99
  if [[ "$TEST_SCENARIO" == build-failure && ! -e "$TEST_REPO/failed" ]]; then
    touch "$TEST_REPO/failed"
    echo 'simulated CEF mismatch' >&2
    return 1
  fi
}
export -f git nix-update nix

for verbosity in quiet verbose; do
  args=()
  [[ "$verbosity" != verbose ]] || args+=(--verbose)
  for TEST_SCENARIO in unchanged updated update-failure build-failure lock-failure; do
    export TEST_SCENARIO
    : > "$TEST_REPO/diff"
    : > "$TEST_REPO/updates"
    : > "$TEST_REPO/builds"
    rm -f -- "$TEST_REPO/failed" "$TEST_REPO/lock-updated"
    status=0
    "$updater" "${args[@]}" > "$test_root/output" 2>&1 || status=$?
    updates=$(wc -l < "$TEST_REPO/updates")
    builds=$(wc -l < "$TEST_REPO/builds")
    if [[ "$TEST_SCENARIO" == lock-failure ]]; then
      [[ "$status" == 1 && "$updates" == 0 && "$builds" == 0 ]]
      grep -q 'failed to update flake.lock' "$test_root/output"
      grep -q 'simulated lock update failure' "$test_root/output"
      continue
    fi
    [[ -e "$TEST_REPO/lock-updated" ]]
    [[ "$updates" -gt 1 ]]
    grep -Fxq jellium-desktop "$TEST_REPO/updates"
    case "$TEST_SCENARIO" in
      unchanged|updated)
        [[ "$status" == 0 && "$builds" == "$updates" ]]
        cmp "$TEST_REPO/updates" "$TEST_REPO/builds"
        ;;
      update-failure)
        [[ "$status" == 1 && "$builds" == "$((updates - 1))" ]]
        grep -q 'failed to update' "$test_root/output"
        grep -q 'simulated update failure' "$test_root/output"
        ;;
      build-failure)
        [[ "$status" == 1 && "$builds" == "$updates" ]]
        grep -q 'failed to build' "$test_root/output"
        grep -q 'simulated CEF mismatch' "$test_root/output"
        grep -Fxq "$(head -n 1 "$TEST_REPO/builds")" "$TEST_REPO/diff"
        ;;
    esac
    if [[ "$verbosity" == quiet ]]; then
      case "$TEST_SCENARIO" in
        unchanged) grep -qx "unchanged: $updates" "$test_root/output" ;;
        updated) grep -qx "updated: $updates" "$test_root/output" ;;
        *)
          grep -qx 'failed: 1' "$test_root/output"
          grep -qx "updated: $((updates - 1))" "$test_root/output"
          ;;
      esac
    else
      case "$TEST_SCENARIO" in
        unchanged) grep -qx "Unchanged: $updates" "$test_root/output" ;;
        updated) grep -qx "Updated: $updates" "$test_root/output" ;;
        *)
          grep -qx 'Failed: 1' "$test_root/output"
          grep -qx "Updated: $((updates - 1))" "$test_root/output"
          ;;
      esac
    fi
  done
done

export TEST_SCENARIO=unchanged
"$updater" --help > "$test_root/help"
grep -q 'Refresh flake inputs' "$test_root/help"
if "$updater" --unknown > "$test_root/invalid" 2>&1; then
  echo 'unknown option unexpectedly accepted' >&2
  exit 1
fi
[[ ! -e "$TEST_REPO/lock-updated" ]]
