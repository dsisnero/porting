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

## Where we are (2026-12-20)

- Published release `v0.1.6` adds discovery-only SML support (`.sml`, `.sig`,
  `.fun`), the `SmlExtractor` engine pin (`fd8f3ce`) and the MSVC-compatible
  `tree-sitter-sml` fork (`d3f7264`). All four platform jobs passed; extracted
  archives passed the full specs and smoke tests, and the resolved Linux archive
  reports `porting.cli-v1` with the full grammar bundle including
  `libtree-sitter-sml.so`. Release link:
  [Porting v0.1.6](https://github.com/dsisnero/porting/releases/tag/v0.1.6).
  The canonical skill is published as
  [skills-v0.1.7](https://github.com/dsisnero/porting/releases/tag/skills-v0.1.7);
  its archived files match the tag, archived resolver fixtures pass, and the
  resolver now installs the verified `v0.1.6` release. Codex and OpenCode user
  installs are at `skills-v0.1.7` with `gh skill`.
- Previously, release `v0.1.5` added the vendor tracking workflow (`vendor-diff`
  baseline/scope inheritance, discovery content fingerprints, file-change
  summaries, all-move migrate mappings), `stale`/`scope`, retire-only
  migrations, active-manifest reuse and legacy nested-name import suffix
  matching. Its four platform jobs passed.
- Previously, release `v0.1.4` added C# discovery, grammar bundle support and
  discovery-only reconciliation; its extracted-release smoke gate checks a C#
  baseline and audit in addition to Go, Ruby and import workflows.
- Skills publication (2026-12-20): `skills-v0.1.7` adds the SML
  discovery-only guidance (`.sml`/`.sig`/`.fun`, signatures/interfaces,
  structures/namespaces, constructors/exceptions and qualified
  values/functions). The archive matches the tag, archived resolver
  fixtures pass, and the archived resolver installs the verified `v0.1.6`
  host binary and reports `porting.cli-v1`. Codex and OpenCode user
  installs were updated to `skills-v0.1.7`.
- SML support (2026-12-20): the app registers `--language sml` for `.sml`,
  `.sig` and `.fun`, and the grammar bundle pins the `tree-sitter-sml` fork at
  `d3f7264` (from upstream `fd4b495`, `v0.25.0`) for MSVC scanner builds.
  Chiasmus now provides discovery-only `SmlExtractor`
  (signatures as interfaces, structures/functors as namespaces, types,
  constructors/exceptions and lexically qualified values/functions) and the
  app pin moves from `4b111a5` to `fd8f3ce`. `reconcile --typed` uses the
  discovery snapshot with `missing_signature` diagnostics, matching the
  TS/JS/Ruby/C# contract. The `../cml` porting probe lives in
  `temp/sml-probe/`: all 94 CML source files parse and baseline/audit pass
  with 1,880 rows; `cml-lib/old-cml.sml` is excluded because the legacy
  shim itself is missing a closing parenthesis. CML adoption details are
  recorded in the `../cml` repository.
- C# support (2026-12-20): the app registers `--language csharp` (`.cs`), maps
  Codeium-style `definition.*` discovery kinds to canonical kinds, and the
  grammar bundle pins tree-sitter-c-sharp `v0.25.0` (`3db5b2b`). Chiasmus now
  loads an explicit prebuilt C# grammar through the `tree_sitter_c_sharp`
  symbol from `libtree-sitter-csharp`; the app pin moves from `ad179b9` to
  `8fdbedb` for that engine fix. C# is discovery-only: `reconcile --typed`
  builds a discovery snapshot with `missing_signature` diagnostics, matching
  the TS/JS/Ruby contract. The C# probe lives in `temp/openapi_cr-probe/`:
  baseline/audit pass on 2,295 rows (394/395 Kiota.Builder files), and the
  openapi_cr ledgers were repaired in commit `822e084c` (refs, source kinds,
  canonical test/method IDs) so all four TSVs import completely. Remaining
  openapi_cr target scan blockers are two pinned tree-sitter-crystal parse
  failures: the array splat in `code_dom/code_class.cr` and the `in` property
  name in `model.cr`.
- Reviewed imports (2026-12-16): `import --import-map FILE` accepts a version-1
  JSON object with `mappings` from legacy IDs to exact baseline IDs. Historical
  `source_api_id` and `source_test_id` headers now work directly. Results include
  per-row match reasons, conflicts, unmatched status counts and
  `migration_complete`; `--require-complete` refuses publication when any row
  cannot transfer. `--report FILE` persists pending row evidence and input hashes
  even on strict failure; rerun the full ledger with an edited map to finish.
  No executable Proc hook is introduced.
- Published release `v0.1.3` moves the engine from `d9d7296` to exact commit
  `ad179b9f0cbfd1d01dbff34c50ecd77c4ac9fc2d` (Chiasmus `v0.3.7`). The archive
  smoke gate now checks Ruby source coverage, import maps and strict failures.
  All four platform jobs passed; downloaded archives passed checksum and
  manifest verification, and the host archive passed the extended smoke gate.
  Chiasmus `v0.3.7` also passed its complete release matrix and downloaded host
  toolchain smoke. Release links: [Porting v0.1.3](https://github.com/dsisnero/porting/releases/tag/v0.1.3)
  and [Chiasmus v0.3.7](https://github.com/dsisnero/chiasmus.cr/releases/tag/v0.3.7).
  The canonical skill is published as
  [skills-v0.1.4](https://github.com/dsisnero/porting/releases/tag/skills-v0.1.4);
  its nine archived files match the tag, archived resolver fixtures pass, and a
  fresh resolver download reports `porting.cli-v1`. A pinned `gh skill install`
  into a temporary directory also passes. Crystal Forge companion skills are
  published as [v1.14.1](https://github.com/dsisnero/crystal_forge/releases/tag/v1.14.1),
  with all twelve skills installed and the three updated skill bodies verified.
- Ruby inventory coverage is corrected in published `../chiasmus.cr` commit
  `7ffdd5c` (after RSpec source identities in `ccd0cd9`): configured discovery
  includes constants and namespaces; legacy APIs and class/method IDs remain
  compatible. The app now pins `ad179b9`, which also repairs isolated package
  grammar lookup and Windows archive naming. Normal builds include the fixes.
- Full lrama scratch adoption is under `temp/import-map-work/`: its latest
  baseline has 1,800 rows, including 56 constants and 604 test occurrences.
  Three reviewed mappings bring source imports to 499/1,294; 795 source rows
  (283 non-missing decisions) and 119/453 test rows remain pending. Reports
  retain all original evidence. A reviewed TSV copy adds the already cited
  bitmap rationale as a documentation reference; its SQLite audit and export
  pass. Strict import still blocks incomplete publication. Original lrama
  inventories and full source scope are unchanged. App gates pass: lint,
  default build/specs (42), full build/specs (54), and protocol capabilities.
- Earlier Chiasmus integration through `d9d7296` (including `23eec54`) delivered
  the porting engine, typed extraction,
  CLI/package, TS/JS, Crystal-record, Rust-alias, Crystal-grammar,
  adoption-ergonomics and terminal non-work status fixes are there; PRs #2, #3
  and #4 are merged. Those fixes remain in the exact release pin.
- `vendor-report`, `vendor-diff` (git refs in temporary worktrees) and
  `--emit-refresh` (curated manifests, proposal, migrate template, stale
  completions) are implemented and covered by specs.
- Vendor-bump ergonomics (2026-12-20): `--emit-refresh` writes richer stale rows
  (kind, priority, reasons, source path, old/new signatures, references) and
  retire-only `migrate-request.json` templates (`new_id: null`, empty
  `mappings`); `porting stale --config ... --file ...` joins stale rows with
  the ledger, verification profile and policies into actionable work units;
  `porting scope --config ... --from DIR` applies generated
  `workflow.refresh` and `workflow.planning.scope` atomically (`--dry-run`
  previews). Engine support for nil `new_id`/empty mapping retire-only
  migrations is Chiasmus `4b111a5` (pinned from `8fdbedb`).
- Vendor workflow verified with `crig` in `temp/crig-v048-verify/` (snapshot
  at v0.47.2, scratch store): `vendor-diff --from v0.47.2 --to v0.48.0-rc.2`
  classified 67 changed, 9 moved, 317 retired and 3,429 added; emitted stale
  rows carried non-null signatures/reasons/references; `scope` updated the
  config; `refresh` matched the emitted proposal; `migrate` moved revision
  375→376 and exported 3,086 active rows; a retire-only request on a fresh copy
  published revision 376 with `new_id: null` and empty mappings;
  `audit` against the v0.48.0-rc.2 worktree passed with 3,086 rows. The run
  caught that `--emit-refresh` must reuse the store's active manifest bytes
  instead of a re-exported manifest, which is now fixed.
- Vendor tracking hardening (2026-12-20): `vendor-diff` defaults `--from` to the
  ledger's recorded baseline revision, includes test declarations in snapshots
  when `--include-tests` is passed, reports additions outside tracked path
  roots as `added_outside_scope` (with `--include-untracked` opt-in) and adds a
  `files` summary with category counts and SHA-256 hashes for changed data/build
  files (`models.json`, `Cargo.toml`). `migrate-request.json` now maps every
  carried move (renamed/owner-changed included), not only same-name proposal
  correspondences. `stale-completion.json` includes moved rows whose signature
  changed, and `porting stale` reports current-baseline completion certificates
  (`certified`, `evidence_sha256`) and `missing_policies`. Re-verified in
  `temp/crig-v048-verify/`: 67 changed + 8 moved stale rows (75 total; 54
  missing policies), 432 retired + 9 moved = 441 proposal retirements, 9 move
  mappings published without losing `ported` decisions, 366 changed vendor
  files / 207 source / 153 tests with `models.json` hash drift visible,
  retire-only publish still passes, and the v0.48.0-rc.2 audit remains green.
- Vendor tracking verified against `openapi_cr`/C# in
  `temp/openapi-cr-kiota-verify/` (scratch copy; `../openapi_cr` untouched):
  `vendor-diff` from `eb0666c` (v1.32.2) to latest `7e54825` with the configured
  `src/Kiota.Builder` scope found 96 changed files, 260 changed declarations
  (via discovery content fingerprints; typed signatures are absent for C#),
  224 added, 10 retired, and 0 mis-scoped files. The fixes it prompted:
  `vendor-diff`/file summary inherit configured native source scope and
  `Manifest.discovery_snapshot` records `content_sha256` for discovery-only
  vendor snapshots. A fresh refresh-enabled store (`state/project-refresh`)
  matched the emitted proposal (2,285 survivors, 224 additions, 10
  retirements), published the retire-only migrate request with 0 mappings and
  empty `new_id` at revision 1, and exposed 2,509 active rows; audit against the
  latest kiota commit is green (2,509 discovered, 0 errors). `stale` correctly
  reports 0 because the changed rows are mostly untracked `missing` entries.
- crig adopted v0.47.2 through this workflow: 3,517 ledger rows, audit green,
  106 upstream signature changes queued for the next port batch. Its plan
  record is `crig/plans/parity/next/v0472-repin.md`.
- The crystal grammar is pinned to the `dsisnero/tree-sitter-crystal` fork
  (`fix/contextual-end`, commit `807c334`), which adds block-shorthand setter
  parsing, chained block-shorthand indexing (`&.split(...)[0]?`) and keyword
  declaration names (`begin`, `else`, `end`, `select`); no upstream PR by
  decision.
- The skill publishes through `gh skill` with `skills-v*` tags. The resolver no
  longer trusts the newest release: it walks the release list and takes the
  first published release that ships the host archive and checksum, so a
  skill-only release cannot break it.
  `scripts/verify_skill_release.rb` gates the archive GitHub serves for a tag.
- Helper scripts are Ruby or Crystal only; there is no Python in the
  repository. The resolver is `skills/porting-parity/scripts/resolve.rb`
  (Ruby 2.6+), every platform ships `porting-<platform>.tar.gz`, and
  `scripts/release_assets.rb` writes the manifest, archive and checksum.
- The skill is published at `skills-v0.1.7` (SML discovery-only guidance);
  `skills-v0.1.6` added vendor tracking, stale/scope
  workflow and legacy nested-name import guidance). Earlier `skills-v0.1.5`
  added C# discovery-only guidance and canonical `definition.*` kinds;
  `skills-v0.1.4` added reviewed import maps, durable repair reports, strict
  adoption and selected-binary flag checks; `skills-v0.1.3` added terminal
  non-work statuses; `skills-v0.1.2` added import flags, adoption guidance and
  rules template; `skills-v0.1.1` was the Ruby conversion and `skills-v0.1.0`
  the earlier Python one.
  `gh skill install dsisnero/porting porting-parity` resolves that tag and
  installs all nine files. Codex and OpenCode user installations now carry
  `skills-v0.1.7`.
- The first binary release (`v0.1.0`) exposed a portability defect: the
  archives linked runner-only libraries (`/opt/homebrew/opt/openssl@1.1`,
  CI-built `libtree-sitter`, MSYS2 DLLs). `scripts/release_bundle.rb` now
  bundles every non-system dependency, rewrites how it is found and fails
  packaging when one is left over. `v0.1.0` was republished from that workflow:
  four platforms, checksums, and `smoke_release.rb` on the extracted archive.
- Binary release `v0.1.2` is published from tag `v0.1.2` (`9c45c86`) for
  `darwin-aarch64`, `darwin-x86_64`, `linux-x86_64` and `windows-x86_64` with
  the Chiasmus `main` pin (`d9d7296`), terminal non-work statuses, Crystal
  reconciliation fixes and portable reference-containment checks. The release
  workflow runs the full-backend specs and `smoke_release.rb` against each
  extracted archive; `v0.1.1` remains available.
- `v0.1.2` installs and runs from GitHub: the archived resolver in
  `skills-v0.1.3` picks it, verifies checksums and manifest, and the installed
  binary reports `porting.cli-v1`. The macOS bundle links only
  `@loader_path/lib/*` (plus `/usr/lib`), is ad-hoc signed, and passes
  `smoke_release.rb`; Linux ships `lib/` with a `$ORIGIN` rpath; Windows ships
  its DLLs next to `porting.exe`.
- `scripts/gh_webhook.rb` watches CI without polling: `gh webhook forward`
  relays deliveries to localhost, the receiver verifies
  `X-Hub-Signature-256`, prints and spools the payload, and `--resume`
  (optionally filtered by `--workflow`/`--ref`) wakes the session with
  `opencode --session <id> --prompt <summary>`.
- Crystal reconciliation curation in `../huh.cr` exposed three engine gaps fixed
  in `../chiasmus.cr` commit `23eec54` (zero-argument Crystal method signatures,
  generic type-argument normalization for names/owners, and canonical
  `type`/`namespace` kind compatibility). The app now maps Crystal
  `enum_member` declarations to the canonical `constant` kind.
- `skipped` and `intentional_divergence` are canonical terminal non-work
  statuses (`d9d7296` engine commit). `update` can assign them from an ordinary
  status; `skipped` requires nonblank notes and `intentional_divergence` also
  requires a `documentation` reference. Both are omitted from `worklist` and
  `plan`, and cannot be completed or replaced by ordinary updates.
- The SQLite parity-plan overlay and `plan-doc` implementation live only on the
  `experiment/plan-doc` branches in this repo (`c3b83fe`) and `../chiasmus.cr`
  (`5906514`); `main` never carries the generated plan. `main` keeps the ledger
  plus small handoff docs; revisit the generated plan only if a pilot proves it
  useful.
- `crystal_forge` `v1.14.0` retires its `cross-language-crystal-parity` skill;
  `porting-to-crystal`, `initialize-crystal-porting-project` and
  `crystal-forge-setup-project` route parity work here and document
  `gh skill install dsisnero/porting porting-parity`. The skill is installed
  for opencode and codex at that tag.
- Adoption probes ran on `../logos`, `../codespan` and `../bubbletea.cr` (scratch
  state in `temp/*-probe/`, never committed). All three reach a usable worklist:
  logos 331 scoped rows, 158/269 legacy IDs matched; codespan 309 scoped rows,
  57/155 matched; bubbletea 1381 rows, 610/618 matched once the scope covered
  `examples/` and test files. Shared import gaps at the time: legacy status
  vocabularies (`intentional_divergence`, `skipped`) were rejected (now
  canonical terminal non-work states; other legacy names still use
  `--status-map`), legacy `crystal_refs` are repo-root relative and may be
  directories (`codespan`: 51), and `unmatched` mixes out-of-scope rows with ID
  drift. Logos discovery fails unscoped on two
  deliberately invalid fixture files; codespan discovery succeeds unscoped.
- bubbletea also exposed: a `# baseline=...` preamble line before the TSV
  header breaks import (`invalid_ledger: Ledger has no status column`);
  `--include-tests` exists on baseline/audit but not on `reconcile --typed`, so
  ledgers that track tests cannot reconcile those rows; legacy kind aliases
  (`const`, `func`, `struct`) normalize correctly; and two Crystal files failed
  typed extraction because the pinned grammar could not parse block-shorthand
  assignments (`@input_scanner.try(&.logger = @logger)` in
  `src/tea/tty.cr:224`, `@renderer.try &.syncd_updates=(true)` in
  `src/tea.cr:662`; reproducer `x.try(&.itself = 2)`), with no location in the
  `syntax_error` diagnostic. The grammar fork pin now parses both and the
  bubbletea typed reconcile succeeds.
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
- The engine fixes from PR #4 (commit `a2046b9`) and its CI repair
  (`52eb932`) are merged to `dsisnero/chiasmus.cr` `main`; `shard.yml` is back
  on `branch: main` and `shard.lock` records `52eb932`. Verified against the
  probes after the repin: logos discovery failure details list the two fixture
  files instead of 622 items and import matching is 187 of 269 IDs;
  before the grammar pin, bubbletea syntax-error diagnostics named lines 662
  and 224; `initialize` creates a nested store path.
- `../lipgloss` and `../huh.cr` were probed with the new pin. lipgloss imports
  727 of 731 rows (4 consts in `examples/layout` are stale) with `skipped` and
  `intentional_divergence` mapped, its audit is green (895 rows, 0 errors) once
  declaration-ID references are split into path + target symbol, and typed
  reconcile maps 421 of 895. huh.cr imports 119 of 131 (12 rows point at the
  removed `vendor/huh/accessibility` package), but its audit reports 119
  `references required` because that ledger's `-` column holds a stale
  `src/spec/examples` path rather than evidence, so it needs ref backfill. Its
  typed reconcile now succeeds with the grammar fork pin (2046 mappings, 231
  target matches) instead of failing on `property select : SelectKeyMap` in
  `src/huh/keymap.cr:14` and `:302`. Bubbletea typed reconcile also succeeds
  with the new grammar (1291 mappings, 608 target matches).
- Adoption branches are pushed in `logos` (`e611d02`), `codespan` (`d8e773f`)
  and `bubbletea.cr` (`3bf50f9`) on `chore/porting-adoption`. Each adds
  `porting.json` scoped to its merged ledger, `plans/parity_rules.yml`,
  `plans/inventory/<language>_baseline.merged.json` (331/309/1381 rows),
  `/plans/project/` in `.gitignore`, and passes `porting audit`; the legacy TSVs
  remain in place as provenance. No PRs are open for these branches yet.
- `../alef` and `../pdfbox` were tried with the CLI:
  - alef baseline discovers 18,537 Rust rows under `src` with test paths
    excluded, but `plans/inventory/crystal_backend_port_inventory.tsv` is a
    phase/feature ledger (IDs such as `p5.1/release-archive-isolation`), so
    `import` rejects row 1 as a malformed declaration ID; the repo has no `.cr`
    target files. It needs a real declaration ledger and Crystal target source
    before adoption.
  - pdfbox Java baseline discovers 14,493 rows from 1,064 main files (with one
    baseline warning for test-provider reports); import matches 8,889 of the
    12,429 legacy rows and leaves 3,540 `unmatched_id_drift` (legacy bare
    constant and nested-class IDs). Audit reports 2,857 reference errors
    (2,831 matched rows still carry the directory `crystal_refs=src`, plus 26
    missing refs). Typed reconcile succeeds with 14,493 mappings and 5,470
    target matches after the grammar fork added postfix indexing for
    `&.split(...)[0]?`; adoption is blocked on the legacy ID/ref cleanup.

### Reset handoff

Chiasmus PRs #2, #3 and #4 are merged and the shard pin is exact commit
`fd8f3ce` in both dependency files (after `4b111a5`). The Crystal grammar pin
remains `807c334`.
Chiasmus `v0.3.7` contains Ruby source inventories and package gate fixes;
this repo's published `v0.1.3` adds reviewed import repair and smoke checks. The
generated plan experiment is on `experiment/plan-doc` in both repositories
(`c3b83fe` here, `5906514` in `../chiasmus.cr`).

- **Adoption branches** are pushed as `chore/porting-adoption` in `logos`,
  `codespan` and `bubbletea.cr`; none has an open PR yet.
- **Probe evidence** lives in `temp/<repo>-probe/` (logos, codespan,
  bubbletea, lipgloss, huh, alef, pdfbox) and is wiped by `make clean`; the
  numbers and commands are recorded above so the probes can be recreated from
  `../logos`, `../codespan`, `../bubbletea.cr`, `../lipgloss`, `../huh.cr`,
  `../alef` and `../pdfbox`.

### Next up

1. Review and merge the `chore/porting-adoption` branches in `logos`,
   `codespan` and `bubbletea.cr`, then commit their generated reconciliation
   snapshots if desired (`plans/generated/parity/`).
2. Clean up pdfbox's legacy ledger if adopting it: 3,540 unmatched legacy IDs
   and 2,857 reference errors (directory `src` and missing refs); alef needs a
   declaration-symbol ledger and Crystal target source first.
3. Run the `v0.1.6` bundle on clean Linux and Windows hosts (the CI runners only
   prove it structurally: bundled `lib/` with `$ORIGIN`, DLLs beside
   `porting.exe`). `ruby scripts/verify_skill_release.rb skills-v0.1.7` plus
   `ruby scripts/smoke_release.rb <asset> v0.1.6 <platform>` is the check.
   (The archived resolver test already installs from the GitHub release and
   checks `porting.cli-v1`; keep `skills-v*` and `v*` tags separate.)
4. Fold the implementation loop from `crystal_forge`'s `porting-to-crystal` skill
   into this skill (see **Port behavior**), add **Navigate with chiasmus**, then
   retire that skill and fix references in `chiasmus/AGENTS.md`, `crig`, `huh`
   and the Forge skills. Forge `v1.14.0` already routes parity work here.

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

`shard.yml` and `shard.lock` must both resolve exact commit `fd8f3ce`, including
the earlier reconciliation/status changes, Ruby inventory fixes and SML
discovery extractor.
Run `make install` if installed sources look stale. Update dependencies only
for intentional pin moves and review the lock diff for unrelated changes.

## Verification hardening

The app now validates imports and scope inputs, shares typed declaration IDs
between baseline/audit/reconciliation, rejects incomplete scans, stages
reconciliation before publication, and verifies resolver cache contents.
See [Testing](testing.md) for the regression and extracted-release gates.
Older bare-name baselines still need reviewed migration after the engine repin.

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
