#!/usr/bin/env bash
# Shared helper for filtering active nixpkg-* repos by:
#   1) central exclude file (scripts/meta-flake-exclude.txt)
#   2) per-repo .nixpkg-sync.json `"meta_flake": false` via batched gh api graphql
#
# Usage:
#   source scripts/lib-meta-exclude.sh
#   repos=$(printf '%s\n' "$repos" | filter_meta_flake_repos "$OWNER" "scripts/meta-flake-exclude.txt")

filter_meta_flake_repos() {
  local owner=${1:?owner required}
  local exclude_file=${2:-scripts/meta-flake-exclude.txt}
  local repos

  repos=$(grep -v '^$' | sort -u || true)
  [ -n "$repos" ] || return 0

  if [ -f "$exclude_file" ]; then
    repos=$(comm -23 <(printf '%s\n' "$repos") <(grep -vE '^(#|$)' "$exclude_file" | sort -u))
  fi
  [ -n "$repos" ] || return 0

  # Batched GraphQL check for HEAD:.nixpkg-sync.json `"meta_flake": false`.
  # Gracefully falls back (keeps repos) if gh is stubbed/unavailable or returns no GraphQL data.
  command -v gh >/dev/null 2>&1 || { printf '%s\n' "$repos"; return 0; }
  command -v jq >/dev/null 2>&1 || { printf '%s\n' "$repos"; return 0; }

  local opt_out=""
  local -a batch=()
  local repo
  while IFS= read -r repo; do
    [ -n "$repo" ] || continue
    batch+=("$repo")
    if [ "${#batch[@]}" -ge 50 ]; then
      opt_out+=$'\n'$(_query_meta_flake_opt_outs "$owner" "${batch[@]}")
      batch=()
    fi
  done <<< "$repos"

  if [ "${#batch[@]}" -gt 0 ]; then
    opt_out+=$'\n'$(_query_meta_flake_opt_outs "$owner" "${batch[@]}")
  fi

  opt_out=$(printf '%s\n' "$opt_out" | grep -v '^$' | sort -u || true)
  if [ -n "$opt_out" ]; then
    repos=$(comm -23 <(printf '%s\n' "$repos") <(printf '%s\n' "$opt_out"))
  fi

  printf '%s\n' "$repos"
}

_query_meta_flake_opt_outs() {
  local owner=$1
  shift
  local query="query(\$owner: String!) {"
  local i=0 repo alias
  local -a names=()
  for repo in "$@"; do
    alias="r$i"
    names+=("$repo")
    query+=" $alias: repository(owner: \$owner, name: \"$repo\") { object(expression: \"HEAD:.nixpkg-sync.json\") { ... on Blob { text } } }"
    i=$((i + 1))
  done
  query+=" }"

  local resp
  resp=$(gh api graphql -f owner="$owner" -f query="$query" 2>/dev/null || true)
  [ -n "$resp" ] || return 0
  jq -e '.data | type == "object"' >/dev/null 2>&1 <<<"$resp" || return 0

  for i in "${!names[@]}"; do
    alias="r$i"
    repo="${names[$i]}"
    local text
    text=$(jq -r --arg a "$alias" '.data[$a].object.text // empty' <<<"$resp" 2>/dev/null || true)
    [ -n "$text" ] || continue
    if jq -e '.meta_flake == false' >/dev/null 2>&1 <<<"$text"; then
      printf '%s\n' "$repo"
    fi
  done
}
