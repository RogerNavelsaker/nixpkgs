#!/usr/bin/env bash
# Bump a git-head pin to upstream HEAD. Run from the repo root (reads .nixpkg-sync.json).
# Rewrites in version_file: the `rev = "<sha>"` line, the `hash = "sha256-..."` of the same fetch (within 2
# lines), and the `-<short rev>` suffix of the `version = "..."` line. Copies copy_from_upstream[] paths from the
# new HEAD (e.g. "nix/Cargo.lock"). Dependency hashes (cargoLock.outputHashes, cargoHash, ...) are left to
# fix-stale-hashes.sh during the build. Fails without touching version_file if any step cannot be done.
# Config: upstream = https://github.com/OWNER/REPO[.git]; version_file; version_grep capturing a 40-hex rev.
# Env: SYNC_GIT_HEAD_ARCHIVE_BASE overrides https://github.com (offline tests only).
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$(git rev-parse --show-toplevel)"
. "$HERE/lib.sh"
die() { echo "sync-git-head: $*" >&2; exit 1; }

upstream=$(cfg upstream); file=$(cfg version_file)
[ -n "$upstream" ] || die "upstream unset in $SYNC_CONFIG"
[ -f "$file" ] || die "version_file $file not found"
old=$(read_version || true)
[[ "$old" =~ ^[0-9a-f]{40}$ ]] || die "pinned rev unreadable from $file (version_grep must capture a 40-hex rev; got '$old')"

head=$(git ls-remote "$upstream" HEAD | awk 'NR==1 {print $1}')
[[ "$head" =~ ^[0-9a-f]{40}$ ]] || die "could not resolve HEAD of $upstream"
if [ "$head" = "$old" ]; then echo "sync-git-head: $file already at upstream HEAD ${head:0:12}"; exit 0; fi

repo_path=$(sed -E 's#^https://github.com/##; s#/?\.git$##; s#/$##' <<<"$upstream")
[[ "$repo_path" =~ ^[^/]+/[^/]+$ ]] || die "upstream must be https://github.com/OWNER/REPO (got $upstream)"
url="${SYNC_GIT_HEAD_ARCHIVE_BASE:-https://github.com}/$repo_path/archive/$head.tar.gz"
hash=$(nix store prefetch-file --unpack --json --hash-type sha256 "$url" | jq -r '.hash // empty')
[[ "$hash" == sha256-* ]] || die "prefetch of $url gave no sha256 hash"

# Stage upstream files before touching version_file, so a failed copy leaves the pin unchanged.
mapfile -t copies < <(cfg_list copy_from_upstream)
if [ "${#copies[@]}" -gt 0 ]; then
  scratch=$(mktemp -d "${XDG_CACHE_HOME:-$HOME/.cache}/sync-git-head.XXXXXX")
  trap 'rm -rf "$scratch"' EXIT
  git -C "$scratch" init -q
  git -C "$scratch" -c protocol.file.allow=always fetch -q --depth 1 "$upstream" "$head" || die "fetch of $upstream $head failed"
  for p in "${copies[@]}"; do
    git -C "$scratch" show "FETCH_HEAD:$p" >"$scratch/staged" || die "$p missing at upstream $head"
    mkdir -p "$(dirname "$p")"; cat "$scratch/staged" >"$p"
    echo "sync-git-head: copied $p from ${head:0:12}"
  done
fi

tmp=$(mktemp)
if ! awk -v old="$old" -v new="$head" -v hash="$hash" -v os="${old:0:8}" -v ns="${head:0:8}" '
  BEGIN { pending = 0; revs = 0; hashes = 0 }
  {
    line = $0
    if (!revs && index(line, "rev = \"" old "\"")) { sub(old, new, line); revs++; pending = 2 }
    else if (pending > 0 && line ~ /^[[:space:]]*hash = "sha256-/) { sub(/"sha256-[^"]*"/, "\"" hash "\"", line); hashes++; pending = 0 }
    else if (pending > 0) pending--
    if (line ~ /^[[:space:]]*version = "/ && index(line, "-" os)) sub("-" os, "-" ns, line)
    print line
  }
  END { if (revs != 1 || hashes != 1) exit 3 }
' "$file" >"$tmp"; then
  rm -f "$tmp"; die "$file: expected one 'rev = \"$old\"' followed within 2 lines by a 'hash = \"sha256-...\"' line"
fi
cat "$tmp" >"$file"; rm -f "$tmp"
echo "sync-git-head: $file rev ${old:0:12} -> ${head:0:12}, hash -> $hash"
echo "sync-git-head: dependency hashes (cargoLock.outputHashes, cargoHash, ...) are rewritten by fix-stale-hashes.sh at build time"
