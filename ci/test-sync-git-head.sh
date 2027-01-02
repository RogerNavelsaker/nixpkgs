#!/usr/bin/env bash
# Offline tests for ci/sync-git-head.sh and the git-head drift switch in ci/check-sync.sh.
# Upstream is a local bare repo reached through GIT_CONFIG insteadOf; nix is stubbed for prefetch.
# Usage: ci/test-sync-git-head.sh [scratch-dir]
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=${1:-${XDG_CACHE_HOME:-$HOME/.cache}/nixpkg-sync-git-head-fixtures}; rm -rf "$ROOT"; mkdir -p "$ROOT/bin"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t CHECK_OFFLINE=0
UP=$ROOT/up.git
nfail=0
ok() { echo "ok    $1"; }
notok() { echo "NOTOK $1"; [ -n "${2:-}" ] && sed 's/^/      /' <<<"$2"; nfail=1; }

# stub nix: only `nix store prefetch-file` is used by sync-git-head.sh
cat > "$ROOT/bin/nix" <<'S'
#!/usr/bin/env bash
[ "$1 $2" = "store prefetch-file" ] && { echo '{"hash":"sha256-NEWSRC="}'; exit 0; }
echo "unexpected nix $*" >&2; exit 1
S
chmod +x "$ROOT/bin/nix"

# upstream: two commits on main; C1 is what the package pins, C2 is HEAD
git init -q --bare -b main "$UP"
w=$ROOT/upwork; git init -q -b main "$w"; (cd "$w" && echo one > Cargo.lock && git add -A && git commit -qm c1)
C1=$(git -C "$w" rev-parse HEAD); (cd "$w" && echo two > Cargo.lock && git commit -qam c2)
C2=$(git -C "$w" rev-parse HEAD); git -C "$w" push -q "$UP" main
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$UP.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/example/repo.git
export PATH="$ROOT/bin:$PATH"

# mkpkg <name> [extra-config-jq] [pin-body-awk-insert]: a package repo pinned at C1 with a fetch block
mkpkg() {
  local d=$ROOT/$1; mkdir -p "$d/nix"; (cd "$d" && git init -q -b main)
  local body=${3:-}
  { echo '{ fetchFromGitHub }:'; echo 'fetchFromGitHub {'; echo '  owner = "example";'; echo '  repo = "repo";'
    echo "  rev = \"$C1\";"; [ -n "$body" ] && echo "  $body"; echo '  hash = "sha256-OLD=";'; echo '}'
    echo "version = \"0.1.0-${C1:0:8}\";"; } > "$d/nix/package.nix"
  echo "pinned" > "$d/Cargo.lock"
  mkdir -p "$d/.github/workflows"; cp "$HERE/templates/ci.yml" "$d/.github/workflows/ci.yml"
  sed 's/__MINUTE__/5/' "$HERE/templates/sync-upstream.yml" > "$d/.github/workflows/sync-upstream.yml"
  echo '{ nixConfig.extra-substituters = ["https://rogernavelsaker.cachix.org"]; }' > "$d/flake.nix"
  jq -n '{kind:"git-head",upstream:"https://github.com/example/repo.git",version_file:"nix/package.nix",version_grep:"rev = \"[0-9a-f]+\"",copy_from_upstream:["Cargo.lock"]}' | jq "${2:-.}" > "$d/.nixpkg-sync.json"
  (cd "$d" && git add -A && git commit -qm base)
}
sync() { (cd "$ROOT/$1" && bash "$HERE/sync-git-head.sh" 2>&1); }
drift() { (cd "$ROOT/$1" && bash "$HERE/check-sync.sh" 2>&1 | grep -E 'pinned rev|manifest version == latest'); }

# A: stale pin -> rev, version, hash, copied Cargo.lock move to HEAD; check-sync drift goes FAIL -> PASS
mkpkg bump
grep -q "FAIL  pinned rev $C1" <<<"$(drift bump)" && ok "stale pin fails drift check before bump" || notok "pre-bump drift" "$(drift bump)"
out=$(sync bump); rc=$?
f=$ROOT/bump/nix/package.nix
if [ "$rc" = 0 ] && grep -qF "rev = \"$C2\"" "$f" && grep -qF "version = \"0.1.0-${C2:0:8}\"" "$f" \
  && grep -qF 'hash = "sha256-NEWSRC="' "$f" && [ "$(cat "$ROOT/bump/Cargo.lock")" = two ]; then
  ok "bump rewrites rev, version, hash and copies Cargo.lock"
else notok "bump rewrites" "rc=$rc"$'\n'"$out"$'\n'"$(cat "$f")"; fi
grep -q "PASS  pinned rev == upstream HEAD" <<<"$(drift bump)" && ok "scheduled drift check passes after bump" || notok "post-bump drift" "$(drift bump)"

# B: already at HEAD is a no-op
before=$(cat "$f"); out=$(sync bump); rc=$?
if [ "$rc" = 0 ] && grep -q 'already at upstream HEAD' <<<"$out" && [ "$(cat "$f")" = "$before" ]; then ok "already-at-HEAD is a no-op"; else notok "no-op" "$out"; fi

# C: a missing copy path aborts before any file is rewritten
mkpkg missingcopy '.copy_from_upstream=["nope/Cargo.lock"]'
before=$(cat "$ROOT/missingcopy/nix/package.nix")
out=$(sync missingcopy); rc=$?
if [ "$rc" != 0 ] && [ "$(cat "$ROOT/missingcopy/nix/package.nix")" = "$before" ]; then ok "missing copy path fails without rewriting the pin"; else notok "missing copy" "rc=$rc $out"; fi

# D: a hash that does not follow the rev within 2 lines aborts
mkpkg farhash '.copy_from_upstream=[]' 'fetchSubmodules = false;
  extra = 1;'
before=$(cat "$ROOT/farhash/nix/package.nix")
out=$(sync farhash); rc=$?
if [ "$rc" != 0 ] && grep -q 'expected one' <<<"$out" && [ "$(cat "$ROOT/farhash/nix/package.nix")" = "$before" ]; then
  ok "hash not adjacent to rev fails without rewriting"
else notok "far hash" "rc=$rc $out"; fi

# E: PR-mode drift switch skips only the drift check; the scheduled default still fails the same stale pin
mkpkg stale
out=$(cd "$ROOT/stale" && CHECK_UPSTREAM_DRIFT=0 bash "$HERE/check-sync.sh" 2>&1 | grep -E 'manifest version == latest|pinned rev')
if grep -q 'SKIP  manifest version == latest upstream (CHECK_UPSTREAM_DRIFT=0' <<<"$out" && ! grep -q 'FAIL' <<<"$out"; then
  ok "CHECK_UPSTREAM_DRIFT=0 skips drift on a stale pin"; else notok "drift switch" "$out"; fi
grep -q 'FAIL  pinned rev' <<<"$(drift stale)" && ok "default drift check still fails the same stale pin" || notok "default drift" "$(drift stale)"

exit $nfail
