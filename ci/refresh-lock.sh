#!/usr/bin/env bash
# Refresh flake.lock pins for shared inputs (default: nixpkgs, bun2nix). Run from the caller repo root.
# Config (.nixpkg-sync.json): "lock_refresh": false opts out; "lock_inputs": [...] overrides the input list.
# Only inputs present as root inputs of flake.lock are updated. Writes lock_changed=true|false to $GITHUB_OUTPUT.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$(git rev-parse --show-toplevel)"
. "$HERE/lib.sh"

emit() { echo "lock_changed=$1" >> "${GITHUB_OUTPUT:-/dev/null}"; }
skip() { echo "refresh-lock: skip ($1)"; emit false; exit 0; }

[ -f flake.lock ] || skip "no flake.lock"
if [ -f "$SYNC_CONFIG" ]; then
  [ "$(jq -r 'if .lock_refresh == false then "off" else "on" end' "$SYNC_CONFIG")" = on ] || skip "lock_refresh=false"
  want=$(cfg_list lock_inputs)
fi
[ -n "${want:-}" ] || want=$(printf 'nixpkgs\nbun2nix')

pinned_input() { # warn when flake.nix pins the input by rev (a lock refresh cannot move it)
  jq -e --arg i "$1" '(.nodes.root.inputs[$i] | if type == "array" then .[0] else . end) as $n | .nodes[$n].original | (.rev != null) or ((.ref // "") | test("^[0-9a-f]{40}$"))' flake.lock >/dev/null 2>&1 &&
    echo "::warning::refresh-lock: input '$1' is pinned by rev in flake.nix; refresh cannot move it (use a branch ref)" || true
}

inputs=()
while IFS= read -r i; do
  [ -n "$i" ] || continue
  if jq -e --arg i "$i" '.nodes.root.inputs | has($i)' flake.lock >/dev/null; then inputs+=("$i"); pinned_input "$i"
  else echo "refresh-lock: input '$i' not in flake.lock, ignored"; fi
done <<<"$want"
[ "${#inputs[@]}" -gt 0 ] || skip "no matching inputs"

before=$(mktemp); trap 'rm -f "$before"' EXIT
cp flake.lock "$before"
echo "refresh-lock: nix flake update ${inputs[*]}"
nix flake update "${inputs[@]}"
if cmp -s "$before" flake.lock; then echo "refresh-lock: already latest"; emit false; else echo "refresh-lock: flake.lock changed"; emit true; fi
