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
- Import ergonomics landed (`e0ceeb0`): `--status-map`, `--ref-prefix`,
  `--expand-dir-refs`, header detection after comment preambles, and the
  `unmatched` split into `unmatched_outside_scope` / `unmatched_id_drift` with
  `suggested_includes`. With those flags codespan imports 57/57 matched rows and
  its audit goes from 20 reference errors to green (309 rows); bubbletea imports
  610/618 with `skipped` mapped.
- `reconcile --typed --include-tests` landed (`cba2e8c`): Rust test declarations
  stay in the typed snapshot when requested (codespan mappings 309 → 320). The
  skill now documents scope-from-ledger, status mapping, the `"completion": true`
  effect on `plan`, and worked `renames`/`consolidate`/`owner_aliases` examples
  in `templates/parity_rules.yml`.
- The engine fixes are on `dsisnero/chiasmus.cr` branch
  `fix/porting-adoption-ergonomics` (commit `7b1635d`), and `shard.yml` pins that
  branch (`shard.lock` `e315b45` → `7b1635d`). Verified against the probes:
  logos discovery failure details list the two fixture files instead of 622
  items; bubbletea typed diagnostics name lines 662 and 224; logos import
  matching rose from 158 to 187 of 269 IDs through generic-parameter
  normalization; `initialize` creates a nested store path.
- `../lipgloss` and `../huh.cr` were probed with the new pin. lipgloss imports
  727 of 731 rows (4 consts in `examples/layout` are stale) with `skipped` and
  `intentional_divergence` mapped, its audit is green (895 rows, 0 errors) once
  declaration-ID references are split into path + target symbol, and typed
  reconcile maps 421 of 895. huh.cr imports 119 of 131 (12 rows point at the
  removed `vendor/huh/accessibility` package), but its audit reports 119
  `references required` because that ledger's `-` column holds a stale
  `src/spec/examples` path rather than evidence, so it needs ref backfill. Its
  typed reconcile is blocked by a second grammar gap: `property select :
  SelectKeyMap` fails in `src/huh/keymap.cr:14` and `:302`.

### Reset handoff

The tree is clean and every change is pushed (`main` at `11e9c02` or later).
One thing is intentionally unfinished so a fresh session starts here:

- **Open PR:** [dsisnero/chiasmus.cr#4](https://github.com/dsisnero/chiasmus.cr/pull/4)
  (`fix/porting-adoption-ergonomics`, commit `7b1635d`). `shard.yml` currently
  pins that branch, so the repo is not on `main` until the PR merges.
- **Probe evidence** lives in `temp/<repo>-probe/` (logos, codespan,
  bubbletea, lipgloss, huh) and is wiped by `make clean`; the numbers and
  commands are recorded above so the probes can be recreated from
  `../logos`, `../codespan`, `../bubbletea.cr`, `../lipgloss` and `../huh.cr`.

### Next up

1. Merge [PR #4](https://github.com/dsisnero/chiasmus.cr/pull/4). Then set
   `shard.yml` back to `branch: main`, run `shards update chiasmus`, record the
   new main SHA in this file, and re-run the probes plus `make lint`,
   `make test` and the flagged spec run. Do not leave the branch pin behind.
2. Grammar fork: it currently fails two constructs that block real adoptions —
   block-shorthand assignment (`&.setter = value`, `&.setter=(value)`; bubbletea
   `src/tea.cr:662`, `src/tea/tty.cr:224`) and a keyword used as a macro/property
   name (`property select : SelectKeyMap`; huh `src/huh/keymap.cr:14`, `:302`).
   Two-line reproducers: `x.try(&.itself = 2)` and
   `property select : Foo` inside a class. Then keep the existing pin rules.
3. Adopt `logos`, `codespan` and `bubbletea.cr` for real once 1-2 land: one
   branch each, scoped `porting.json` with `target_root` at the repo root, mapped
   statuses, expanded refs, audit green, merged baseline export committed, legacy
   TSVs kept as provenance.
4. Run the `v0.1.0` bundle on clean Linux and Windows hosts (the CI runners only
   prove it structurally: bundled `lib/` with `$ORIGIN`, DLLs beside
   `porting.exe`). `ruby scripts/verify_skill_release.rb skills-v0.1.1` plus
   `ruby scripts/smoke_release.rb <asset> v0.1.0 <platform>` is the check.
5. Re-publish the skill as `skills-v0.1.2`: the import flags, adoption guidance
   and rules template are already committed. `gh skill publish --dry-run`, then
   `gh skill publish --tag skills-v0.1.2`, then
   `ruby scripts/verify_skill_release.rb skills-v0.1.2`. `gh skill install`
   resolves the newest release tag, so every later `skills/porting-parity/`
   change needs the same republish.
6. Fold the implementation loop from `crystal_forge`'s `porting-to-crystal` skill
   into this skill (see **Port behavior**), add **Navigate with chiasmus**, then
   retire that skill and fix references in `chiasmus/AGENTS.md`, `crig`, `huh`
   and the Forge skills. Forge `v1.14.0` already routes parity work here.
7. Finish the vendor-bump ergonomics: a runner for `stale-completion.json`
   (re-verify changed rows; the engine forbids downgrading `ported` with
   `update`), retire-only proposal handling, and optional config-scope update
   after migration.
8. Makefile: `make test` rebuilds a flagless `bin/porting`; add a target that
   keeps a full build (or note the `make build-full` re-run) so sqlite commands
   do not fail after tests.
9. Grammar fork bookkeeping: keep the pin, record the patch in
   `temp/SHARD_PATCHES.md`, and revisit an upstream PR only if asked.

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
git -C ../chiasmus.cr rev-parse origin/main 2>/dev/null || true
```

`shard.lock` records the commit that `lib/chiasmus` was installed from; with
`branch: main` it records the main commit. If `lib/chiasmus` looks stale, run
`shards update chiasmus` before trusting the baseline.

While [PR #4](https://github.com/dsisnero/chiasmus.cr/pull/4) is open the pin is
`branch: fix/porting-adoption-ergonomics` and `shard.lock` records `7b1635d`;
`main` still resolves to `e315b45`. Treat that as a temporary state.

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
