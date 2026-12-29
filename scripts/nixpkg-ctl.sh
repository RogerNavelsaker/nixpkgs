#!/usr/bin/env bash
# Unified lifecycle CLI for meta-flake and child nixpkg-* repositories.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT_DIR=$(cd "$SCRIPT_DIR/.." && pwd)

DRY_RUN=false
AUTO_YES=false
if [ "${CI:-}" = "true" ] || [ "${NON_INTERACTIVE:-}" = "1" ]; then
  AUTO_YES=true
fi
OWNER="RogerNavelsaker"

usage() {
  cat <<'EOF'
Usage: scripts/nixpkg-ctl.sh [global-flags] <subcommand> [options]

Global flags:
  --dry-run          Print planned actions without mutating local files or GitHub state
  --yes, -y          Skip interactive confirmation prompts (auto-enabled when CI=true or NON_INTERACTIVE=1)
  --owner <owner>    GitHub owner/org (default: RogerNavelsaker)
  -h, --help         Show this help

Subcommands:
  add <name>             Create/scaffold a nixpkg-<name> repo and wire it into nixpkgs
  disable <name>         Exclude nixpkg-<name> from meta-flake and drop from index/flake.nix
  enable <name>          Remove nixpkg-<name> from exclude list and optionally enable/sync
  remove <name>          Remove nixpkg-<name> from index/flake.nix and archive or exclude
  sync-templates         Sync CI/sync/refresh workflows across nixpkg-* repos (alias: migrate)
EOF
}

log() {
  printf '%s\n' "$*"
}

warn() {
  printf 'WARN: %s\n' "$*" >&2
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

run_cmd() {
  if [ "$DRY_RUN" = true ]; then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi
  "$@"
}

confirm() {
  local prompt=$1
  if [ "$DRY_RUN" = true ] || [ "$AUTO_YES" = true ]; then
    return 0
  fi
  printf '%s [y/N] ' "$prompt"
  local reply=""
  read -r reply || true
  case "$reply" in
    y|Y|yes|YES) return 0 ;;
    *) die "aborted by user" ;;
  esac
}

normalize_name() {
  local raw=$1
  raw=${raw#nixpkg-}
  [ -n "$raw" ] || die "package name cannot be empty"
  printf '%s' "$raw"
}

calc_minute() {
  local repo_full=$1
  printf '%s' "$(( $(printf '%s' "$repo_full" | cksum | cut -d' ' -f1) % 60 ))"
}

exclude_file() {
  printf '%s/scripts/meta-flake-exclude.txt' "$ROOT_DIR"
}

add_to_exclude() {
  local pkg_repo=$1
  local reason=${2:-}
  local file
  file=$(exclude_file)
  if [ -f "$file" ] && grep -qxF "$pkg_repo" "$file"; then
    log "$pkg_repo already in scripts/meta-flake-exclude.txt"
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    log "[dry-run] append $pkg_repo (reason: ${reason:-none}) to $file"
    return 0
  fi
  touch "$file"
  if [ -n "$reason" ]; then
    printf '# %s: %s\n%s\n' "$pkg_repo" "$reason" "$pkg_repo" >> "$file"
  else
    printf '%s\n' "$pkg_repo" >> "$file"
  fi
  log "added $pkg_repo to scripts/meta-flake-exclude.txt"
}

remove_from_exclude() {
  local pkg_repo=$1
  local file
  file=$(exclude_file)
  [ -f "$file" ] || return 0
  if ! grep -qxF "$pkg_repo" "$file"; then
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    log "[dry-run] remove $pkg_repo from $file"
    return 0
  fi
  local tmp
  tmp=$(mktemp)
  awk -v target="$pkg_repo" '
    $0 == target { next }
    $0 ~ ("^# " target ": ") { next }
    { print }
  ' "$file" > "$tmp"
  mv "$tmp" "$file"
  log "removed $pkg_repo from scripts/meta-flake-exclude.txt"
}

remove_from_index() {
  local short_name=$1
  local f changed=false
  for f in "$ROOT_DIR"/index/*.json; do
    [ -f "$f" ] || continue
    if jq -e --arg k "$short_name" 'has($k)' "$f" >/dev/null 2>&1; then
      if [ "$DRY_RUN" = true ]; then
        log "[dry-run] remove $short_name from $f"
      else
        local tmp
        tmp=$(mktemp)
        jq -S --arg k "$short_name" 'del(.[$k])' "$f" > "$tmp"
        mv "$tmp" "$f"
        log "removed $short_name from $f"
      fi
      changed=true
    fi
  done
  if [ "$changed" = false ]; then
    log "$short_name not present in index/*.json"
  fi
}

remove_from_flake_nix() {
  local pkg_repo=$1
  local flake="$ROOT_DIR/flake.nix"
  [ -f "$flake" ] || return 0
  if ! grep -qE "^    ${pkg_repo}\.(url|inputs\.[a-z0-9-]+\.follows) " "$flake"; then
    return 0
  fi
  if [ "$DRY_RUN" = true ]; then
    log "[dry-run] remove $pkg_repo input from flake.nix and relock"
    return 0
  fi
  local tmp
  tmp=$(mktemp)
  grep -vE "^    ${pkg_repo}\.(url|inputs\.[a-z0-9-]+\.follows) " "$flake" > "$tmp"
  mv "$tmp" "$flake"
  log "removed $pkg_repo from flake.nix"
  (cd "$ROOT_DIR" && nix flake lock --accept-flake-config)
}

cmd_add() {
  local name="" kind="none" upstream="" description="" local_dir="" visibility="public"
  local no_github=false no_push=false no_local=false

  while [ $# -gt 0 ]; do
    case "$1" in
      --kind) kind=${2:?missing --kind}; shift 2 ;;
      --upstream) upstream=${2:?missing --upstream}; shift 2 ;;
      --description) description=${2:?missing --description}; shift 2 ;;
      --local-dir) local_dir=${2:?missing --local-dir}; shift 2 ;;
      --visibility) visibility=${2:?missing --visibility}; shift 2 ;;
      --no-github) no_github=true; shift ;;
      --no-push) no_push=true; shift ;;
      --no-local) no_local=true; shift ;;
      -h|--help)
        echo "Usage: nixpkg-ctl.sh add <name> [--kind <kind>] [--upstream <upstream>] [--description <desc>] [--local-dir <path>] [--visibility <public|private>] [--no-github] [--no-push] [--no-local]"
        return 0
        ;;
      -*) die "unknown option for add: $1" ;;
      *)
        [ -z "$name" ] || die "unexpected argument: $1"
        name=$1; shift
        ;;
    esac
  done
  [ -n "$name" ] || die "add requires <name>"

  case "$kind" in
    git-tag|github-release|npm|pypi|git-head|url-binary|none) ;;
    *) die "invalid --kind: $kind" ;;
  esac
  case "$visibility" in
    public|private) ;;
    *) die "invalid --visibility: $visibility" ;;
  esac

  local short pkg_repo gh_repo
  short=$(normalize_name "$name")
  pkg_repo="nixpkg-$short"
  gh_repo="$OWNER/$pkg_repo"

  confirm "Create/scaffold $gh_repo (kind=$kind, visibility=$visibility)?"

  local workdir="" cleanup_workdir=false
  if [ -n "$local_dir" ]; then
    workdir=$local_dir
  elif [ "$no_local" = true ] || [ "${CI:-}" = "true" ]; then
    workdir=$(mktemp -d)
    cleanup_workdir=true
  else
    workdir="$PWD/$pkg_repo"
  fi

  if [ "$no_github" = false ]; then
    if [ "$DRY_RUN" = true ]; then
      log "[dry-run] ensure GitHub repo $gh_repo exists (visibility=$visibility)"
    else
      if ! gh repo view "$gh_repo" >/dev/null 2>&1; then
        local create_args=("$gh_repo" "--$visibility")
        if [ -n "$description" ]; then
          create_args+=(--description "$description")
        fi
        gh repo create "${create_args[@]}"
      fi
    fi
  fi

  if [ "$DRY_RUN" = true ]; then
    log "[dry-run] prepare local checkout at $workdir"
    log "[dry-run] scaffold .nixpkg-sync.json (kind=$kind, upstream=$upstream), workflows, and flake.nix if missing"
  else
    if [ ! -d "$workdir/.git" ] && [ ! -f "$workdir/.git" ]; then
      if [ "$no_github" = false ] && gh repo view "$gh_repo" >/dev/null 2>&1; then
        if ! gh repo clone "$gh_repo" "$workdir" 2>/dev/null; then
          mkdir -p "$workdir"
          git -C "$workdir" init -b main
          git -C "$workdir" remote add origin "https://github.com/$gh_repo.git"
        fi
      else
        mkdir -p "$workdir"
        git -C "$workdir" init -b main
      fi
    fi

    if [ ! -f "$workdir/.nixpkg-sync.json" ]; then
      jq -n \
        --arg kind "$kind" \
        --arg upstream "$upstream" \
        '{
          kind: $kind,
          upstream: $upstream,
          tag_regex: "^v[0-9]+\\.[0-9]+\\.[0-9]+$",
          tag_prefix: "v",
          version_file: "nix/package-manifest.json",
          version_jq: ".package.version",
          pinned_paths: [],
          sync_script: ""
        }' > "$workdir/.nixpkg-sync.json"
    fi

    "$ROOT_DIR/ci/migrate-repo.sh" "$workdir"

    if [ ! -f "$workdir/flake.nix" ]; then
      cat > "$workdir/flake.nix" <<EOF
{
  description = "Nix package for $short";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = { self, nixpkgs }: {
    packages.x86_64-linux.default = nixpkgs.legacyPackages.x86_64-linux.hello;
  };
}
EOF
    fi
  fi

  if [ "$no_github" = false ]; then
    local secret_name
    for secret_name in CACHIX_AUTH_TOKEN META_FLAKE_DISPATCH_TOKEN; do
      if [ -n "${!secret_name:-}" ]; then
        if [ "$DRY_RUN" = true ]; then
          log "[dry-run] gh secret set $secret_name -R $gh_repo"
        else
          printf '%s' "${!secret_name}" | gh secret set "$secret_name" -R "$gh_repo"
        fi
      else
        warn "$secret_name not set in environment; skipping secret upload for $gh_repo"
      fi
    done
  fi

  remove_from_exclude "$pkg_repo"

  if [ "$no_push" = false ] && [ "$no_github" = false ]; then
    if [ "$DRY_RUN" = true ]; then
      log "[dry-run] git -C $workdir add -A && commit && push && gh workflow run ci.yml -R $gh_repo"
    else
      git -C "$workdir" add -A
      if ! git -C "$workdir" diff --cached --quiet; then
        git -C "$workdir" commit -m "chore: scaffold nixpkg-$short"
        git -C "$workdir" push -u origin HEAD
      fi
      gh workflow run ci.yml -R "$gh_repo" || warn "failed to trigger ci.yml on $gh_repo"
    fi
  fi

  if [ "$cleanup_workdir" = true ] && [ "$DRY_RUN" = false ]; then
    rm -rf "$workdir"
  fi
}

set_child_meta_flake() {
  local pkg_repo=$1 val=$2
  local gh_repo="$OWNER/$pkg_repo"
  if [ "$DRY_RUN" = true ]; then
    log "[dry-run] set meta_flake=$val in $gh_repo/.nixpkg-sync.json"
    return 0
  fi

  local local_dir="$ROOT_DIR/../$pkg_repo"
  local cfg="$local_dir/.nixpkg-sync.json"
  if [ -d "$local_dir/.git" ] && [ -f "$cfg" ]; then
    local tmp
    tmp=$(mktemp)
    jq --argjson v "$val" '. + {meta_flake: $v}' "$cfg" >"$tmp" && mv "$tmp" "$cfg"
    if ! git -C "$local_dir" diff --quiet -- .nixpkg-sync.json; then
      git -C "$local_dir" add .nixpkg-sync.json
      git -C "$local_dir" commit -m "chore: set meta_flake=$val in .nixpkg-sync.json"
      git -C "$local_dir" push
      log "updated $cfg (meta_flake=$val)"
    else
      log "$cfg already has meta_flake=$val"
    fi
    return 0
  fi

  local tmpdir
  tmpdir=$(mktemp -d)
  if ! gh repo clone "$gh_repo" "$tmpdir/repo" -- --depth=1 >/dev/null 2>&1; then
    rm -rf "$tmpdir"
    die "failed to clone $gh_repo"
  fi
  cfg="$tmpdir/repo/.nixpkg-sync.json"
  if [ ! -f "$cfg" ]; then
    rm -rf "$tmpdir"
    log "WARN: $gh_repo has no .nixpkg-sync.json; skipping opt-out update"
    return 0
  fi
  jq --argjson v "$val" '. + {meta_flake: $v}' "$cfg" >"$tmpdir/cfg.json" && mv "$tmpdir/cfg.json" "$cfg"
  if git -C "$tmpdir/repo" diff --quiet -- .nixpkg-sync.json; then
    rm -rf "$tmpdir"
    log "$gh_repo/.nixpkg-sync.json already has meta_flake=$val"
    return 0
  fi
  local branch="chore/meta-flake-$val"
  git -C "$tmpdir/repo" checkout -b "$branch" >/dev/null 2>&1
  git -C "$tmpdir/repo" add .nixpkg-sync.json
  git -C "$tmpdir/repo" commit -m "chore: set meta_flake=$val in .nixpkg-sync.json" >/dev/null
  git -C "$tmpdir/repo" push -u origin "$branch" >/dev/null
  gh pr create -R "$gh_repo" --head "$branch" \
    --title "chore: set meta_flake=$val in .nixpkg-sync.json" \
    --body "Automated update via \`nixpkg-ctl.sh\`." >/dev/null
  rm -rf "$tmpdir"
  log "opened PR on $gh_repo setting meta_flake=$val"
}

cmd_disable() {
  local name="" reason="" disable_workflows=false opt_out=false opt_out_only=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --reason) reason=${2:?missing --reason}; shift 2 ;;
      --disable-workflows) disable_workflows=true; shift ;;
      --opt-out) opt_out=true; shift ;;
      --opt-out-only) opt_out=true; opt_out_only=true; shift ;;
      -h|--help)
        echo "Usage: nixpkg-ctl.sh disable <name> [--reason <text>] [--disable-workflows] [--opt-out] [--opt-out-only]"
        return 0
        ;;
      -*) die "unknown option for disable: $1" ;;
      *)
        [ -z "$name" ] || die "unexpected argument: $1"
        name=$1; shift
        ;;
    esac
  done
  [ -n "$name" ] || die "disable requires <name>"

  local short pkg_repo gh_repo
  short=$(normalize_name "$name")
  pkg_repo="nixpkg-$short"
  gh_repo="$OWNER/$pkg_repo"

  confirm "Disable $pkg_repo in meta-flake?"

  if [ "$opt_out_only" != true ]; then
    add_to_exclude "$pkg_repo" "$reason"
  fi
  if [ "$opt_out" = true ]; then
    set_child_meta_flake "$pkg_repo" false
  fi
  remove_from_index "$short"
  remove_from_flake_nix "$pkg_repo"

  if [ "$disable_workflows" = true ]; then
    if [ "$DRY_RUN" = true ]; then
      log "[dry-run] disable workflows on $gh_repo"
    else
      local wf
      for wf in ci.yml sync-upstream.yml refresh-lock.yml; do
        gh workflow disable "$wf" -R "$gh_repo" 2>/dev/null || true
      done
    fi
  fi
}

cmd_enable() {
  local name="" enable_workflows=false trigger_ci=false sync_index=false opt_out=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --enable-workflows) enable_workflows=true; shift ;;
      --trigger-ci) trigger_ci=true; shift ;;
      --sync-index) sync_index=true; shift ;;
      --opt-out) opt_out=true; shift ;;
      -h|--help)
        echo "Usage: nixpkg-ctl.sh enable <name> [--enable-workflows] [--trigger-ci] [--sync-index] [--opt-out]"
        return 0
        ;;
      -*) die "unknown option for enable: $1" ;;
      *)
        [ -z "$name" ] || die "unexpected argument: $1"
        name=$1; shift
        ;;
    esac
  done
  [ -n "$name" ] || die "enable requires <name>"

  local short pkg_repo gh_repo
  short=$(normalize_name "$name")
  pkg_repo="nixpkg-$short"
  gh_repo="$OWNER/$pkg_repo"

  confirm "Enable $pkg_repo in meta-flake?"

  remove_from_exclude "$pkg_repo"
  if [ "$opt_out" = true ]; then
    set_child_meta_flake "$pkg_repo" true
  fi

  if [ "$enable_workflows" = true ]; then
    if [ "$DRY_RUN" = true ]; then
      log "[dry-run] enable workflows on $gh_repo"
    else
      local wf
      for wf in ci.yml sync-upstream.yml refresh-lock.yml; do
        gh workflow enable "$wf" -R "$gh_repo" 2>/dev/null || true
      done
    fi
  fi

  if [ "$trigger_ci" = true ]; then
    run_cmd gh workflow run ci.yml -R "$gh_repo"
  fi

  if [ "$sync_index" = true ]; then
    run_cmd "$ROOT_DIR/scripts/build-store-index.sh"
  fi
}

cmd_remove() {
  local name="" archive=false reason="" keep_exclude=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --archive) archive=true; shift ;;
      --reason) reason=${2:?missing --reason}; shift 2 ;;
      --keep-exclude) keep_exclude=true; shift ;;
      -h|--help)
        echo "Usage: nixpkg-ctl.sh remove <name> [--archive] [--reason <text>] [--keep-exclude]"
        return 0
        ;;
      -*) die "unknown option for remove: $1" ;;
      *)
        [ -z "$name" ] || die "unexpected argument: $1"
        name=$1; shift
        ;;
    esac
  done
  [ -n "$name" ] || die "remove requires <name>"

  local short pkg_repo gh_repo
  short=$(normalize_name "$name")
  pkg_repo="nixpkg-$short"
  gh_repo="$OWNER/$pkg_repo"

  confirm "Remove $pkg_repo (archive=$archive)?"

  remove_from_index "$short"
  remove_from_flake_nix "$pkg_repo"

  if [ "$archive" = true ]; then
    run_cmd gh repo archive "$gh_repo" --yes
    if [ "$keep_exclude" = false ]; then
      remove_from_exclude "$pkg_repo"
    fi
  else
    add_to_exclude "$pkg_repo" "$reason"
  fi
}

sync_remote_repo() {
  local gh_repo=$1
  if [ "$DRY_RUN" = true ]; then
    log "[dry-run] clone $gh_repo, run ci/migrate-repo.sh, commit/push PR if changed"
    return 0
  fi
  local tmp
  tmp=$(mktemp -d)
  if ! gh repo clone "$gh_repo" "$tmp/repo" >/dev/null 2>&1; then
    warn "failed to clone $gh_repo"
    rm -rf "$tmp"
    return 1
  fi
  "$ROOT_DIR/ci/migrate-repo.sh" "$tmp/repo"
  if [ -n "$(git -C "$tmp/repo" status --porcelain)" ]; then
    local branch="chore/sync-templates"
    git -C "$tmp/repo" checkout -b "$branch"
    git -C "$tmp/repo" add -A
    git -C "$tmp/repo" commit -m "chore: sync ci templates"
    git -C "$tmp/repo" push -u origin "$branch"
    gh pr create --repo "$gh_repo" --head "$branch" --title "chore: sync ci templates" --body "Automated template sync via nixpkg-ctl.sh." || true
  else
    log "$gh_repo: templates already up to date"
  fi
  rm -rf "$tmp"
}

cmd_sync_templates() {
  local all=false remote=false
  local repos=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --all) all=true; shift ;;
      --repo) repos+=("${2:?missing --repo}"); shift 2 ;;
      --remote) remote=true; shift ;;
      -h|--help)
        echo "Usage: nixpkg-ctl.sh sync-templates [--all] [--repo <name-or-path>]... [--remote]"
        return 0
        ;;
      -*) die "unknown option for sync-templates: $1" ;;
      *) repos+=("$1"); shift ;;
    esac
  done

  if [ "$all" = true ]; then
    if [ "$remote" = true ]; then
      while IFS= read -r r; do
        [ -n "$r" ] && repos+=("$r")
      done < <(gh repo list "$OWNER" --limit 200 --json name,isArchived --jq '.[] | select(.isArchived == false and (.name | startswith("nixpkg-"))) | .name')
    else
      local d
      for d in "$ROOT_DIR"/nixpkg-*; do
        [ -d "$d" ] && repos+=("$d")
      done
    fi
  fi

  [ "${#repos[@]}" -gt 0 ] || die "sync-templates requires --all or --repo <name-or-path>"
  confirm "Sync templates for ${#repos[@]} repo(s) (remote=$remote)?"

  local target
  for target in "${repos[@]}"; do
    if [ "$remote" = true ]; then
      local short pkg_repo
      short=$(normalize_name "$target")
      pkg_repo="nixpkg-$short"
      sync_remote_repo "$OWNER/$pkg_repo"
    else
      local path="$target"
      if [ ! -d "$path" ]; then
        local short
        short=$(normalize_name "$target")
        path="$ROOT_DIR/nixpkg-$short"
      fi
      [ -d "$path" ] || die "local repo path not found: $target"
      if [ "$DRY_RUN" = true ]; then
        log "[dry-run] $ROOT_DIR/ci/migrate-repo.sh $path"
      else
        "$ROOT_DIR/ci/migrate-repo.sh" "$path"
      fi
    fi
  done
}

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) DRY_RUN=true; shift ;;
      --yes|-y) AUTO_YES=true; shift ;;
      --owner) OWNER=${2:?missing --owner}; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      --) shift; break ;;
      -*) die "unknown global flag: $1" ;;
      *) break ;;
    esac
  done

  [ $# -gt 0 ] || { usage; exit 1; }
  local subcmd=$1
  shift

  case "$subcmd" in
    add) cmd_add "$@" ;;
    disable) cmd_disable "$@" ;;
    enable) cmd_enable "$@" ;;
    remove) cmd_remove "$@" ;;
    sync-templates|migrate) cmd_sync_templates "$@" ;;
    *) die "unknown subcommand: $subcmd" ;;
  esac
}

main "$@"
