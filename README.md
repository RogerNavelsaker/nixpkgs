# nixpkgs

Meta-flake for all `RogerNavelsaker/nixpkg-*` package repositories.

Each `nixpkg-*` package lives in its own independent Git repository and is composed here as a single consumable flake (`inputs.roger-navelsaker.nixpkgs.${system}.<pkg>`), with Cachix store-path indexing (`index/<system>.json`) and shared reusable CI/sync workflows (`.github/workflows/reusable-*.yml`). Repositories excluded from distribution or archived are omitted.

## Package outputs
The public output is a flat set of first-party packages, named after their package repositories:

```sh
nix build .#nixpkgs.x86_64-linux.browser-cli
nix build .#nixpkgs.x86_64-linux.mulch
nix build .#nixpkgs.x86_64-linux.seeds
nix build .#nixpkgs.x86_64-linux.canopy
nix build .#nixpkgs.x86_64-linux.scion
nix build .#nixpkgs.x86_64-linux.espalier
nix build .#nixpkgs.x86_64-linux.truffle
nix build .#nixpkgs.x86_64-linux.mycelium
nix build .#nixpkgs.x86_64-linux.terrarium
nix build .#nixpkgs.x86_64-linux.grist-cli
nix run .#grist-cli
nix build .#packages.x86_64-linux.grist-community-image
```

Consumers can select individual packages with `inputs.roger-navelsaker.nixpkgs.${system}.browser-cli`. Each package output is selected lazily; evaluating one attribute does not traverse other package outputs. There is no legacy `packageSets` compatibility alias.


This flake aggregates Nix packages and the Grist Community OCI image. Grist is supported on `x86_64-linux` only; the Community image is a separate output from the runnable CLI.

Inspect the aggregate with:

```sh
nix flake show
nix flake check
```

`flake.lock` pins the shared Nixpkgs revision and each package input revision. Individual repositories remain independently buildable with their own lockfiles.

## Store-path index

Packages are served as fake derivations from `index/<system>.json`, built from each repo's `store-index` release asset and substitutable from `rogernavelsaker.cachix.org`. The seven suite packages (seeds, mulch, canopy, scion, espalier, truffle, and mycelium) are indexed for `x86_64-linux`; other systems appear only when their repositories publish matching store-index assets. See [docs/store-index.md](docs/store-index.md). The `nixpkg-*` flake inputs below remain only as a fallback until rollout completes.

## Repository conventions

- Package repositories remain independent Git repositories with `main` as their packaging branch.
- Keep package flakes reproducible; use this aggregate for shared-input composition and namespaced package outputs.
- Checkout repositories as siblings under `RogerNavelsaker/`; do not symlink them into this meta-repo.
- Keep packaging concerns separate from upstream source forks and runtime/source repos.
- Prefer stable `sync:source` workflows in individual package repos.

## Related Repositories

- [common](https://github.com/RogerNavelsaker/common) for shared `den` / toolchain definitions
- [home](https://github.com/RogerNavelsaker/home) for workspace coordination and agent guides

## Remote-only sync

Inputs are `github:RogerNavelsaker/nixpkg-*` only: no `path:` inputs and no tracked symlinks to local folders. `scripts/meta-flake-exclude.txt` lists repos skipped on purpose (private, archived, or broken); private repos are excluded by default because Nix cannot fetch them without a token. Individual child repos can also opt out by setting `"meta_flake": false` in their `.nixpkg-sync.json` (default `true` when absent), which skips `store-index` release publishing, `nixpkg-updated` dispatches, and meta-flake inclusion. Use `scripts/nixpkg-ctl.sh disable <name> --opt-out` (or `--opt-out-only`) and `enable <name> --opt-out` to manage this.

- `scripts/check-meta-flake.sh` fails on missing/stale inputs, `path:` inputs, tracked symlinks, or lock revs older than the remote HEAD by more than `CHECK_WINDOW_HOURS` (default 24). `CHECK_OFFLINE=1` skips the remote checks.
- `.github/workflows/sync-meta-flake.yml` runs every 6 hours (`17 */6 * * *`), on `workflow_dispatch`, and on `repository_dispatch` type `nixpkg-updated`; it commits `flake.nix`/`flake.lock`/`index/*.json` to the default branch. Secret needed: `CACHIX_AUTH_TOKEN`.
- `.github/workflows/ci.yml` runs the check script and `nix flake check` on push and PR.

### Notifying this repo from a nixpkg-* repo

`reusable-sync-upstream.yml` dispatches `nixpkg-updated` here after each sync commit, when the caller has `META_FLAKE_DISPATCH_TOKEN`; otherwise it skips the dispatch. The secret (PAT with `contents: write` on `RogerNavelsaker/nixpkgs`) is set on all 62 `nixpkg-*` repos, and dispatch is live. The 6-hour cron is the fallback.

A repo that does not call the reusable workflow can add this as the last step of its own sync workflow:

```yaml
      - uses: peter-evans/repository-dispatch@v3
        with:
          token: ${{ secrets.META_FLAKE_DISPATCH_TOKEN }}
          repository: RogerNavelsaker/nixpkgs
          event-type: nixpkg-updated
          client-payload: '{"repo": "${{ github.event.repository.name }}"}'
```

The cron schedule picks up any update a dispatch misses, within six hours.

## Consuming the meta-flake

Add the aggregate as a devenv input in the consumer's `devenv.yaml`:

```yaml
inputs:
  roger-navelsaker:
    url: github:RogerNavelsaker/nixpkgs
```

Select a package as `inputs.roger-navelsaker.nixpkgs.${system}` (for example `inputs.roger-navelsaker.nixpkgs.${system}.browser-cli`). Refresh the locked revision with `devenv update roger-navelsaker`.

## Central CI and sync framework

Every `nixpkg-*` repo calls reusable workflows from this repo instead of carrying its own copy.

- `.github/workflows/reusable-ci.yml`: checks out the caller (full history), installs Nix, sets up Cachix `rogernavelsaker`, runs `ci/check-sync.sh`, `nix flake check`, `nix build .#default`, then `nix build` for the optional `build_targets` input (space-separated flake attributes such as `.#caveman-image .#caveman-cli`; empty skips the step).
- `.github/workflows/reusable-sync-upstream.yml`: runs the caller's sync step (`ci/sync-update.sh`), builds `.#default` first, commits `chore: sync upstream <version>` to the default branch only when the build passes, runs `ci/check-sync.sh` (a stale version fails the run), then dispatches `nixpkg-updated` here when `META_FLAKE_DISPATCH_TOKEN` exists (otherwise skips).
- `ci/check-sync.sh` reads the caller's `.nixpkg-sync.json`: `kind` (`git-tag|github-release|npm|pypi|git-head|url-binary|none`), `upstream` (git URL, `owner/repo`, npm or pypi name), `tag_regex`, `tag_prefix`, `version_file` with `version_jq` or `version_grep`, `pinned_paths[]`, optional `pinned_flake_regex`, `sync_script`, `cachix_name`, `sync_workflow`. Kind `none` keeps the structural checks, skips version checks, and skips the sync-workflow checks (no `sync-upstream.yml` needed). `CHECK_OFFLINE=1` skips network checks; `BASE_REF` enables bump-on-change.
- `ci/sync-git-head.sh` is the default sync for `kind: git-head` when no `sync_script` is set (`sync-update.sh` dispatches it before the `nix-update` fallback, which cannot bump git-head pins). It moves `version_file` to upstream HEAD: the `rev = "<sha>"` line (captured by `version_grep`, 40 hex), the `hash = "sha256-..."` within 2 lines after it (prefetched from `https://github.com/OWNER/REPO/archive/<sha>.tar.gz`), and the `-<short rev>` suffix of `version = "..."`. `copy_from_upstream[]` lists repo-relative files copied from the new HEAD (e.g. `Cargo.lock`). Dependency hashes (`cargoLock.outputHashes`, `cargoHash`, ...) are rewritten later by `fix-stale-hashes.sh`. Nothing is written if any step fails. Repos with their own `sync_script` keep it. `ci/test-sync-git-head.sh` runs offline against a local bare upstream.
- PR CI sets `CHECK_UPSTREAM_DRIFT=0`: `check-sync.sh` then skips only the manifest-vs-upstream drift line, so unrelated PRs are not blocked by upstream moving. The scheduled sync keeps drift enabled and fails its run if the pin is still stale after the bump. The bump-on-change check still runs on PRs.
- `ci/templates/` holds the thin callers; `ci/migrate-repo.sh <repo-path>` writes them plus a `.nixpkg-sync.json` skeleton (idempotent, no network), selecting `refresh-lock.yml` when `kind` is `"none"` and `sync-upstream.yml` otherwise. Callers must grant `permissions: contents: write` for sync and pass `secrets: inherit`.
- `scripts/nixpkg-ctl.sh` provides unified lifecycle management (`add`, `disable`, `enable`, `remove`, `sync-templates` / `migrate`) with `--dry-run`, `--yes`, and `--owner` flags. `.github/workflows/nixpkg-ctl.yml` exposes these actions via `workflow_dispatch` (defaulting to `dry_run: true`).
- `ci/test-check-sync.sh` runs offline fixtures for each kind and one induced failure per structural check.
- `ci/sync-github-release.sh` syncs GitHub-release-tarball repos (the `*craft` family, upstream `storytold/<name>`). It resolves the latest release (`gh release view`, else `git ls-remote --tags`), skips when current or older, prefetches the asset with `nix store prefetch-file --json` (a missing asset exits non-zero), and rewrites `nix/package-manifest.json` with `jq` (`version`, `tag`, `archive`, `url`, `hash`, `package.version`). Both `.source.*` and `.upstream.*` schemas are autodetected; `MANIFEST` overrides the manifest path.
- `sync-update.sh` exports `NIXPKG_CI_DIR` (the staged `ci/` directory). Caller contract in `.nixpkg-sync.json`: `"kind": "github-release"` and `"sync_script": "bash \"$NIXPKG_CI_DIR/sync-github-release.sh\""`.
- Kind `url-binary` (binary fetched from a bucket/CDN URL, version from a latest-version endpoint; e.g. nixpkg-antigravity): `check-sync.sh` compares `version_file`/`version_jq` with the `version_url` response (`latest_version_jq`, default `.version`; non-JSON = trimmed text). `ci/sync-url-binary.sh` (set `"sync_script": "bash \"$NIXPKG_CI_DIR/sync-url-binary.sh\""`) writes `version_file` as `{version, sources:{<nix system>:{url,sha512}}}`. Keys: `version_url`, `download_url_template` (`{version}`, `{platform}`), `platforms` (`{"<nix system>":"<platform token>"}`), `download_resolve` (`true`: the templated URL returns JSON with the real binary url/sha512 read via `download_url_jq` default `.url` and `download_sha512_jq` default `.sha512`; otherwise the templated URL is the binary and sha512 comes from `sha512sum`). `ci/test-sync-url-binary.sh` covers both modes offline with a stub `curl`.
- `ci/regen-bun-lock.sh` runs in the sync workflow after the sync step when `.nixpkg-sync.json` has `"bun_lock": true` and `package.json` exists: `nix shell nixpkgs#bun -c sh -c 'bun install --lockfile-only && bun x bun2nix -o bun.nix'`, so `bun.lock` and `bun.nix` are committed with the version bump after the build passes. Absent or `false` = skipped. `ci/test-regen-bun-lock.sh` covers it offline with a stub `nix`.
- `ci/refresh-lock.sh` runs in the sync workflow after the sync step and before the build: `nix flake update nixpkgs bun2nix` (only inputs that are root inputs of `flake.lock`). Config keys: `lock_inputs` (list, default `["nixpkgs","bun2nix"]`), `lock_refresh` (`false` opts out). If the build fails with the refreshed lock, only the lock is reverted (error annotation), the upstream sync is built and pushed; otherwise `chore: refresh flake.lock` is a separate commit. Never touches `.github/workflows/*`. `ci/test-refresh-lock.sh` covers it offline with a stub `nix`.
- After pushing a sync or refresh commit both reusable workflows dispatch `ci.yml` (GITHUB_TOKEN pushes do not trigger push CI) using `github.token`; sync callers must grant `actions: write` (template does) and ci.yml needs `workflow_dispatch:`.
- Kind `none` repos have no sync workflow; they use `.github/workflows/refresh-lock.yml` (template `ci/templates/refresh-lock.yml`, weekly) calling `reusable-refresh-lock.yml`: `refresh-lock.sh`, build `.#default` (+ `build_targets`), push `chore: refresh flake.lock` only if the build passes, then dispatch `ci.yml` (GITHUB_TOKEN pushes do not trigger it) so the store index follows main HEAD. `refresh-lock.sh` warns when an input is pinned by rev in `flake.nix` (refresh cannot move it).
- `ci/test-sync-github-release.sh` runs offline tests (stub `gh`/`nix`/`git` on `PATH`) for both schemas, up-to-date, missing asset, and the git fallback.
- Parked repos, unblock conditions, and the Retired section (17 Dicklesworthstone-based repos, reason "archived: upkeep burden and no downstream usage"): `docs/blocked-upstream.md`. Retired repos are listed in `scripts/meta-flake-exclude.txt`.

Callers reference `@main`, so merging here changes every repo's CI. This repo is public, so public callers need no Actions-access setting; a private caller needs Settings → Actions → General → Access set to allow access from repositories in the owner account.
