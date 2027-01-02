#!/usr/bin/env bash
# Verify flake.nix/flake.lock mirror the remote RogerNavelsaker/nixpkg-* repos.
# Env: OWNER, CHECK_WINDOW_HOURS (default 8), BASE_REF (PR base commit; inherited stale revisions warn), CHECK_OFFLINE=1 (local checks only).
#      INCLUDE_PRIVATE=1 (count private repos).
set -uo pipefail
cd "$(dirname "$0")/.."

OWNER="${OWNER:-RogerNavelsaker}"
WINDOW_SECONDS=$(( ${CHECK_WINDOW_HOURS:-8} * 3600 ))
fail=0
bad() { echo "FAIL: $*" >&2; fail=1; }

# local checks
grep -nE '(url *= *"|\.url *= *")path:' flake.nix | while read -r l; do echo "FAIL: path: input in flake.nix: $l" >&2; done
grep -qE '\.url *= *"path:|url *= *"path:' flake.nix && fail=1
if jq -e '[.nodes[]?.locked?.type? // empty] | any(. == "path")' flake.lock >/dev/null; then bad "flake.lock contains a path: input"; fi
links=$(git ls-files -s | awk '$1=="120000"{print $4}' | grep -vxF '.claude/skills' || true)
[ -z "$links" ] || bad "tracked symlinks: $(echo "$links" | paste -sd' ')"

# Store-index entries (and any remaining flake inputs, if present).
legacy=$(grep -oE '^    nixpkg-[a-z0-9-]+\.url' flake.nix | sed -E 's/^ +//; s/\.url$//' | sort)
for f in index/*.json; do
  [ -e "$f" ] || continue
  s=$(basename "$f" .json)
  jq -e --arg s "$s" 'type == "object" and all(to_entries[]; .value.system == $s and (.value.repo | type == "string") and (.value.rev | type == "string")
    and (.value.outputs | type == "object" and length > 0 and all(.[]; startswith("/nix/store/"))))' "$f" >/dev/null 2>&1 \
    || bad "invalid store index $f"
done
indexed=$(for f in index/*.json; do [ -e "$f" ] && jq -r 'keys[] | "nixpkg-" + .' "$f"; done | sort -u)
inputs=$(printf '%s\n%s\n' "$legacy" "$indexed" | grep -v '^$' | sort -u)

if [ "${CHECK_OFFLINE:-0}" = 1 ]; then
  echo "SKIP: remote repo list and staleness checks (CHECK_OFFLINE=1)"
  [ "$fail" = 0 ] && echo "OK (offline)"; exit "$fail"
fi

remote=$(gh repo list "$OWNER" --limit 500 --json name,isArchived,visibility \
  --jq '.[] | select(.name | startswith("nixpkg-")) | select(.isArchived | not) | select(.visibility == "PUBLIC" or env.INCLUDE_PRIVATE == "1") | .name' | sort)
[ -n "$remote" ] || { echo "FAIL: no remote nixpkg-* repos found" >&2; exit 1; }
# shellcheck source=scripts/lib-meta-exclude.sh
source scripts/lib-meta-exclude.sh
remote=$(printf '%s\n' "$remote" | filter_meta_flake_repos "$OWNER" "scripts/meta-flake-exclude.txt")

missing=$(comm -13 <(echo "$inputs") <(echo "$remote"))
stale=$(comm -23 <(echo "$inputs") <(echo "$remote"))

# Freshness is strict by default. PR callers set BASE_REF to the actual base commit;
# unchanged stale entries are reported as inherited, while changed entries remain gated.
if [[ ${BASE_REF:-} =~ ^0{40}$ ]]; then
  default_ref="refs/remotes/origin/${DEFAULT_BRANCH:-main}"
  if ! git cat-file -e "$default_ref^{commit}" 2>/dev/null; then
    bad "cannot verify freshness fallback: $default_ref is unavailable"
  else
    BASE_REF=$(git merge-base HEAD "$default_ref" 2>/dev/null || true)
    if [ -z "$BASE_REF" ]; then
      bad "cannot find freshness fallback merge-base with $default_ref"
    else
      echo "INFO: resolved zero BASE_REF to verified merge-base $BASE_REF with $default_ref"
    fi
  fi
fi
if [ -n "${BASE_REF:-}" ] && ! git cat-file -e "${BASE_REF}^{commit}" 2>/dev/null; then
  bad "BASE_REF is not available locally: $BASE_REF"
fi
base_verified=false
base_inputs=""
if [ -n "${BASE_REF:-}" ] && git cat-file -e "${BASE_REF}^{commit}" 2>/dev/null; then
  base_verified=true
  base_legacy=$(git show "$BASE_REF:flake.nix" 2>/dev/null | grep -oE '^    nixpkg-[a-z0-9-]+\.url' | sed -E 's/^ +//; s/\.url$//' || true)
  base_index=$(while IFS= read -r file; do
    git show "$BASE_REF:$file" 2>/dev/null | jq -r 'keys[] | "nixpkg-" + .' 2>/dev/null || true
  done < <(git ls-tree -r --name-only "$BASE_REF" -- index/))
  base_inputs=$(printf '%s\n%s\n' "$base_legacy" "$base_index" | grep -v '^$' | sort -u)
fi
while IFS= read -r n; do
  [ -n "$n" ] || continue
  if [ "$base_verified" = true ] && ! grep -Fxq "$n" <<<"$base_inputs"; then
    echo "WARN: inherited remote repository has no meta-flake input: $n"
  else
    bad "remote repository has no meta-flake input: $n"
  fi
done <<<"$missing"
while IFS= read -r n; do
  [ -n "$n" ] || continue
  if [ "$base_verified" = true ] && grep -Fxq "$n" <<<"$base_inputs"; then
    echo "WARN: inherited meta-flake input points to missing or archived repository: $n"
  else
    bad "meta-flake input points to missing or archived repository: $n"
  fi
done <<<"$stale"

tracked_rev() {
  local name=$1 key=${1#nixpkg-} rev="" file
  for file in index/*.json; do
    [ -f "$file" ] || continue
    rev=$(jq -r --arg k "$key" '.[$k].rev // empty' "$file" 2>/dev/null)
    [ -z "$rev" ] || break
  done
  if [ -z "$rev" ]; then
    rev=$(jq -r --arg n "$name" '.nodes[$n].locked.rev // empty' flake.lock 2>/dev/null)
  fi
  printf '%s' "$rev"
}

base_tracked_rev() {
  local name=$1 key=${1#nixpkg-} rev="" file
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    rev=$(git show "$BASE_REF:$file" 2>/dev/null | jq -r --arg k "$key" '.[$k].rev // empty' 2>/dev/null)
    [ -z "$rev" ] || break
  done < <(git ls-tree -r --name-only "$BASE_REF" -- index/)
  if [ -z "$rev" ]; then
    rev=$(git show "$BASE_REF:flake.lock" 2>/dev/null | jq -r --arg n "$name" '.nodes[$n].locked.rev // empty' 2>/dev/null)
  fi
  printf '%s' "$rev"
}

while IFS= read -r n; do
  [ -n "$n" ] || continue
  rev=$(tracked_rev "$n")
  if [ -z "$rev" ]; then
    bad "$n has no tracked revision"
    continue
  fi
  inherited=false
  if [ -n "${BASE_REF:-}" ] && [ "$(base_tracked_rev "$n")" = "$rev" ]; then
    inherited=true
  fi
  head=$(gh api "repos/$OWNER/$n/commits/HEAD" --jq '"\(.sha) \(.commit.committer.date)"' 2>/dev/null) || {
    bad "cannot read HEAD of $n"
    continue
  }
  sha=${head%% *}
  [ "$sha" = "$rev" ] && continue
  behind_by=$(gh api "repos/$OWNER/$n/compare/$sha...$rev" --jq '.behind_by' 2>/dev/null || true)
  [ "$behind_by" = 0 ] && continue
  hd=$(date -d "${head#* }" +%s) || { bad "cannot parse HEAD date for $n"; continue; }
  age=$(( $(date +%s) - hd ))
  [ "$age" -gt "$WINDOW_SECONDS" ] || continue
  if [ "$inherited" = true ]; then
    echo "WARN: inherited stale revision for $n (${rev:0:7} -> ${sha:0:7}, $(( age / 3600 ))h)"
  else
    bad "$n tracked revision lags remote HEAD, which is $(( age / 3600 ))h old (introduced by change: ${rev:0:7} -> ${sha:0:7})"
  fi
done < <(comm -12 <(echo "$inputs") <(echo "$remote"))

[ "$fail" = 0 ] && echo "OK: ${inputs:+$(echo "$inputs" | wc -l)} nixpkg-* inputs pass integrity and applicable freshness checks"
exit "$fail"
