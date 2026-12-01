#!/usr/bin/env bash
# Offline tests for ci/refresh-lock.sh (stub nix via PATH). Usage: ci/test-refresh-lock.sh [scratch-dir]
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=${1:-$HOME/.cache/nixpkg-refresh-lock-fixtures}; rm -rf "$ROOT"; mkdir -p "$ROOT/bin"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
nfail=0
# stub: logs args; STUB_MODE=changed rewrites flake.lock, noop leaves it
cat > "$ROOT/bin/nix" <<'S'
#!/usr/bin/env bash
echo "$*" >> "$STUB_LOG"
[ "${STUB_MODE:-noop}" = changed ] && echo '{"bumped":true}' >> flake.lock
exit 0
S
chmod +x "$ROOT/bin/nix"
mk() { # mk <name> <config-json|-> <root inputs csv|->
  local d=$ROOT/$1 inputs; mkdir -p "$d"; (cd "$d" && git init -q -b main)
  [ "$2" = - ] || echo "$2" > "$d/.nixpkg-sync.json"
  if [ "$3" != - ]; then
    inputs=$(jq -cn --arg c "$3" '$c | split(",") | map({(.): "n_" + .}) | add')
    jq -n --argjson i "$inputs" '{nodes:{root:{inputs:$i}},root:"root",version:7}' > "$d/flake.lock"
  fi
  (cd "$d" && git add -A && git commit -qm base --allow-empty)
}
run() { (cd "$ROOT/$1" && : > "$ROOT/$1.out" && STUB_MODE=$2 STUB_LOG="$ROOT/$1.log" GITHUB_OUTPUT="$ROOT/$1.out" PATH="$ROOT/bin:$PATH" bash "$HERE/refresh-lock.sh" 2>&1); }
t() { # t <label> <fixture> <mode> <expect-nix-args|-> <expect-lock_changed>
  local rc=0 args=-; run "$2" "$3" >/dev/null || rc=$?
  [ -s "$ROOT/$2.log" ] && args=$(head -n1 "$ROOT/$2.log")
  local got; got=$(grep -o 'lock_changed=.*' "$ROOT/$2.out" | tail -n1)
  if [ "$rc" = 0 ] && [ "$args" = "$4" ] && [ "$got" = "lock_changed=$5" ]; then echo "ok    $1"; else echo "NOTOK $1 (rc=$rc args='$args' out='$got')"; nfail=1; fi
}
mk changed '{"kind":"none"}' nixpkgs,bun2nix,flake-utils; t "default inputs, lock changed" changed changed "flake update nixpkgs bun2nix" true
mk noop '{}' nixpkgs,bun2nix;                              t "already latest => no diff" noop noop "flake update nixpkgs bun2nix" false
mk missing '{}' nixpkgs,flake-utils;                       t "missing input skipped" missing changed "flake update nixpkgs" true
mk none '{}' flake-utils;                                  t "no matching inputs skips" none changed - false
mk optout '{"lock_refresh":false}' nixpkgs,bun2nix;        t "lock_refresh false skips" optout changed - false
mk custom '{"lock_inputs":["flake-utils","nixpkgs"]}' nixpkgs,flake-utils; t "lock_inputs override" custom changed "flake update flake-utils nixpkgs" true
mk noconf - nixpkgs;                                       t "no .nixpkg-sync.json uses defaults" noconf noop "flake update nixpkgs" false
mk nolock '{}' -;                                          t "no flake.lock skips" nolock changed - false
exit $nfail
