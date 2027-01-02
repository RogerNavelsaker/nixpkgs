#!/usr/bin/env bash
# Build flake targets; when a fixed-output hash went stale (nixpkgs/bun2nix/toolchain bump), rewrite the
# pinned hash in flake.nix from the "got:" value and rebuild. Bounded retries. Run from the repo root.
# Usage: fix-stale-hashes.sh <flake-attr>...   (default: .#default)
# Only dependency-hash lines are rewritten (outputHash, npmDepsHash, vendorHash, cargoHash, ...; plus plain
# `hash =` for kind none, which pins no upstream source; quoted `"crate" = ` entries of cargoLock.outputHashes). Anything else, or no progress, exits 1 so the
# caller can revert the lock refresh. Never touches source rev/hash lines of tracked upstreams.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$(git rev-parse --show-toplevel)"
. "$HERE/lib.sh"

targets=("$@"); [ "${#targets[@]}" -gt 0 ] || targets=(.#default)
max=${FIX_HASH_MAX_ATTEMPTS:-5}
# "crate-name" = "sha256-..." entries (cargoLock.outputHashes for git dependencies) are dependency hashes too.
# Searched: flake.nix and every nix/*.nix (fetch and package expressions such as nix/package.nix).
nix_files=(flake.nix $(find nix -name '*.nix' 2>/dev/null | sort))
keys='"[^"]+"|outputHash|npmDepsHash|vendorHash|cargoHash|pnpmDepsHash|yarnOfflineCacheHash'
if [ -f "$SYNC_CONFIG" ] && [ "$(jq -r '.kind // ""' "$SYNC_CONFIG")" = none ]; then keys="$keys|hash"; fi

for attempt in $(seq 1 "$max"); do
  failed=""
  for t in "${targets[@]}"; do
    log=$(mktemp)
    if nix build "$t" --accept-flake-config --no-link >"$log" 2>&1; then rm -f "$log"; continue; fi
    failed=$t
    mapfile -t pairs < <(awk '/^[[:space:]]*specified:/ {s=$2} /^[[:space:]]*got:/ {if (s != "") {print s " " $2; s=""}}' "$log")
    if [ "${#pairs[@]}" -eq 0 ]; then tail -n 40 "$log" >&2; rm -f "$log"; echo "fix-stale-hashes: $t failed without a hash mismatch" >&2; exit 1; fi
    rm -f "$log"
    for p in "${pairs[@]}"; do
      old=${p% *}; new=${p#* }; eold=${old//+/\\+}  # base64 hashes: only '+' is a regex metachar
      hit=""
      for f in "${nix_files[@]}"; do
        if grep -qE "^[[:space:]]*($keys)[[:space:]]*=[[:space:]]*\"$eold\"" "$f"; then hit=$f; break; fi
      done
      if [ -z "$hit" ]; then
        echo "fix-stale-hashes: stale hash $old is not a dependency-hash line in ${nix_files[*]}; refusing to rewrite" >&2; exit 1
      fi
      sed -i -E "s#^([[:space:]]*($keys)[[:space:]]*=[[:space:]]*\")$eold(\")#\1$new\3#" "$hit"
      echo "fix-stale-hashes: $old -> $new ($hit)"
    done
    break
  done
  [ -n "$failed" ] || { echo "fix-stale-hashes: build ok (attempt $attempt)"; exit 0; }
done
echo "fix-stale-hashes: still failing after $max attempts" >&2; exit 1
