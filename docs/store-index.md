# Cachix store-path index

Every `nixpkg-*` builds in CI and pushes to `rogernavelsaker.cachix.org`. This meta-flake aggregates
**fake derivations** (pattern from `tomberek/fastpkgs` and `fzakaria/nixpkgs-multiverse`): the output
path is known up front and carries store-path context, so consumers substitute from Cachix without
fetching or evaluating 60+ package flakes.

## Flow

1. `reusable-ci.yml` (per repo, per matrix system): build `.#default`, run `ci/store-manifest.sh`:
   `cachix push` the outputs, verify each with `nix path-info --store https://rogernavelsaker.cachix.org <path>`,
   write `{name, pname, attr, system, version, repo, rev, built_at, outputs, meta}`.
   Nothing is written if build, push, or verification fails.
2. `ci/publish-store-index.sh`: upload as asset `<system>.json` on release tag `store-index`
   (overwrite). Runs only after a successful manifest step, and (`publish: auto`) only on default-branch
   non-PR runs. A failed run publishes nothing, so the previous manifest stays.
3. `sync-meta-flake.yml` (every 6h cron, `workflow_dispatch`, `repository_dispatch: nixpkg-updated`; `reusable-sync-upstream.yml` sends the dispatch after a sync commit, and the cron is the fallback):
   `scripts/build-store-index.sh` fetches each active repo's assets and writes `index/<system>.json`
   (sorted keys; rewritten only if changed; failed/invalid fetch keeps the previous entry; repos no longer
   active are dropped). One batched commit per run.
4. `flake.nix` builds `nixpkgs.<system>.<pkg>` from `index/<system>.json` via `nix/mk-fake-derivation.nix`.
   `.drvPath` throws; `.original` lazily `builtins.getFlake`s the repo at the recorded rev.

## Consumer notes

- `nixpkgs.<system>.<pkg>` shape is unchanged (`rn.<pkg>` keeps working; `.out`, `.bin`, ... per output).
- Consumers need `rogernavelsaker.cachix.org` as a substituter (already in the flake `nixConfig`).
- Evaluating a fake outPath under non-read-only `nix eval` realises it (substitutes from Cachix). That is
  intended; use `--read-only` to inspect context only.

## Legacy inputs

The 62 `nixpkg-*` flake inputs (+ `nixpkgs`) remain as a **fallback** for packages without an index entry,
so consumers keep working during rollout. Index entries take precedence. Once every active repo publishes:

```sh
scripts/drop-legacy-inputs.sh   # strips inputs, relocks (inputs = { })
scripts/check-meta-flake.sh
```

`sync-meta-flake.sh` then exits early; the sync workflow skips it when no legacy inputs remain.

## Caller permissions

Callers' `permissions:` cap the reusable workflow. `ci/templates/ci.yml` now grants `contents: write`
(needed for the release asset). Existing `nixpkg-*` `ci.yml` files with `contents: read` must be updated
(one line) before their manifests can publish.

## Tests

`ci/test-store-index.sh` (shims `nix`/`gh`, offline): manifest generation, publish, index assembly,
stale-keep on failure, missing system, fake-derivation shape, index validation in `check-meta-flake.sh`.
