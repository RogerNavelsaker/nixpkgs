#!/usr/bin/env bash
# Assemble index/<system>.json from each active nixpkg-* repo's `store-index` release assets.
# Deterministic (sorted keys, one entry per package). Existing entries are kept when a
# repo's manifest cannot be fetched or is invalid (stale-keep); entries for repos no longer
# active are dropped. Rewrites a file only if its content changed.
#
# Env: OWNER (RogerNavelsaker), SYSTEMS (space list, default the 4 nix systems),
#      STORE_INDEX_REPOS (space list of repo names; default: gh repo list minus exclude file),
#      INCLUDE_PRIVATE=1, TAG (store-index), INDEX_DIR (index), STRICT=1 (exit 1 if any fetch failed)
# Output: summary line(s) on stdout; GITHUB_OUTPUT gets `changed=true|false` and `summary=...`.
set -euo pipefail
cd "$(dirname "$0")/.."

OWNER=${OWNER:-RogerNavelsaker}
TAG=${TAG:-store-index}
INDEX_DIR=${INDEX_DIR:-index}
SYSTEMS=${SYSTEMS:-"x86_64-linux aarch64-linux x86_64-darwin aarch64-darwin"}
EXCLUDE_FILE=scripts/meta-flake-exclude.txt

if [ -n "${STORE_INDEX_REPOS:-}" ]; then
  repos=$(printf '%s\n' $STORE_INDEX_REPOS | sort -u)
else
  repos=$(gh repo list "$OWNER" --limit 500 --json name,isArchived,visibility \
    --jq '.[] | select(.name | startswith("nixpkg-")) | select(.isArchived | not) | select(.visibility == "PUBLIC" or env.INCLUDE_PRIVATE == "1") | .name' | sort)
  # shellcheck source=scripts/lib-meta-exclude.sh
  source scripts/lib-meta-exclude.sh
  repos=$(printf '%s\n' "$repos" | filter_meta_flake_repos "$OWNER" "$EXCLUDE_FILE")
fi
[ -n "$repos" ] || { echo "no nixpkg-* repos found" >&2; exit 1; }

mkdir -p "$INDEX_DIR"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0
changed_list=()

valid_manifest() { # <file> <system>
  jq -e --arg s "$2" '.system == $s and (.rev | type == "string" and length > 0) and (.repo | type == "string")
    and (.name | type == "string" and length > 0)
    and (.outputs | type == "object" and length > 0 and all(.[]; type == "string" and startswith("/nix/store/")))' "$1" >/dev/null 2>&1
}

for system in $SYSTEMS; do
  target="$INDEX_DIR/$system.json"
  old='{}'; [ -f "$target" ] && old=$(cat "$target")
  entries="$work/$system.entries"; : >"$entries"   # lines: <name>\t<compact json>
  for repo in $repos; do
    name=${repo#nixpkg-}
    f="$work/$repo.$system.json"
    if gh release download "$TAG" -R "$OWNER/$repo" -p "$system.json" -O "$f" --clobber >/dev/null 2>&1 \
       && valid_manifest "$f" "$system"; then
      printf '%s\t%s\n' "$name" "$(jq -cS . "$f")" >>"$entries"
    else
      prev=$(jq -cS --arg n "$name" '.[$n] // empty' <<<"$old")
      if [ -n "$prev" ]; then
        printf '%s\t%s\n' "$name" "$prev" >>"$entries"
        echo "stale-keep: $repo $system (fetch failed or invalid manifest)"
        failures=$((failures + 1))
      else
        echo "absent: $repo has no $system manifest"
      fi
    fi
  done
  new=$(jq -S -n -R '[inputs | split("\t") | {key: .[0], value: (.[1] | fromjson)}] | from_entries' <"$entries")
  if [ ! -f "$target" ] || [ "$(jq -S . <<<"$old")" != "$new" ]; then
    printf '%s\n' "$new" >"$target.tmp" && mv "$target.tmp" "$target"
    changed_list+=("$system")
    echo "updated: $target ($(jq 'length' <<<"$new") packages)"
  else
    echo "unchanged: $target"
  fi
done

if [ "${#changed_list[@]}" -gt 0 ]; then changed=true; else changed=false; fi
summary="store index ${changed_list[*]:-unchanged}"
echo "summary: $summary; fetch failures: $failures"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  { echo "changed=$changed"; echo "summary=$summary"; } >>"$GITHUB_OUTPUT"
fi
[ "${STRICT:-0}" != 1 ] || [ "$failures" = 0 ]
