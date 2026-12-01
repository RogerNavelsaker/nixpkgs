#!/usr/bin/env bash
# Remove the legacy nixpkg-* flake inputs (and the nixpkgs input they followed) so the meta-flake
# has `inputs = { }` and serves everything from index/<system>.json.
# Run only after every active repo publishes a store-index manifest and
# `scripts/check-meta-flake.sh` passes. Afterwards sync-meta-flake.sh is a no-op for flake.nix
# (the sync workflow skips it when no legacy inputs remain).
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f flake.nix ] || { echo "flake.nix not found" >&2; exit 1; }
tmp=$(mktemp)
grep -vE '^    (nixpkg-[a-z0-9-]+|nixpkgs)\.(url|inputs\.[a-z0-9-]+\.follows) ' flake.nix >"$tmp"
cat "$tmp" >flake.nix; rm -f "$tmp"
if grep -qE '^    nixpkg' flake.nix; then echo "leftover nixpkg inputs remain in flake.nix" >&2; exit 1; fi
nix flake lock --accept-flake-config
echo "legacy inputs dropped; run scripts/check-meta-flake.sh and nix flake check"
