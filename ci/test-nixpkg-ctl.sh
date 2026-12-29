#!/usr/bin/env bash
# Offline tests for scripts/nixpkg-ctl.sh and ci/migrate-repo.sh.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

ok() {
  printf 'ok    %s\n' "$*"
}

# Create stub binaries for gh and nix
BIN_DIR="$TMP_ROOT/bin"
mkdir -p "$BIN_DIR"
GH_LOG="$TMP_ROOT/gh.log"
NIX_LOG="$TMP_ROOT/nix.log"
: > "$GH_LOG"
: > "$NIX_LOG"

cat > "$BIN_DIR/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$GH_LOG"
if [ "\$1" = "repo" ] && [ "\$2" = "view" ]; then
  exit 1
fi
if [ "\$1" = "repo" ] && [ "\$2" = "clone" ]; then
  exit 1
fi
exit 0
EOF
chmod +x "$BIN_DIR/gh"

cat > "$BIN_DIR/nix" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$NIX_LOG"
exit 0
EOF
chmod +x "$BIN_DIR/nix"

export PATH="$BIN_DIR:$PATH"

# 1. Test ci/migrate-repo.sh kind=none vs kind=npm
MIGRATE_REPO="$TMP_ROOT/migrate-test"
mkdir -p "$MIGRATE_REPO/.github/workflows"
git -C "$MIGRATE_REPO" init -b main >/dev/null 2>&1
cat > "$MIGRATE_REPO/.github/workflows/sync-upstream.yml" <<'EOF'
on:
  schedule:
    - cron: "42 */6 * * *"
EOF
"$ROOT_DIR/ci/migrate-repo.sh" "$MIGRATE_REPO" >/dev/null
[ -f "$MIGRATE_REPO/.github/workflows/refresh-lock.yml" ] || fail "migrate-repo should create refresh-lock.yml for kind=none"
[ ! -f "$MIGRATE_REPO/.github/workflows/sync-upstream.yml" ] || fail "migrate-repo should remove sync-upstream.yml for kind=none"
grep -qF 'cron: "42 5 * * 1"' "$MIGRATE_REPO/.github/workflows/refresh-lock.yml" || fail "migrate-repo should preserve cron minute 42"
ok "migrate-repo: kind=none uses refresh-lock.yml and preserves cron minute"

jq '.kind = "npm"' "$MIGRATE_REPO/.nixpkg-sync.json" > "$MIGRATE_REPO/.nixpkg-sync.json.tmp"
mv "$MIGRATE_REPO/.nixpkg-sync.json.tmp" "$MIGRATE_REPO/.nixpkg-sync.json"
"$ROOT_DIR/ci/migrate-repo.sh" "$MIGRATE_REPO" >/dev/null
[ -f "$MIGRATE_REPO/.github/workflows/sync-upstream.yml" ] || fail "migrate-repo should create sync-upstream.yml for kind=npm"
[ ! -f "$MIGRATE_REPO/.github/workflows/refresh-lock.yml" ] || fail "migrate-repo should remove refresh-lock.yml for kind=npm"
grep -qF 'cron: "42 */6 * * *"' "$MIGRATE_REPO/.github/workflows/sync-upstream.yml" || fail "migrate-repo should preserve cron minute 42 when switching to sync-upstream.yml"
ok "migrate-repo: kind=npm uses sync-upstream.yml and removes refresh-lock.yml"

# Create an isolated copy of nixpkgs repo structure for nixpkg-ctl tests
WS="$TMP_ROOT/nixpkgs"
mkdir -p "$WS/scripts" "$WS/ci/templates" "$WS/index"
cp "$ROOT_DIR/scripts/nixpkg-ctl.sh" "$WS/scripts/nixpkg-ctl.sh"
cp "$ROOT_DIR/ci/migrate-repo.sh" "$WS/ci/migrate-repo.sh"
cp "$ROOT_DIR"/ci/templates/* "$WS/ci/templates/"
printf '# exclude\n' > "$WS/scripts/meta-flake-exclude.txt"
printf '{"demo":{"rev":"abc"},"keep":{"rev":"def"}}\n' > "$WS/index/x86_64-linux.json"
cat > "$WS/flake.nix" <<'EOF'
{
  inputs = {
    nixpkg-demo.url = "github:RogerNavelsaker/nixpkg-demo";
    nixpkg-keep.url = "github:RogerNavelsaker/nixpkg-keep";
  };
  outputs = { ... }: { };
}
EOF

# 2. Test --dry-run does not mutate files
"$WS/scripts/nixpkg-ctl.sh" --dry-run --yes disable demo --reason "testing" >/dev/null
! grep -qxF "nixpkg-demo" "$WS/scripts/meta-flake-exclude.txt" || fail "dry-run must not modify meta-flake-exclude.txt"
jq -e 'has("demo")' "$WS/index/x86_64-linux.json" >/dev/null || fail "dry-run must not modify index/x86_64-linux.json"
grep -q "nixpkg-demo.url" "$WS/flake.nix" || fail "dry-run must not modify flake.nix"
ok "nixpkg-ctl: --dry-run makes no mutations"

# 3. Test disable (and idempotency)
"$WS/scripts/nixpkg-ctl.sh" --yes disable demo --reason "broken" >/dev/null
grep -qxF "nixpkg-demo" "$WS/scripts/meta-flake-exclude.txt" || fail "disable should add nixpkg-demo to exclude"
! jq -e 'has("demo")' "$WS/index/x86_64-linux.json" >/dev/null || fail "disable should remove demo from index"
jq -e 'has("keep")' "$WS/index/x86_64-linux.json" >/dev/null || fail "disable should preserve other index entries"
! grep -q "nixpkg-demo.url" "$WS/flake.nix" || fail "disable should remove nixpkg-demo from flake.nix"
grep -q "nixpkg-keep.url" "$WS/flake.nix" || fail "disable should preserve nixpkg-keep in flake.nix"
"$WS/scripts/nixpkg-ctl.sh" --yes disable demo --reason "broken" >/dev/null
[ "$(grep -cxF "nixpkg-demo" "$WS/scripts/meta-flake-exclude.txt")" -eq 1 ] || fail "disable should be idempotent"
ok "nixpkg-ctl: disable updates exclude, index, flake.nix idempotently"

# 4. Test enable
"$WS/scripts/nixpkg-ctl.sh" --yes enable demo --enable-workflows --trigger-ci >/dev/null
! grep -qxF "nixpkg-demo" "$WS/scripts/meta-flake-exclude.txt" || fail "enable should remove nixpkg-demo from exclude"
grep -q "workflow enable ci.yml -R RogerNavelsaker/nixpkg-demo" "$GH_LOG" || fail "enable --enable-workflows should call gh workflow enable"
grep -q "workflow run ci.yml -R RogerNavelsaker/nixpkg-demo" "$GH_LOG" || fail "enable --trigger-ci should call gh workflow run"
ok "nixpkg-ctl: enable removes from exclude and triggers workflows"

# 5. Test add
ADD_DIR="$TMP_ROOT/nixpkg-newpkg"
CACHIX_AUTH_TOKEN="tok1" META_FLAKE_DISPATCH_TOKEN="tok2" \
  "$WS/scripts/nixpkg-ctl.sh" --yes add newpkg --kind npm --upstream "@acme/newpkg" --local-dir "$ADD_DIR" --no-push >/dev/null
[ -f "$ADD_DIR/.nixpkg-sync.json" ] || fail "add should create .nixpkg-sync.json"
[ "$(jq -r '.kind' "$ADD_DIR/.nixpkg-sync.json")" = "npm" ] || fail "add should set kind=npm"
[ "$(jq -r '.upstream' "$ADD_DIR/.nixpkg-sync.json")" = "@acme/newpkg" ] || fail "add should set upstream"
[ -f "$ADD_DIR/.github/workflows/sync-upstream.yml" ] || fail "add with kind=npm should create sync-upstream.yml"
[ -f "$ADD_DIR/flake.nix" ] || fail "add should create flake.nix"
grep -q "repo create RogerNavelsaker/nixpkg-newpkg --public" "$GH_LOG" || fail "add should call gh repo create"
grep -q "secret set CACHIX_AUTH_TOKEN -R RogerNavelsaker/nixpkg-newpkg" "$GH_LOG" || fail "add should set CACHIX_AUTH_TOKEN"
ok "nixpkg-ctl: add scaffolds repo, workflows, and secrets"

# 6. Test remove (without --archive, then with --archive)
printf '{"demo":{"rev":"abc"}}\n' > "$WS/index/x86_64-linux.json"
"$WS/scripts/nixpkg-ctl.sh" --yes remove demo --reason "deprecated" >/dev/null
! jq -e 'has("demo")' "$WS/index/x86_64-linux.json" >/dev/null || fail "remove should drop demo from index"
grep -qxF "nixpkg-demo" "$WS/scripts/meta-flake-exclude.txt" || fail "remove without --archive should add to exclude"

"$WS/scripts/nixpkg-ctl.sh" --yes remove demo --archive >/dev/null
grep -q "repo archive RogerNavelsaker/nixpkg-demo --yes" "$GH_LOG" || fail "remove --archive should call gh repo archive"
! grep -qxF "nixpkg-demo" "$WS/scripts/meta-flake-exclude.txt" || fail "remove --archive should remove from exclude"
ok "nixpkg-ctl: remove handles exclude and --archive"

# 7. Test sync-templates
"$WS/scripts/nixpkg-ctl.sh" --yes sync-templates --repo "$ADD_DIR" >/dev/null
[ -f "$ADD_DIR/.github/workflows/ci.yml" ] || fail "sync-templates should ensure ci.yml exists"
ok "nixpkg-ctl: sync-templates updates local repo"

# 8. Test disable --opt-out-only and enable --opt-out with --dry-run
"$WS/scripts/nixpkg-ctl.sh" --dry-run --yes disable demo --opt-out-only >/dev/null
! grep -qxF "nixpkg-demo" "$WS/scripts/meta-flake-exclude.txt" || fail "disable --opt-out-only must not add to exclude"
"$WS/scripts/nixpkg-ctl.sh" --dry-run --yes enable demo --opt-out >/dev/null
ok "nixpkg-ctl: disable --opt-out-only and enable --opt-out work with --dry-run"

echo "all nixpkg-ctl tests passed"
