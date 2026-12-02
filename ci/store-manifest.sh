#!/usr/bin/env bash
# Build ATTR, push its closure to Cachix, verify every output path is served by the
# cache, then write the store-index manifest JSON to OUT_FILE.
# Writes nothing (and exits non-zero) if the build, push, or verification fails.
#
# Env (required): SYSTEM, REPO (owner/name), REV, OUT_FILE
# Env (optional): ATTR (.#default), CACHE_NAME (rogernavelsaker), CACHE_URL,
#                 CACHIX_AUTH_TOKEN (push only when set and `cachix` exists),
#                 VERIFY_TRIES (5), VERIFY_SLEEP (6), BUILT_AT (epoch, default now)
set -euo pipefail

: "${SYSTEM:?SYSTEM required}" "${REPO:?REPO required}" "${REV:?REV required}" "${OUT_FILE:?OUT_FILE required}"
ATTR=${ATTR:-.#default}
CACHE_NAME=${CACHE_NAME:-rogernavelsaker}
CACHE_URL=${CACHE_URL:-https://$CACHE_NAME.cachix.org}
VERIFY_TRIES=${VERIFY_TRIES:-5}
VERIFY_SLEEP=${VERIFY_SLEEP:-6}
BUILT_AT=${BUILT_AT:-$(date +%s)}

die() { echo "store-manifest: $*" >&2; exit 1; }

build_json=$(nix build "$ATTR" --no-link --json --accept-flake-config) || die "nix build $ATTR failed"
outputs=$(jq -ce '.[0].outputs // empty' <<<"$build_json") || die "no outputs in nix build --json"
jq -e 'length > 0 and all(.[]; type == "string" and startswith("/nix/store/"))' <<<"$outputs" >/dev/null \
  || die "unexpected outputs: $outputs"
mapfile -t paths < <(jq -r '.[]' <<<"$outputs")

# cachix-action pushes only at job end, so push explicitly before verifying.
if [ -n "${CACHIX_AUTH_TOKEN:-}" ] && command -v cachix >/dev/null; then
  cachix push "$CACHE_NAME" "${paths[@]}" >&2 || die "cachix push failed"
else
  echo "store-manifest: skipping explicit cachix push (no token or cachix CLI)" >&2
fi

for p in "${paths[@]}"; do
  ok=0
  for ((i = 1; i <= VERIFY_TRIES; i++)); do
    if nix path-info --store "$CACHE_URL" "$p" >/dev/null 2>&1; then ok=1; break; fi
    [ "$i" -eq "$VERIFY_TRIES" ] || sleep "$VERIFY_SLEEP"
  done
  [ "$ok" = 1 ] || die "output not found in $CACHE_URL: $p"
done

# Pin the primary output (closure is protected by Cachix GC); only when PIN_NAME is set
# (default-branch runs), keeping the latest revision only. Failure is logged, not fatal.
if [ -n "${PIN_NAME:-}" ] && [ -n "${CACHIX_AUTH_TOKEN:-}" ] && command -v cachix >/dev/null; then
  primary=$(jq -r '.out // .[keys[0]]' <<<"$outputs")
  cachix pin "$CACHE_NAME" "$PIN_NAME" "$primary" --keep-revisions 1 >&2 \
    && echo "store-manifest: pinned $PIN_NAME -> $primary" >&2 \
    || echo "store-manifest: WARNING cachix pin $PIN_NAME failed (token may lack pin permission)" >&2
fi

attr_eval() { nix eval --raw "$ATTR.$1" --accept-flake-config 2>/dev/null || true; }
version=$(attr_eval version)
pname=$(attr_eval pname)
meta=$(nix eval --json "$ATTR.meta" --accept-flake-config \
  --apply 'm: { mainProgram = m.mainProgram or null; description = m.description or null; }' 2>/dev/null || echo '{}')
jq -e . <<<"$meta" >/dev/null 2>&1 || meta='{}'

name=${REPO##*/}; name=${name#nixpkg-}
pname=${pname:-$name}

tmp=$(mktemp "$OUT_FILE.XXXXXX")
trap 'rm -f "$tmp"' EXIT
jq -S -n \
  --arg name "$name" --arg attr "${ATTR#*#}" --arg system "$SYSTEM" --arg version "$version" \
  --arg pname "$pname" --arg repo "$REPO" --arg rev "$REV" --argjson built_at "$BUILT_AT" \
  --argjson outputs "$outputs" --argjson meta "$meta" \
  '{name: $name, pname: $pname, attr: $attr, system: $system, version: $version, repo: $repo, rev: $rev,
    built_at: $built_at, outputs: $outputs, meta: ($meta | with_entries(select(.value != null)))}' >"$tmp"
mv "$tmp" "$OUT_FILE"
trap - EXIT
echo "store-manifest: wrote $OUT_FILE ($name $version, ${#paths[@]} output(s) verified in $CACHE_URL)" >&2
