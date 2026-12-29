#!/usr/bin/env bash
# Offline tests for ci/store-manifest.sh, ci/publish-store-index.sh, scripts/build-store-index.sh
# and nix/mk-fake-derivation.nix. nix and gh are replaced by shims; no network.
# Usage: ci/test-store-index.sh [scratch-dir]
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$HERE/.." && pwd)
ROOT=${1:-$HOME/.cache/nixpkg-store-index-tests}; rm -rf "$ROOT"; mkdir -p "$ROOT/bin" "$ROOT/remote" "$ROOT/published"
nfail=0
ok() { echo "ok    $1"; }
notok() { echo "NOTOK $1"; shift; [ $# -eq 0 ] || printf '      %s\n' "$@"; nfail=1; }
check() { # check <label> <command...>
  local label=$1; shift
  if "$@" >/dev/null 2>&1; then ok "$label"; else notok "$label"; fi
}

# ---- shims -------------------------------------------------------------
cat_shim() { printf '%s\n' "$2" >"$ROOT/bin/$1"; chmod +x "$ROOT/bin/$1"; }
cat_shim nix '#!/usr/bin/env bash
# env: SHIM_BUILD_FAIL=1, SHIM_MISSING=<path substring not in cache>, SHIM_OUTPUTS=<json object>
case "$1" in
  build) [ "${SHIM_BUILD_FAIL:-0}" = 1 ] && exit 1
         echo "[{\"drvPath\":\"/nix/store/x.drv\",\"outputs\":${SHIM_OUTPUTS:-{\"out\":\"/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-pkg-1.2.3\"\}}}]" ;;
  path-info) p=${@: -1}; [ -n "${SHIM_MISSING:-}" ] && [[ $p == *$SHIM_MISSING* ]] && exit 1; echo "$p" ;;
  eval) case "$*" in
          *.version*) printf 1.2.3 ;;
          *.pname*) exit 1 ;;
          *.meta*) echo "{\"mainProgram\":\"pkg\",\"description\":null}" ;;
        esac ;;
  *) exit 2 ;;
esac'
cat_shim gh '#!/usr/bin/env bash
# release download|view|create|upload backed by $SHIM_REMOTE/<repo>/<file> and $SHIM_PUBLISHED/<repo>/<file>
[ "$1" = release ] || exit 2
sub=$2; shift 2
repo= file= out= pos=()
while [ $# -gt 0 ]; do case $1 in
  -R) repo=${2##*/}; shift 2 ;; -p) file=$2; shift 2 ;; -O) out=$2; shift 2 ;;
  --clobber|--prerelease) shift ;; --latest=*) shift ;; --title|--notes) shift 2 ;; *) pos+=("$1"); shift ;; esac; done
case $sub in
  download) [ -f "$SHIM_REMOTE/$repo/$file" ] || exit 1; cp "$SHIM_REMOTE/$repo/$file" "$out" ;;
  view) [ -d "$SHIM_PUBLISHED/$repo" ] || exit 1 ;;
  create) mkdir -p "$SHIM_PUBLISHED/$repo" ;;
  upload) [ -d "$SHIM_PUBLISHED/$repo" ] || exit 1; cp "${pos[1]}" "$SHIM_PUBLISHED/$repo/$(basename "${pos[1]}")" ;;
  *) exit 2 ;;
esac'
export PATH="$ROOT/bin:$PATH" SHIM_REMOTE="$ROOT/remote" SHIM_PUBLISHED="$ROOT/published"
export VERIFY_TRIES=1 VERIFY_SLEEP=0

# ---- 1. manifest generation ---------------------------------------------
M=$ROOT/m1.json
SYSTEM=x86_64-linux REPO=RogerNavelsaker/nixpkg-foo REV=abc123 OUT_FILE=$M BUILT_AT=1700000000 bash "$HERE/store-manifest.sh" 2>"$ROOT/m1.err"
if [ "$(jq -cS . "$M" 2>/dev/null)" = '{"attr":"default","built_at":1700000000,"meta":{"mainProgram":"pkg"},"name":"foo","outputs":{"out":"/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-pkg-1.2.3"},"pname":"foo","repo":"RogerNavelsaker/nixpkg-foo","rev":"abc123","system":"x86_64-linux","version":"1.2.3"}' ]; then
  ok "manifest: fields (name, attr, system, version, repo, rev, outputs)"; else notok "manifest: fields" "$(cat "$M" 2>&1)"; fi
SYSTEM=x86_64-linux REPO=RogerNavelsaker/nixpkg-foo REV=abc123 OUT_FILE=$ROOT/m1b.json BUILT_AT=1700000000 bash "$HERE/store-manifest.sh" 2>/dev/null
cmp -s "$M" "$ROOT/m1b.json" && ok "manifest: deterministic" || notok "manifest: deterministic"
SHIM_OUTPUTS='{"out":"/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-pkg-1.2.3","dev":"/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-pkg-dev"}' SYSTEM=x86_64-linux REPO=RogerNavelsaker/nixpkg-foo REV=abc123 OUT_FILE=$ROOT/m1c.json bash "$HERE/store-manifest.sh" 2>/dev/null
[ "$(jq -r '.outputs | keys | join(",")' "$ROOT/m1c.json" 2>/dev/null)" = "dev,out" ] && ok "manifest: multiple outputs" || notok "manifest: multiple outputs"
grep -q 'TOKEN' "$ROOT/m1.err" && notok "manifest: log leaks token word" || ok "manifest: log has no token"

# pinning: only with PIN_NAME + token; keep-revisions 1; failure non-fatal
cat_shim cachix '#!/usr/bin/env bash
echo "$*" >>"$SHIM_CACHIX_LOG"
[ "$1" = pin ] && [ "${SHIM_PIN_FAIL:-0}" = 1 ] && exit 1
exit 0'
export SHIM_CACHIX_LOG="$ROOT/cachix.log"
pinrun() { : >"$SHIM_CACHIX_LOG"; "$@" SYSTEM=x86_64-linux REPO=RogerNavelsaker/nixpkg-foo REV=abc OUT_FILE=$ROOT/mp.json bash "$HERE/store-manifest.sh" 2>"$ROOT/mp.err"; }
pinrun env CACHIX_AUTH_TOKEN=t PIN_NAME=nixpkg-foo-x86_64-linux
grep -qx 'pin rogernavelsaker nixpkg-foo-x86_64-linux /nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-pkg-1.2.3 --keep-revisions 1' "$SHIM_CACHIX_LOG" && ok "pin: primary output, keep-revisions 1" || notok "pin: command" "$(cat "$SHIM_CACHIX_LOG")"
pinrun env CACHIX_AUTH_TOKEN=t
grep -q '^pin' "$SHIM_CACHIX_LOG" && notok "pin: must not pin without PIN_NAME" || ok "pin: skipped without PIN_NAME (PR runs)"
pinrun env PIN_NAME=nixpkg-foo-x86_64-linux
grep -q '^pin' "$SHIM_CACHIX_LOG" && notok "pin: must not pin without token" || ok "pin: skipped without token"
pinrun env CACHIX_AUTH_TOKEN=t PIN_NAME=n SHIM_PIN_FAIL=1; rc=$?
{ [ "$rc" = 0 ] && [ -s "$ROOT/mp.json" ] && grep -q 'WARNING cachix pin' "$ROOT/mp.err"; } && ok "pin: failure is non-fatal, warns" || notok "pin: failure handling (rc=$rc)"
rm -f "$ROOT/bin/cachix"

# build failure writes nothing
rm -f "$ROOT/m2.json"
SHIM_BUILD_FAIL=1 SYSTEM=x86_64-linux REPO=RogerNavelsaker/nixpkg-foo REV=abc OUT_FILE=$ROOT/m2.json bash "$HERE/store-manifest.sh" 2>/dev/null; rc=$?
{ [ "$rc" != 0 ] && [ ! -e "$ROOT/m2.json" ]; } && ok "manifest: build failure -> no file, rc!=0" || notok "manifest: build failure (rc=$rc)"
# output missing from cache writes nothing
rm -f "$ROOT/m3.json"
SHIM_MISSING=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa SYSTEM=x86_64-linux REPO=RogerNavelsaker/nixpkg-foo REV=abc OUT_FILE=$ROOT/m3.json bash "$HERE/store-manifest.sh" 2>"$ROOT/m3.err"; rc=$?
{ [ "$rc" != 0 ] && [ ! -e "$ROOT/m3.json" ] && grep -q 'not found in' "$ROOT/m3.err"; } && ok "manifest: output not in cache -> no file, rc!=0" || notok "manifest: not-in-cache (rc=$rc)"

# ---- 2. publish ---------------------------------------------------------
REPO=RogerNavelsaker/nixpkg-foo bash "$HERE/publish-store-index.sh" "$M" 2>/dev/null
[ "$(jq -r .rev "$ROOT/published/nixpkg-foo/x86_64-linux.json" 2>/dev/null)" = abc123 ] && ok "publish: release created, asset <system>.json" || notok "publish: first upload"
jq '.rev = "def456"' "$M" >"$ROOT/m4.json"
REPO=RogerNavelsaker/nixpkg-foo bash "$HERE/publish-store-index.sh" "$ROOT/m4.json" 2>/dev/null
[ "$(jq -r .rev "$ROOT/published/nixpkg-foo/x86_64-linux.json")" = def456 ] && ok "publish: overwrites existing asset" || notok "publish: overwrite"
echo '{"system":"x86_64-linux","rev":"r","outputs":{}}' >"$ROOT/bad.json"
REPO=RogerNavelsaker/nixpkg-foo bash "$HERE/publish-store-index.sh" "$ROOT/bad.json" 2>/dev/null; rc=$?
{ [ "$rc" != 0 ] && [ "$(jq -r .rev "$ROOT/published/nixpkg-foo/x86_64-linux.json")" = def456 ]; } && ok "publish: invalid manifest rejected, previous kept" || notok "publish: invalid manifest"

# ---- 3. index assembly --------------------------------------------------
mkman() { # mkman <repo> <system> <rev> [out]
  mkdir -p "$ROOT/remote/$1"
  jq -S -n --arg n "${1#nixpkg-}" --arg s "$2" --arg r "$3" --arg o "${4:-/nix/store/$3-$1}" --arg repo "RogerNavelsaker/$1" \
    '{name:$n,pname:$n,attr:"default",system:$s,version:"1",repo:$repo,rev:$r,built_at:1,outputs:{out:$o},meta:{}}' >"$ROOT/remote/$1/$2.json"
}
A=$ROOT/idx-a; mkdir -p "$A"
mkman nixpkg-alpha x86_64-linux r1; mkman nixpkg-alpha aarch64-linux r1b
mkman nixpkg-beta  x86_64-linux r2                      # beta: missing aarch64-linux
run_index() { (cd "$REPO_ROOT" && INDEX_DIR=$1 SYSTEMS="x86_64-linux aarch64-linux" STORE_INDEX_REPOS="$2" bash scripts/build-store-index.sh 2>&1); }
out=$(run_index "$A" "nixpkg-alpha nixpkg-beta")
[ "$(jq -r 'keys | join(",")' "$A/x86_64-linux.json")" = "alpha,beta" ] && ok "index: x86_64 has both packages" || notok "index: x86_64" "$out"
[ "$(jq -r 'keys | join(",")' "$A/aarch64-linux.json")" = "alpha" ] && grep -q 'absent: nixpkg-beta has no aarch64-linux' <<<"$out" \
  && ok "index: missing system omitted, no error" || notok "index: missing system" "$out"
cp "$A/x86_64-linux.json" "$ROOT/first.json"
out2=$(run_index "$A" "nixpkg-beta nixpkg-alpha")      # different order
cmp -s "$ROOT/first.json" "$A/x86_64-linux.json" && grep -q 'unchanged: .*x86_64-linux' <<<"$out2" && ok "index: deterministic + unchanged on rerun" || notok "index: rerun" "$out2"
grep -q 'summary: store index unchanged' <<<"$out2" && ok "index: no-change summary (no commit needed)" || notok "index: no-change summary"
GH_OUT=$ROOT/gh_output; : >"$GH_OUT"
mkman nixpkg-alpha x86_64-linux r9
(cd "$REPO_ROOT" && GITHUB_OUTPUT=$GH_OUT INDEX_DIR=$A SYSTEMS="x86_64-linux aarch64-linux" STORE_INDEX_REPOS="nixpkg-alpha nixpkg-beta" bash scripts/build-store-index.sh >/dev/null 2>&1)
{ [ "$(jq -r .alpha.rev "$A/x86_64-linux.json")" = r9 ] && grep -q '^changed=true' "$GH_OUT"; } && ok "index: picks up new rev, changed=true" || notok "index: new rev"

# ---- 4. stale-keep on failure -------------------------------------------
rm -f "$ROOT/remote/nixpkg-alpha/x86_64-linux.json"      # fetch now fails for alpha
echo 'not json' >"$ROOT/remote/nixpkg-beta/x86_64-linux.json"   # invalid manifest for beta
out=$(run_index "$A" "nixpkg-alpha nixpkg-beta")
{ [ "$(jq -r .alpha.rev "$A/x86_64-linux.json")" = r9 ] && [ "$(jq -r .beta.rev "$A/x86_64-linux.json")" = r2 ]; } \
  && grep -q 'stale-keep: nixpkg-alpha x86_64-linux' <<<"$out" && ok "index: failed/invalid fetch keeps previous entry" || notok "index: stale-keep" "$out"
(cd "$REPO_ROOT" && STRICT=1 INDEX_DIR=$A SYSTEMS=x86_64-linux STORE_INDEX_REPOS="nixpkg-alpha" bash scripts/build-store-index.sh >/dev/null 2>&1); rc=$?
[ "$rc" != 0 ] && ok "index: STRICT=1 fails on fetch failure" || notok "index: STRICT"
# repo dropped from active list is dropped from index
run_index "$A" "nixpkg-alpha" >/dev/null
[ "$(jq -r 'keys | join(",")' "$A/x86_64-linux.json")" = "alpha" ] && ok "index: inactive repo removed" || notok "index: removal"
# fresh repo with no manifest and no prior entry is just absent
out=$(run_index "$ROOT/idx-b" "nixpkg-nomanifest")
[ "$(jq -c . "$ROOT/idx-b/x86_64-linux.json")" = '{}' ] && ok "index: repo without manifest -> empty index" || notok "index: empty" "$out"

# ---- 5. fake derivation -------------------------------------------------
if command -v nix-instantiate >/dev/null; then
  ENTRY='{ name = "foo"; pname = "foo"; version = "1"; system = "x86_64-linux"; meta.mainProgram = "foo"; outputs = { out = "/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-foo-1"; dev = "/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-foo-dev"; }; }'
  EXPR="let d = import $REPO_ROOT/nix/mk-fake-derivation.nix { path = [ \"nixpkgs\" \"x86_64-linux\" \"foo\" ]; original = throw \"lazy\"; } $ENTRY; in"
  r=$(nix-instantiate --eval --strict --json --expr "$EXPR { out = d.outPath; ctx = builtins.attrNames (builtins.getContext d.outPath); type = d.type; outputs = d.outputs; dev = d.dev.outPath; }" 2>&1)
  [ "$(jq -cS . <<<"$r" 2>/dev/null)" = '{"ctx":["/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-foo-1"],"dev":"/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-foo-dev","out":"/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-foo-1","outputs":["dev","out"],"type":"derivation"}' ] \
    && ok "fake drv: outPath carries store-path context, outputs, type" || notok "fake drv: shape" "$r"
  nix-instantiate --eval --expr "$EXPR d.drvPath" >/dev/null 2>&1 && notok "fake drv: drvPath must throw" || ok "fake drv: drvPath throws"
  nix-instantiate --eval --expr "$EXPR builtins.typeOf d.original" >/dev/null 2>&1 && notok "fake drv: original must be the passed thunk" || ok "fake drv: original is the passed thunk (forced only on use)"
  nix-instantiate --eval --strict --expr "$EXPR builtins.length (builtins.attrNames (d.out // { })) > 5" 2>/dev/null | grep -q true && ok "fake drv: (drv.out // {}) evaluates to an attrset" || notok "fake drv: drv.out // {}"
  r=$(nix-instantiate --eval --strict --json --expr "$EXPR { t = d.out.type; n = d.dev.outputName; self = d.out.out.outPath; s = \"\${d.dev}\"; }" 2>&1)
  [ "$(jq -cS . <<<"$r" 2>/dev/null)" = '{"n":"dev","s":"/nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-foo-dev","self":"/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-foo-1","t":"derivation"}' ] \
    && ok "fake drv: per-output attrs are derivations (type, outputName, .out, string coercion)" || notok "fake drv: per-output shape" "$r"
  nix-instantiate --eval --expr "$EXPR d.out.drvPath" >/dev/null 2>&1 && notok "fake drv: output drvPath must throw" || ok "fake drv: output drvPath throws"
  r=$(nix-instantiate --eval --strict --json --expr "$EXPR let lib = (import <nixpkgs> { }).lib; in lib.getExe d.out" 2>&1) \
    && grep -q '/nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-foo-1/bin/foo' <<<"$r" && ok "fake drv: lib.getExe works" || echo "SKIP  lib.getExe (no <nixpkgs> in NIX_PATH)"
  nix-instantiate --eval --strict --expr "$EXPR d.name" 2>&1 | grep -q 'foo-1' && ok "fake drv: name" || notok "fake drv: name"
else
  echo "SKIP  fake derivation tests (nix-instantiate not found)"
fi

# ---- 6. check-meta-flake.sh (offline mode) validates index files ---------
C=$ROOT/chk; mkdir -p "$C/scripts" "$C/index"; cp "$REPO_ROOT/scripts/check-meta-flake.sh" "$C/scripts/"
echo '{ inputs = { }; }' >"$C/flake.nix"; echo '{"nodes":{}}' >"$C/flake.lock"
cp "$A/aarch64-linux.json" "$C/index/aarch64-linux.json"
(cd "$C" && git init -q -b main && git add -A)
(cd "$C" && CHECK_OFFLINE=1 bash scripts/check-meta-flake.sh >/dev/null 2>&1) && ok "check: valid index passes offline" || notok "check: valid index"
echo '{"alpha":{"system":"x86_64-linux","repo":"r","rev":"x","outputs":{"out":"/nix/store/aaa"}}}' >"$C/index/aarch64-linux.json"
(cd "$C" && CHECK_OFFLINE=1 bash scripts/check-meta-flake.sh >"$ROOT/chk.out" 2>&1); rc=$?
{ [ "$rc" != 0 ] && grep -q 'invalid store index index/aarch64-linux.json' "$ROOT/chk.out"; } && ok "check: wrong-system index entry fails" || notok "check: invalid index" "$(cat "$ROOT/chk.out")"

# ---- 7. publish-store-index.sh skips when .nixpkg-sync.json has meta_flake=false ----
printf '{"meta_flake":false}\n' >"$ROOT/optout.json"
SYNC_CONFIG="$ROOT/optout.json" REPO=RogerNavelsaker/nixpkg-foo bash "$HERE/publish-store-index.sh" "$M" >"$ROOT/optout.out" 2>&1 \
  && grep -q 'skipping publish' "$ROOT/optout.out" \
  && ok "publish: skips when meta_flake=false" || notok "publish: meta_flake=false skip" "$(cat "$ROOT/optout.out")"

exit "$nfail"
