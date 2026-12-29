#!/usr/bin/env bash
# Offline regression tests for PR-base-aware freshness and hard store-index validation.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT
REPO="$ROOT/repo"
mkdir -p "$REPO/index" "$REPO/scripts" "$ROOT/bin"
cp "$HERE/../scripts/check-meta-flake.sh" "$REPO/scripts/check-meta-flake.sh"
cp "$HERE/../scripts/lib-meta-exclude.sh" "$REPO/scripts/lib-meta-exclude.sh"
cat >"$REPO/flake.nix" <<'EOF'
{
  inputs = {};
}
EOF
cat >"$REPO/flake.lock" <<'EOF'
{"nodes":{"root":{}},"root":"root","version":7}
EOF
cat >"$ROOT/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  repo) echo "$SHIM_REPOS" ;;
  api) case "$2" in */compare/*) echo "${SHIM_BEHIND_BY:-1}" ;; *) echo "$SHIM_HEAD" ;; esac ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$ROOT/bin/gh"
export PATH="$ROOT/bin:$PATH"
export OWNER=RogerNavelsaker
export SHIM_HEAD="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa 2020-01-01T00:00:00Z"
export SHIM_REPOS=nixpkg-xberg

write_entry() {
  local rev=$1 outputs=${2:-'{"out":"/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-xberg"}'}
  jq -n --arg rev "$rev" --argjson outputs "$outputs" \
    '{xberg:{system:"x86_64-linux",repo:"RogerNavelsaker/nixpkg-xberg",rev:$rev,outputs:$outputs}}' \
    >"$REPO/index/x86_64-linux.json"
}
run_check() {
  (cd "$REPO" && "$@" bash scripts/check-meta-flake.sh)
}
expect_pass() {
  local label=$1; shift
  if run_check "$@" >"$ROOT/out" 2>&1; then
    echo "ok    $label"
  else
    echo "NOTOK $label"; cat "$ROOT/out"; exit 1
  fi
}
expect_fail() {
  local label=$1 needle=$2; shift 2
  if run_check "$@" >"$ROOT/out" 2>&1; then
    echo "NOTOK $label (unexpected pass)"; cat "$ROOT/out"; exit 1
  elif ! grep -q "$needle" "$ROOT/out"; then
    echo "NOTOK $label (missing expected diagnostic: $needle)"; cat "$ROOT/out"; exit 1
  else
    echo "ok    $label"
  fi
}

cd "$REPO"
git init -q
git config user.name test
git config user.email test@example.invalid
write_entry bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
git add .
git commit -qm base
BASE=$(git rev-parse HEAD)
git branch -M main
git update-ref refs/remotes/origin/main "$BASE"
git switch -q -c feature

expect_pass 'inherited stale entry warns but passes' env BASE_REF="$BASE"
grep -q 'WARN: inherited stale revision for nixpkg-xberg' "$ROOT/out"
SHIM_REPOS="nixpkg-grist-cli
nixpkg-xberg"
expect_pass 'inherited missing remote input warns but passes' env BASE_REF="$BASE"
grep -q 'WARN: inherited remote repository has no meta-flake input: nixpkg-grist-cli' "$ROOT/out"
SHIM_REPOS=nixpkg-xberg
printf '{}\n' >"$REPO/index/x86_64-linux.json"
expect_fail 'introduced missing remote input remains hard failure' 'remote repository has no meta-flake input: nixpkg-xberg' env BASE_REF="$BASE"
write_entry bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
expect_pass 'zero before SHA uses verified default-branch merge-base' env BASE_REF=0000000000000000000000000000000000000000 DEFAULT_BRANCH=main
grep -q 'resolved zero BASE_REF to verified merge-base' "$ROOT/out"
expect_fail 'zero before SHA without verified baseline fails closed' 'cannot verify freshness fallback' env BASE_REF=0000000000000000000000000000000000000000 DEFAULT_BRANCH=missing

write_entry cccccccccccccccccccccccccccccccccccccccc
git add index/x86_64-linux.json
git commit -qm introduced-stale
expect_fail 'introduced stale revision fails PR check' 'introduced by change' env BASE_REF="$BASE"

write_entry dddddddddddddddddddddddddddddddddddddddd
git add index/x86_64-linux.json
git commit -qm pinned-ahead
expect_pass 'introduced pin ahead of remote HEAD passes' env BASE_REF="$BASE" SHIM_BEHIND_BY=0

write_entry aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
git add index/x86_64-linux.json
git commit -qm fresh-revision
expect_pass 'fresh revision passes PR check' env BASE_REF="$BASE"

write_entry bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
expect_fail 'strict mode rejects stale revision' 'tracked revision lags' env

write_entry aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa '{}'
expect_fail 'malformed index remains a hard failure' 'invalid store index' env CHECK_OFFLINE=1

# Test per-repo .nixpkg-sync.json "meta_flake": false opt-out via filter_meta_flake_repos
cat > "$ROOT/bin/gh" <<'GH'
#!/usr/bin/env bash
if [ "$1 $2" = "api graphql" ]; then
  printf '{"data":{"r0":{"object":{"text":"{\\"meta_flake\\":true}"}},"r1":{"object":{"text":"{\\"meta_flake\\":false}"}}}}\n'
  exit 0
fi
exit 0
GH
chmod +x "$ROOT/bin/gh"
source "$REPO/scripts/lib-meta-exclude.sh"
filtered=$(printf 'nixpkg-demo\nnixpkg-optedout\n' | filter_meta_flake_repos RogerNavelsaker "$REPO/nonexistent-exclude.txt")
[ "$filtered" = "nixpkg-demo" ] || { echo "FAIL: expected nixpkg-optedout to be filtered, got: $filtered" >&2; exit 1; }
echo "ok    per-repo meta_flake=false opt-out filtered"

echo 'all meta-flake freshness tests passed'
