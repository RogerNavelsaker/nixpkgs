#!/usr/bin/env bash
# Offline tests for ci/fix-stale-hashes.sh (stub nix via PATH). Usage: ci/test-fix-stale-hashes.sh [scratch-dir]
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=${1:-$HOME/.cache/nixpkg-fix-hash-fixtures}; rm -rf "$ROOT"; mkdir -p "$ROOT/bin"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
nfail=0
# stub nix build: STUB_MODE=mismatch fails until flake.nix holds the "got" hash; always = never converges; other = non-hash failure
cat > "$ROOT/bin/nix" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
case "${STUB_MODE:-}" in
  mismatch) grep -qF 'sha256-NEW+hash/AAAA=' flake.nix && exit 0
    printf 'error: hash mismatch in fixed-output derivation:\n         specified: %s\n            got:    sha256-NEW+hash/AAAA=\n' "$STUB_OLD" >&2; exit 1 ;;
  always) printf 'error: hash mismatch\n         specified: %s\n            got:    sha256-NEW+hash/AAAA=\n' "$STUB_OLD" >&2; exit 1 ;;
  other) echo 'error: builder failed' >&2; exit 1 ;;
esac
exit 0
S
chmod +x "$ROOT/bin/nix"
OLD='sha256-OLD+hash/BBBB='
mk() { # mk <name> <kind> <flake line>
  local d=$ROOT/$1; mkdir -p "$d"; (cd "$d" && git init -q -b main && jq -n --arg k "$2" '{kind:$k}' > .nixpkg-sync.json && printf '{\n  %s\n}\n' "$3" > flake.nix && git add -A && git commit -qm base)
}
t() { # t <label> <fixture> <mode> <want-rc> <want-flake-grep|->
  local rc=0; (cd "$ROOT/$2" && STUB_MODE=$3 STUB_OLD=$OLD STUB_LOG="$ROOT/$2.log" PATH="$ROOT/bin:$PATH" bash "$HERE/fix-stale-hashes.sh" >"$ROOT/$2.out" 2>&1) || rc=$?
  if [ "$rc" = "$4" ] && { [ "$5" = - ] || grep -qF "$5" "$ROOT/$2/flake.nix"; }; then echo "ok    $1"; else echo "NOTOK $1 (rc=$rc)"; sed 's/^/      /' "$ROOT/$2.out"; nfail=1; fi
}
mk dep git-tag "outputHash = \"$OLD\";";       t "stale outputHash rewritten, build converges" dep mismatch 0 'sha256-NEW+hash/AAAA='
mk src git-tag "hash = \"$OLD\";";             t "tracked-source hash never rewritten" src mismatch 1 "$OLD"
mk none none "hash = \"$OLD\";";               t "kind none plain hash rewritten" none mismatch 0 'sha256-NEW+hash/AAAA='
mk other git-tag "outputHash = \"$OLD\";";     t "non-hash failure fails fast" other other 1 -
mk loop git-tag "outputHash = \"$OLD\";";      t "bounded attempts" loop always 1 -
mk ok git-tag "outputHash = \"$OLD\";";        t "clean build is a no-op" ok pass 0 "$OLD"
exit $nfail
