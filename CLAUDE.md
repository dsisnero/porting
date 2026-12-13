# porting

> **How to resume:** read [docs/resuming.md](docs/resuming.md) first for the
> current state and gates, then run `make lint` and `make test`. Do not
> re-derive state from git.

`porting` is a standalone Crystal command that tracks and verifies source-code
ports. It reads inventories, reconciles declarations and plans work. The app
depends on the [Chiasmus](https://github.com/dsisnero/chiasmus.cr) shard,
installed at `lib/chiasmus` and pinned in `shard.yml`, for the Porting engine.
The engine is not copied here, and Chiasmus does not depend on this app.

This repository is the CLI app, not a port: it has no vendored upstream tree and
no parity ledger. Porting behavior lives in the pinned Chiasmus shard.

## Commands

```bash
make install    # shards install --skip-postinstall --skip-executables
make update     # shards update
make format     # crystal tool format src spec
make lint       # format check, rumdl, ameba
make build      # shards build porting (stdlib-only core backends)
make build-full # build porting with native, sqlite and process backends
make test       # build, then crystal spec (the specs run bin/porting)
make clean      # remove temp/ and the built binaries
```

`make build-full` passes `-Dporting_native -Dporting_sqlite -Dporting_process`.
When you build an optional backend, pass the same `-D` flags to `crystal spec`
so the capability assertions match.

## Docs

- [Resuming work](docs/resuming.md)
- [Architecture](docs/architecture.md)
- [Development](docs/development.md)
- [Coding Guidelines](docs/coding-guidelines.md)
- [Testing](docs/testing.md)
- [PR Workflow](docs/pr-workflow.md)
- [Skills](skills/README.md)

## Principles

1. The pinned Chiasmus engine owns discovery, typed extraction, matching,
   planning and completion. This app owns CLI dispatch and the manifest/audit
   projections in `src/porting/`. Do not duplicate engine behavior; fix it
   upstream and move the pin.
2. Keep the CLI contract stable: one versioned JSON envelope on stdout, a
   versioned error envelope on stderr, exits 2 for usage, 3 for unavailable
   capabilities and 1 for operation failures.
3. Optional backends stay opt-in build flags. The default build must work with
   the standard library plus the shard dependencies only.
4. Specs exercise the real binary and assert the protocol; never weaken
   assertions to make a change pass.
5. Commit one focused change at a time, with its specs and docs.

## Session continuity (read this first)

There is no parity plan in this repository, so do not invent or wait for one.
At the start of every session:

1. Read [docs/resuming.md](docs/resuming.md) and skim `README.md` for the
   user-facing contract. Follow only the linked docs the task needs.
2. Skim `git log --oneline -10` and `git status` to confirm the working tree.
3. Confirm the shard pin in `shard.yml` matches `lib/chiasmus`, then run
   `make lint` and `make test` before changing anything.

See [docs/resuming.md](docs/resuming.md) for the full resume checklist.

### Definition of done for every change (required)

A change is complete only when all of the following are true, and all of it
must be committed as **one** atomic commit before starting the next change:

1. the CLI behavior is implemented, either here or in the pinned engine;
2. specs cover the behavior and pass;
3. gates pass: `make lint`, `make build` and `make test`, plus `make
   build-full` and the matching `crystal spec -D...` run when optional backend
   code changed;
4. `bin/porting capabilities` still reports the expected protocol and flags;
5. `README.md` and `docs/` are updated for any user-visible command,
   configuration or output change, and all doc links resolve;
6. any intentional divergence from Chiasmus, or any shard pin change, is
   documented in the commit message.

### Commit message

Use conventional prefixes: `feat:`, `fix:`, `docs:`, `test:`, `build:`,
`release:`. Start with a one-line summary, then bullets for what changed and the
gate results. Name new or changed files. When the Chiasmus pin moves, record the
old and new commit SHA. There is no `port:` prefix here because this repository
is the tool, not a port.
