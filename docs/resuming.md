# Resuming Work

This is the first thing to read in a new session. It takes a few minutes to get
back to a known-good state.

## 1. Read where we are

- `AGENTS.md` (the same file as `CLAUDE.md`) — how to resume, the gates and the
  definition of done.
- `README.md` — the user-facing contract: build flags, config shape, output
  envelope and exit codes.
- `docs/architecture.md` — the app/engine boundary and where each layer lives.

This repository is the `porting` CLI app, not a port. It has no vendored
upstream tree and no parity ledger, so there is no `plans/parity.md` to read
and no inventory gate to run. Porting behavior lives in the pinned Chiasmus
shard.

## Where we are (2026-12-14)

- Chiasmus is pinned to **main** (`branch: main`; `shard.lock` resolves the
  current main commit). The porting engine, typed extraction, CLI/package and
  the TS/JS, Crystal-record, Rust-alias and Crystal-grammar fixes are merged
  there; PRs #2 and #3 are merged.
- `vendor-report`, `vendor-diff` (git refs in temporary worktrees) and
  `--emit-refresh` (curated manifests, proposal, migrate template, stale
  completions) are implemented and covered by specs.
- crig adopted v0.47.2 through this workflow: 3,517 ledger rows, audit green,
  106 upstream signature changes queued for the next port batch. Its plan
  record is `crig/plans/parity/next/v0472-repin.md`.
- The crystal grammar is pinned to the `dsisnero/tree-sitter-crystal` fork
  (`fix/contextual-end`); no upstream PR by decision.

### Next up

1. Fold the implementation loop from the `crystal_forge` `porting-to-crystal`
   skill into this skill (see **Port behavior**), add **Navigate with
   chiasmus**, then remove that skill and fix references in `chiasmus/AGENTS.md`,
   `crig`, `huh` and the Forge skills.
2. Finish the vendor-bump ergonomics: a runner for `stale-completion.json`
   (re-verify changed rows; the engine forbids downgrading `ported` with
   `update`), retire-only proposal handling, and optional config-scope update
   after migration.
3. Makefile: `make test` rebuilds a flagless `bin/porting`; add a target that
   keeps a full build (or note the `make build-full` re-run) so sqlite commands
   do not fail after tests.
4. Grammar fork: keep the pin, record the patch in `temp/SHARD_PATCHES.md`, and
   revisit an upstream PR only if asked.

## 2. Confirm the working tree

```bash
git log --oneline -10
git status
```

The last commit should be one focused change, committed atomically. If the tree
is dirty, finish or stash before starting.

## 3. Confirm a clean baseline

```bash
make lint
make test
bin/porting capabilities
```

Lint and tests must pass before changing anything. The `capabilities` output
must report protocol `porting.cli-v1` and the backend flags the build was
compiled with.

Confirm the shard pin is consistent:

```bash
grep -A2 '^  chiasmus:' shard.lock
grep -A3 '^  chiasmus:' shard.yml
git -C ../chiasmus.cr rev-parse HEAD 2>/dev/null || true
```

`shard.lock` records the commit that `lib/chiasmus` was installed from; with
`branch: main` it records the main commit. If `lib/chiasmus` looks stale, run
`shards update chiasmus` before trusting the baseline.

## Verification hardening

The app now validates imports and scope inputs, shares typed declaration IDs
between baseline/audit/reconciliation, rejects incomplete scans, stages
reconciliation before publication, and verifies resolver cache contents.
See [Testing](testing.md) for the regression and extracted-release gates.
The Chiasmus pin is unchanged; older bare-name baselines need reviewed migration.

## 4. Pick the next change

Read the relevant part of the pinned engine under
`lib/chiasmus/src/porting/` and the matching specs under
`lib/chiasmus/spec/porting*/` before editing. Then:

1. Write or update the spec first (red -> green); never weaken assertions.
2. Satisfy the **Definition of done** in `AGENTS.md` (behavior, specs, gates,
   backend flags, docs, divergences).
3. Commit atomically with a conventional message: `feat:`, `fix:`, `docs:`,
   `test:`, `build:` or `release:`.

## Environment notes

This checkout lives on an exFAT volume, so macOS writes AppleDouble `._*`
sidecars next to real files. A `._foo_spec.cr` sidecar can break test discovery,
so `make format`, `make lint` and `make test` strip them first (`make sidecars`
does it alone, or `find src spec docs -name '._*' -delete`).

If a git pack operation prints `non-monotonic index .../._pack-*.idx`, delete
the sidecars with `find .git -name '._*' -delete`.

Generated scratch data belongs under `./temp`, which is ignored and removed by
`make clean`. Never commit `temp/`.
