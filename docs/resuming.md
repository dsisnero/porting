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

`shard.lock` records the commit that `lib/chiasmus` was installed from. If it
differs from `shard.yml`, run `make install` before trusting the baseline.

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
