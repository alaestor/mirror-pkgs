#!/usr/bin/env bash
set -euo pipefail

stock_updater=$1
pinned_updater=$2
test_root=$(mktemp -d)
trap 'chmod -R u+w -- "$test_root"; rm -rf -- "$test_root"' EXIT

# A fresh store ensures a previous evaluation cannot mask the missing source.
export NIX_REMOTE=local
export NIX_STORE_DIR="$test_root/store"
export NIX_STATE_DIR="$test_root/state"
export NIX_LOG_DIR="$test_root/log"
export XDG_CACHE_HOME="$test_root/cache"
export NIX_CONFIG='experimental-features = nix-command flakes
flake-registry =
substituters ='

mkdir "$test_root/repo"
cd "$test_root/repo"
git init --quiet
cat > flake.nix <<'EOF'
{
  outputs = { self }: {
    packages.${builtins.currentSystem}.probe = {
      name = "probe-1.0";
      version = "1.0";
      src = { };
    };
  };
}
EOF
git add flake.nix

# Exercise real package evaluation without fetching sources or building anything.
args=(--flake probe --version=skip --src-only)
if "$stock_updater" "${args[@]}" > "$test_root/stock.log" 2>&1; then
  echo 'Good news: stock nix-update works without the Nix 2.34 pin.' >&2
  echo 'Remove the override and checks.update-workaround in modules/update.nix, and delete tests/update-workaround.sh.' >&2
  echo 'Then rerun nix build --no-link .#checks.x86_64-linux.update.' >&2
  exit 1
fi

if ! grep -Eq 'error: opening file ".*/[0-9a-z]{32}-source": No such file or directory' "$test_root/stock.log"; then
  echo 'Stock nix-update failed for an unexpected reason:' >&2
  cat "$test_root/stock.log" >&2
  exit 1
fi

if ! "$pinned_updater" "${args[@]}" > "$test_root/pinned.log" 2>&1; then
  echo 'The Nix 2.34 workaround did not fix package evaluation:' >&2
  cat "$test_root/pinned.log" >&2
  exit 1
fi
