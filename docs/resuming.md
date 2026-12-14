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
- The skill publishes through `gh skill` with `skills-v*` tags. The resolver no
  longer trusts the newest release: it walks the release list and takes the
  first published release that ships the host archive and checksum, so a
  skill-only release cannot break it.
  `scripts/verify_skill_release.rb` gates the archive GitHub serves for a tag.
- Helper scripts are Ruby or Crystal only; there is no Python in the
  repository. The resolver is `skills/porting-parity/scripts/resolve.rb`
  (Ruby 2.6+), every platform ships `porting-<platform>.tar.gz`, and
  `scripts/release_assets.rb` writes the manifest, archive and checksum.
- The skill is published at `skills-v0.1.1` (the Ruby conversion; `skills-v0.1.0`
  was the earlier Python one). `gh skill install dsisnero/porting
  porting-parity` resolves that tag and installs all nine files.
- The first binary release (`v0.1.0`) exposed a portability defect: the
  archives linked runner-only libraries (`/opt/homebrew/opt/openssl@1.1`,
  CI-built `libtree-sitter`, MSYS2 DLLs). `scripts/release_bundle.rb` now
  bundles every non-system dependency, rewrites how it is found and fails
  packaging when one is left over. `v0.1.0` was republished from that workflow:
  four platforms, checksums, and `smoke_release.rb` on the extracted archive.
- `v0.1.0` installs and runs from GitHub: the archived resolver in
  `skills-v0.1.1` picks it, verifies checksums and manifest, and the installed
  binary reports `porting.cli-v1`. The macOS bundle links only
  `@loader_path/lib/*` (plus `/usr/lib`), is ad-hoc signed, and passes
  `smoke_release.rb`; Linux ships `lib/` with a `$ORIGIN` rpath; Windows ships
  its DLLs next to `porting.exe`.
- `scripts/gh_webhook.rb` watches CI without polling: `gh webhook forward`
  relays deliveries to localhost, the receiver verifies
  `X-Hub-Signature-256`, prints and spools the payload, and `--resume`
  (optionally filtered by `--workflow`/`--ref`) wakes the session with
  `opencode --session <id> --prompt <summary>`.
- `crystal_forge` `v1.14.0` retires its `cross-language-crystal-parity` skill;
  `porting-to-crystal`, `initialize-crystal-porting-project` and
  `crystal-forge-setup-project` route parity work here and document
  `gh skill install dsisnero/porting porting-parity`. The skill is installed
  for opencode and codex at that tag.
- Adoption probes ran on `../logos`, `../codespan` and `../bubbletea.cr` (scratch
  state in `temp/*-probe/`, never committed). All three reach a usable worklist:
  logos 331 scoped rows, 158/269 legacy IDs matched; codespan 309 scoped rows,
  57/155 matched; bubbletea 1381 rows, 610/618 matched once the scope covered
  `examples/` and test files. Shared import gaps: legacy status vocabularies
  (`intentional_divergence`, `skipped`) are rejected, legacy `crystal_refs` are
  repo-root relative and may be directories (`codespan`: 51), and `unmatched`
  mixes out-of-scope rows with ID drift. Logos discovery fails unscoped on two
  deliberately invalid fixture files; codespan discovery succeeds unscoped.
- bubbletea also exposed: a `# baseline=...` preamble line before the TSV
  header breaks import (`invalid_ledger: Ledger has no status column`);
  `--include-tests` exists on baseline/audit but not on `reconcile --typed`, so
  ledgers that track tests cannot reconcile those rows; legacy kind aliases
  (`const`, `func`, `struct`) normalize correctly; and two Crystal files fail
  typed extraction because the pinned grammar cannot parse block-shorthand
  assignments (`@input_scanner.try(&.logger = @logger)` in
  `src/tea/tty.cr:224`, `@renderer.try &.syncd_updates=(true)` in
  `src/tea.cr:662`; reproducer `x.try(&.itself = 2)`), with no location in the
  `syntax_error` diagnostic.

### Next up

1. Import ergonomics for legacy ledgers, in `src/porting/ledger_import.cr` with
   specs, driven by the traces in `temp/*-probe/`:
   - `--status-map legacy=canonical`, repeatable, reporting counts per mapping
     (`intentional_divergence`, `skipped` are the known vocabularies);
   - `--ref-prefix` to align root-relative `crystal_refs` with `target_root`;
   - `--expand-dir-refs` to replace a directory reference with its files
     (`codespan` has 51 directory refs that audit rejects today);
   - find the header after any `#` preamble (`# baseline=...` currently fails
     with `Ledger has no status column`) instead of only skipping `# kinds=`;
   - split the `unmatched` report into `outside_scope` and `id_drift`, with the
     include paths the ledger implies.
2. Skill and template updates for adoption (`skills/porting-parity/`): derive
   the baseline scope from the ledger (including `examples/` and `--include-tests`
   when the ledger tracks them), document status mapping (including what
   `skipped` should become), note `"completion": true` so `plan` is not all
   `blocked`, mention deliberately invalid fixture files, and enrich
   `templates/parity_rules.yml` with owner matching plus `renames`/`consolidate`
   examples. Republish as `skills-v0.1.2`.
3. `reconcile --typed` parity with `baseline`/`audit` (`src/porting/app.cr`): it
   has no `--include-tests`, so a ledger that tracks test declarations cannot
   reconcile those rows (bubbletea: 43 tests).
4. Chiasmus fixes, then move the pin and record the old/new SHAs:
   shape `discovery_incomplete` details around the failed files instead of the
   whole payload (logos buries 2 files in 622 items), include the position of a
   recovered syntax error in the diagnostic (bubbletea's has none), normalize
   generic parameters in legacy IDs (`Generator<'a>.fn` left 111 logos rows
   unmatched), and create the store's parent directory on `initialize`.
5. Grammar fork: parse block-shorthand assignment (`&.setter = value`,
   `&.setter=(value)`); it is the only thing blocking bubbletea's typed
   reconcile, with a two-line reproducer. Then keep the existing pin rules.
6. Adopt `logos`, `codespan` and `bubbletea.cr` for real once 1-5 land: one
   branch each, scoped `porting.json` with `target_root` at the repo root, mapped
   statuses, expanded refs, audit green, merged baseline export committed, legacy
   TSVs kept as provenance.
7. Run the `v0.1.0` bundle on clean Linux and Windows hosts (the CI runners only
   prove it structurally: bundled `lib/` with `$ORIGIN`, DLLs beside
   `porting.exe`). `ruby scripts/verify_skill_release.rb skills-v0.1.1` plus
   `ruby scripts/smoke_release.rb <asset> v0.1.0 <platform>` is the check.
8. Re-publish the skill whenever `skills/porting-parity/` changes (`skills-v0.1.1`
   is current, `skills-v0.1.2` ships item 2). `gh skill install` resolves the
   newest release tag, so an old tag keeps serving old content:
   `gh skill publish --dry-run`, then `gh skill publish --tag skills-vX.Y.Z`,
   then `ruby scripts/verify_skill_release.rb skills-vX.Y.Z`.
9. Fold the implementation loop from `crystal_forge`'s `porting-to-crystal` skill
   into this skill (see **Port behavior**), add **Navigate with chiasmus**, then
   retire that skill and fix references in `chiasmus/AGENTS.md`, `crig`, `huh`
   and the Forge skills. Forge `v1.14.0` already routes parity work here.
10. Finish the vendor-bump ergonomics: a runner for `stale-completion.json`
    (re-verify changed rows; the engine forbids downgrading `ported` with
    `update`), retire-only proposal handling, and optional config-scope update
    after migration.
11. Makefile: `make test` rebuilds a flagless `bin/porting`; add a target that
    keeps a full build (or note the `make build-full` re-run) so sqlite commands
    do not fail after tests.
12. Grammar fork: keep the pin, record the patch in `temp/SHARD_PATCHES.md`, and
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
