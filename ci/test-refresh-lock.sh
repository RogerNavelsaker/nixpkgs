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
mk pinned '{}' nixpkgs
jq '.nodes.n_nixpkgs={original:{owner:"NixOS",repo:"nixpkgs",ref:"02c087f3fe673c9e317f206a627cb6b910336dbe",type:"github"}}' "$ROOT/pinned/flake.lock" > "$ROOT/pinned.tmp" && mv "$ROOT/pinned.tmp" "$ROOT/pinned/flake.lock"
out=$(run pinned noop 2>&1); if grep -q "input 'nixpkgs' is pinned by rev" <<<"$out"; then echo "ok    rev-pinned input warns"; else echo "NOTOK rev-pinned input warns"; nfail=1; fi
mk branch '{}' nixpkgs
jq '.nodes.n_nixpkgs={original:{owner:"NixOS",repo:"nixpkgs",ref:"nixos-unstable",type:"github"}}' "$ROOT/branch/flake.lock" > "$ROOT/branch.tmp" && mv "$ROOT/branch.tmp" "$ROOT/branch/flake.lock"
out=$(run branch noop 2>&1); if grep -q "pinned by rev" <<<"$out"; then echo "NOTOK branch input must not warn"; nfail=1; else echo "ok    branch input does not warn"; fi
W="$HERE/../.github/workflows"
for f in reusable-sync-upstream reusable-refresh-lock; do
  if grep -q "gh workflow run ci.yml --ref" "$W/$f.yml" && grep -q "changed == .true.\|lock_changed == .true." "$W/$f.yml"; then echo "ok    $f dispatches ci.yml after push"; else echo "NOTOK $f dispatches ci.yml after push"; nfail=1; fi
done
if grep -q "actions: write" "$W/reusable-refresh-lock.yml"; then echo "ok    refresh workflow grants actions: write"; else echo "NOTOK refresh actions: write"; nfail=1; fi
if grep -q "^  workflow_dispatch:" "$HERE/templates/ci.yml"; then echo "ok    ci template has workflow_dispatch"; else echo "NOTOK ci template workflow_dispatch"; nfail=1; fi
if ! grep -q "^permissions:" "$W/reusable-sync-upstream.yml"; then echo "ok    sync reusable inherits caller permissions"; else echo "NOTOK sync reusable must inherit caller permissions"; nfail=1; fi
exit $nfail
