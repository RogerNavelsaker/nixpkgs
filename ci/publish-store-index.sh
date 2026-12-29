#!/usr/bin/env bash
# Publish a store-index manifest as asset <system>.json on the repo's `store-index` release
# (created if missing, overwritten if present). Validates the manifest first.
# Usage: ci/publish-store-index.sh <manifest.json>
# Env (required): REPO (owner/name), GH_TOKEN (for gh). Optional: TAG (store-index)
set -euo pipefail

manifest=${1:?usage: publish-store-index.sh <manifest.json>}
: "${REPO:?REPO required}"
TAG=${TAG:-store-index}
SYNC_CONFIG=${SYNC_CONFIG:-.nixpkg-sync.json}

if [ -f "$SYNC_CONFIG" ] && jq -e '.meta_flake == false' "$SYNC_CONFIG" >/dev/null 2>&1; then
  echo "publish-store-index: skipping publish ($SYNC_CONFIG has meta_flake=false)" >&2
  exit 0
fi

jq -e '(.system | type == "string" and length > 0) and (.rev | type == "string" and length > 0)
  and (.outputs | type == "object" and length > 0 and all(.[]; startswith("/nix/store/")))' "$manifest" >/dev/null \
  || { echo "publish-store-index: invalid manifest $manifest" >&2; exit 1; }
system=$(jq -r .system "$manifest")

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp "$manifest" "$stage/$system.json"

if ! gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
  # A sibling matrix job may create it first; only fail if it still doesn't exist.
  gh release create "$TAG" -R "$REPO" --prerelease --latest=false \
    --title "Store index" \
    --notes "Machine-generated per-system store-path manifests (see RogerNavelsaker/nixpkgs). Do not edit." >/dev/null 2>&1 \
    || gh release view "$TAG" -R "$REPO" >/dev/null
fi
gh release upload "$TAG" "$stage/$system.json" -R "$REPO" --clobber
echo "publish-store-index: uploaded $system.json to $REPO@$TAG" >&2
