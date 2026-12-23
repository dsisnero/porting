---
name: porting-parity
description: Drive a cross-language port with the porting SQLite workflow. Use when adopting porting in a repository, generating a baseline manifest, initializing or exporting the project store, running the parity audit, reconciling typed declarations, planning the next port unit, or certifying completion with execution evidence. Replaces TSV ledgers and copied parity scripts.
license: MIT
---

# Porting Parity

Use `porting` as the single ledger, CLI and workflow engine. The live ledger is
the SQLite project store; the generated JSON manifest is the seed and the
reviewable export. There is no curated TSV, no sidecar metadata and no copied
parity library.

## Prerequisites

The release resolver needs Ruby 2.6 or later (`ruby` on the `PATH`) and GitHub
CLI (`gh`). It validates archive checksums and every cached file against the
release manifest.

1. A `porting` binary with native discovery, typed extraction and SQLite:
   `native_discovery`, `typed_extraction` and `sqlite` must be true:

   ```bash
   "$PORTING_BIN" capabilities
   ```

2. Grammars. Release archives include the pinned grammar bundle under
   `grammars/` next to the binary, and the CLI finds it automatically. Set
   `PORTING_GRAMMAR_DIR` only for a custom or older bundle (for example a
   Chiasmus release archive):

   ```bash
   export PORTING_GRAMMAR_DIR=/path/to/grammars
   ```

   The directory must contain `libtree-sitter-<language>.dylib` (macOS), `.so`
   (Linux) or `.dll` (Windows).

Install the verified host release into the cache:

```bash
export PORTING_BIN="$(sh "${SKILL_DIR}/scripts/resolve.sh")"
```

On Windows:

```powershell
$env:PORTING_BIN = & "$SKILL_DIR\scripts\resolve.ps1"
```

Set `PORTING_VERSION=<tag>` to pin a release. Without it the resolver picks the
newest published release that ships this host's archive, so releases that carry
other artifacts (for example the skill archive) are skipped. For local
development, build one from the porting checkout instead:

```bash
make grammars
make build-full
export PORTING_BIN="$PWD/bin/porting"
```

`make grammars` builds the pinned languages from `grammars/manifest.json` into
`./grammars`; the CLI finds that directory next to the checkout.

Before a legacy import, inspect `"$PORTING_BIN" --help` for `--import-map`,
`--report` and `--require-complete`. Protocol v1 and native/SQLite capability
flags do not prove those options exist. An older cached release may lack them;
select a compatible verified binary or build the current app and its required
engine pin before using the repair workflow. Do not drop unsupported flags and
then treat a partial import as complete. Updating the skill does not update an
installed binary or its Chiasmus engine.

## The model

- `plans/project/` is the live SQLite ledger; ignore it in Git.
- `plans/inventory/<language>_baseline.json` is the seed and review export.
- `plans/parity_rules.yml` normalizes names across languages.
- `porting.json` holds roots and the store path.
- `plans/generated/parity/<language>/` holds declaration snapshots.

Kinds are canonical (`type`, `interface`, `function`, `method`, `constructor`,
`constant`, `namespace`, `macro`, `test`), not per-language historical labels.
Statuses are `missing`, `in_progress`, `partial`, `ported`, `skipped` and
`intentional_divergence`. `update` assigns the ordinary and terminal non-work
statuses (`skipped` and `intentional_divergence` require rationale notes, and
divergence also a documentation reference); only `complete` assigns `ported`.

TypeScript, JavaScript, Ruby, C# and SML have discovery declarations but no
typed adapter. `reconcile --typed` falls back to discovery for a side without
one, so mappings and `plan` work; expect `missing_signature` diagnostics and no
callable surfaces from that side. Parser/extractor failures reject the scan.
Configured Ruby source inventories can succeed with partial runtime RSpec
reports: one lexical example in a loop is one source row, not proof of runtime
test coverage.
Keep the diagnostics and full source scope. See the
[discovery-only language contract](references/workflows.md#discovery-only-languages).

Read [references/inventory.md](references/inventory.md) for the ledger and
[references/workflows.md](references/workflows.md) for requests, evidence and
migrations.

## Crystal Forge integration

Crystal Forge skills route parity inventory, adoption and drift work here.
If this skill is missing, install it before continuing those tasks:

```bash
gh skill install dsisnero/porting porting-parity --agent codex --scope user
```

Select your agent with `--agent` when installing for another tool.
Use Crystal Forge implementation and Crystal conventions skills as optional
companions; this skill and the `porting` CLI own parity state and gates.
For local development, copy this complete directory (including `scripts/`,
`references/` and `templates/`) to the agent's skills directory. Set
`PORTING_BIN` to the full local build as shown above; no published release is
needed for that workflow. Do not replace the CLI with copied parity scripts.

## Declaration identity

Use a full native/SQLite build for a typed workflow. Baseline, audit and typed
reconciliation share qualified declaration IDs, with engine IDs to distinguish
overloads. If an engine semantic ID collides, a distinct occurrence suffix
preserves declarations; those fallback IDs can change when source moves.
Regenerate and review older native baselines with bare Rust names and use
reviewed store migrations before adopting the new IDs.

## Adopt in a repository

1. Copy the config and rules:

   ```bash
   cp "${SKILL_DIR}/templates/porting.json" porting.json
   mkdir -p plans
   cp "${SKILL_DIR}/templates/parity_rules.yml" plans/parity_rules.yml
   ```

   Set `source_root` to the vendored upstream tree, `target_root` to `.`, and
   set both languages in the rules file. Keep the store at `plans/project`.

2. Generate the seed manifest:

   ```bash
   "$PORTING_BIN" baseline --config porting.json --language <language> \
     --out plans/inventory/<language>_baseline.json
   ```

   Scope the scan explicitly. For Go, use
   `--exclude '**/*_test.go'`; a single `*` does not match nested test files.
   Add `--include-tests` when the ledger tracks test declarations.

   Derive the include set from the ledger you are migrating: a baseline scoped
   narrower than the ledger reports those rows as `unmatched_outside_scope`, and
   `import` lists the `suggested_includes`. Deliberately invalid fixtures (for
   example expected-output `.rs` files under `tests/data`) make strict discovery
   fail; exclude those directories instead of weakening the parser.

   For curated adoption, put the tracked ids in the config instead of repeating
   flags. Vendored shards and example trees are then discovered but not
   required in the ledger:

   ```json
   {"workflow": {"planning": {"scope": [
     "vendor/upstream/form.go::function::NewForm"
   ]}}}
   ```

   A large ledger keeps the ids in a file instead:
   `{"scope": "plans/inventory/<language>_scope.json"}`, resolved against the
   config directory. `reconcile` writes the resolved ids back inline, so
   regenerate the scope file after reconciling. `audit` errors on a scoped id
   that discovery cannot find, and warns about ledger rows outside the scope.

3. Migrating an existing ledger? Merge its decisions into the seed:

   ```bash
   "$PORTING_BIN" import --config porting.json \
     --baseline plans/inventory/<language>_baseline.json \
     --tsv plans/inventory/<old_ledger>.tsv \
     --out plans/inventory/<language>_baseline.merged.json \
     --report temp/import-review.json --require-complete
   ```

   `import` matches exact canonical IDs first, then unambiguous path/symbol
   matches constrained by kind and owner when supplied, then a unique same-file
   kind-suffix match for legacy bare nested class/const names. Ambiguous rows
   remain unmatched; malformed IDs or baselines fail with an input error. It copies
   status, references and notes. Pass `--source-map map.json` to infer refs for
   unreferenced `ported`/`partial` rows, where the map is
   `{"vendor/upstream/foo.go": "src/foo.cr"}`. A `documentation_refs` column
   records `role: documentation` references, which is how a documented
   divergence satisfies the reference requirement without an implementation.
   `import` does not validate references: `audit` will report rows whose old
   refs were missing or stale. Use a distinct `--out`; the default appends
   `.merged.json` even for an extensionless baseline. Point the initialize seed
   at the merged manifest to preserve the imported decisions.

   Legacy vocabularies are mapped instead of hand-edited:
   `--status-map LEGACY=CANONICAL` (repeatable) converts legacy statuses the
   store does not know, `--ref-prefix PREFIX` strips
   a root prefix from references so they resolve from `target_root`, and
   `--expand-dir-refs` replaces a directory reference with the files it
   contains. A reference written as a declaration ID
   (`src/style.cr::method::Style.x`) is split into a `path` implementation
   reference plus a `symbol` target-symbol reference, so audit validates the
   file while the exact declaration survives. The result reports `status_map`
   counts,
   `unmatched_outside_scope` versus `unmatched_id_drift`, and the
   `suggested_includes` the out-of-scope rows imply.

   Historical `source_api_id` and `source_test_id` headers are accepted.
   If strict import reports `import_incomplete`, keep the original ledger and
   gates authoritative. Inspect `mapping_report`, `untransferred_by_status`
   and input hashes in the persisted report. Use a reviewed JSON `--import-map`
   for identity changes; rerun the original full input with
   `--dry-run --require-complete`, then publish without `--dry-run` once every
   row transfers. Conflicting decisions stay untouched. Do not layer just the
   pending rows onto a partial result or narrow scope to hide failures.
   Follow [Review and repair an import](references/workflows.md#review-and-repair-an-import)
   for the map format, conflict repair, reference repair and publication checks.
   Audit success alone does not prove every legacy decision transferred. A
   legacy row maps to one baseline ID; if `ambiguous_identity` lists only
   `#occ:` variants of one base ID (old discovery collapsed repeated same-name
   declarations such as Go `init`), keep the original TSV frozen and split that
   row into one identical row per exact baseline ID in a reviewed TSV copy,
   then rerun the complete reviewed input with `--require-complete`. Keep the
   reviewed copy and report as provenance.

4. Create the store once. Relative paths in the config (including rules and
   generated snapshots) resolve from the config file's directory, and the seed
   path resolves from the config directory. For a temporary store, either keep
   the temporary config at the repository root with `inventory.path` pointing
   at the temp store or use absolute paths; a config under `temp/` otherwise
   looks for `temp/plans/parity_rules.yml`.

   ```json
   {"version": 1, "store": "project",
    "seed": "plans/inventory/<language>_baseline.json"}
   ```

   ```bash
   "$PORTING_BIN" initialize --config porting.json --request temp/init.json
   ```

   Add `"completion": true` after configuring `workflow.verification` and
   policies. Add `"reviewed_migration": true` only with `workflow.refresh`.
   Until completion is enabled, `plan` reports every unit `blocked` with
   `missing_assessment`; use `worklist` for structural gaps in the meantime.

5. Audit and reconcile:

   ```bash
   "$PORTING_BIN" audit --config porting.json --language <language>
   "$PORTING_BIN" reconcile --typed --config porting.json \
     --source-language <language> --target-include src
   ```

   Use `--include` for the source subtree and `--target-include` for the
   Crystal subtree. Without them the typed scan covers the whole source and
   target roots. Set `match_owner: true` in the rules for object-oriented ports;
   it reduces ambiguous method matches substantially. Add `--include-tests`
   when the ledger tracks test declarations; it mirrors `baseline --include-tests`
   and keeps Rust tests in the source snapshot.

6. Plan:

   ```bash
   "$PORTING_BIN" plan --config porting.json
   ```

7. Ignore the store and commit the export:

   ```gitignore
   /plans/project/
   ```

   Commit `plans/inventory/`, `plans/generated/` and the receipts directory.

8. Put the gates in the repository entrypoint (`AGENTS.md` or `CLAUDE.md`):

   ```bash
   "$PORTING_BIN" inventory --config porting.json
   "$PORTING_BIN" audit --config porting.json --language <language>
   "$PORTING_BIN" reconcile --typed --config porting.json \
     --source-language <language> --target-include src
   ```

   Use `--include` for the source subtree and `--target-include` for the
   Crystal subtree. Without them the typed scan covers the whole source and
   target roots. Set `match_owner: true` in the rules for object-oriented ports;
   it reduces ambiguous method matches substantially. Pass `--include-tests`
   when the ledger tracks test declarations: it mirrors
   `baseline --include-tests` and keeps Rust tests in the source snapshot
   instead of dropping them.

## The loop

1. Read the ledger: `"$PORTING_BIN" inventory --config porting.json`.

2. Pick the next unit from `worklist` (structural gaps) or `plan` (when
   completion assessments are configured). `worklist` is code-first: it lists
   only units the ledger tracks and omits test and namespace rows unless you
   pass `--include-tests`; `--include-untracked` adds discovered symbols with no
   row:

   ```bash
   "$PORTING_BIN" worklist --config porting.json --limit 20
   ```

3. Port behavior and tests.

4. Record references with `update`:

   ```json
   {"version": 1, "id": "<row id>",
    "expected_revision": {"project_id": "<from inventory>", "number": 0},
    "operation_id": "refs-1",
    "patch": {"status": "partial",
              "references": [{"role": "implementation",
                              "locator": "src/file.cr", "scheme": "path"}]},
    "dry_run": false}
   ```

5. Gate with `audit`, then `reconcile --typed`.

   Ongoing work is code-first: most changes touch only `src/` and `spec/`.
   Update the ledger only when a tracked row's status or references change;
   method-level work does not need a ledger row when the curated scope excludes
   methods.

   To add or edit notes/references on an existing terminal row (`skipped` or
   `intentional_divergence`), omit `status` from `patch`: terminal statuses
   cannot be reassigned by ordinary `update`, but their notes and editable
   references remain editable. Reconcile `divergences` (for example
   `falsely_ported` on unmapped test rows) and test-provider warnings are
   advisory; the gate is `status` `analyzed`/`partial` with zero diagnostics.

6. When behavior and tests are complete, `verify` the checks and `complete`
   with the evidence. Any incomplete extraction fails the command; fix the
   parse before accepting the result. Failed reconciliation leaves the config
   and existing generated files unchanged.

7. Export the ledger so the change is reviewable:

   ```bash
   "$PORTING_BIN" export --config porting.json \
     --out plans/inventory/<language>_baseline.json
   ```

Do not edit the exported manifest to change status, and do not weaken a check to
make a row pass. A deliberate behavioral difference is recorded as
`intentional_divergence` with notes and a `documentation` reference (or
completed with evidence and explained in notes); a deliberately unported symbol
is `skipped` with notes; a dropped symbol is retired with `migrate`. `worklist`
and `plan` omit both non-work statuses.

## Navigate with chiasmus

Use the chiasmus tools before grep or whole-file reads; they keep context small
and resolve symbol boundaries.

- `chiasmus_search` — semantic search by intent; scope with `directory` plus
  `include` globs on large repos.
- `chiasmus_read_symbol` — read one function/type; pass `qualified_name` when
  the short name is ambiguous.
- `chiasmus_map` — compact file/symbol overview before editing an area.
- `chiasmus_graph` — callers, callees, impact, dead code.

Crystal records and Rust type aliases index after the current fixes, so
`read_symbol` resolves them. Use these to find the worklist, reconciliation and
field code in this repo as well as the ported `src/`.

## Port behavior

Upstream behavior is the contract; Crystal idiom is expression, not a change in
semantics.

1. **Resume from the plan.** Read the repo entrypoint and its parity plan's
   **Where we are** block. Do not re-derive state from git or chat.
2. **Lock the source of truth.** Record the upstream revision; treat upstream
   tests and fixtures as normative; read the nearest upstream tests before
   editing. For large or subtle vendor code, ask DeepWiki about the real
   upstream repo (`owner/repo`), then verify the answer against the checked-in
   vendor files.
3. **Translate behavior, not style.** Preserve parameter order, edge cases and
   invalid-input behavior; use explicit numeric widths where signedness or range
   matters; use `Bytes` for binary data; keep boundary semantics.
4. **Port tests early.** Upstream tests are first-class work. Without one, write
   a characterization spec from observable behavior and mark it inferred. Never
   weaken assertions or edit fixtures to fit the current Crystal code; test the
   user-visible unit when upstream helpers were inlined.
5. **Small red-green cycles.** Port the next failing parity case, make the
   smallest change that turns it green, run focused checks, repeat until the
   whole feature is done — not just helper-sized progress.
6. **Verify continuously.** `crystal tool format --check src spec`,
   `ameba src spec`, focused `crystal spec`, then the full gates before closing.

A feature is done when the surface is implemented, upstream or characterization
tests exist and pass, target gates pass, fixtures match upstream, the plan's
**Where we are** block and ledger are updated, divergences are documented, and
the change is one atomic commit.

Common failure modes: changing behavior for idiom, wrong numeric width or
signedness, `String` for binary data, porting without parity tests, and omitting
the upstream revision.

## Vendor baseline changes

1. Keep the current export as `plans/inventory/<language>_baseline.prev.json`
   and the current typed snapshot (for example
   `plans/generated/parity/<language>/reconciliation.json/source.entities.json`).

2. Move the vendor pin.

3. Run `baseline` again. It is a new manifest, not a ledger update.

4. When the source root is a git checkout, compare the two refs directly:

   ```bash
   "$PORTING_BIN" vendor-diff --config porting.json --language <language> \
     --from <old tag> --to <new tag> --limit 20
   ```

   It snapshots each ref in a temporary worktree and never touches the checkout;
   `--out DIR` keeps both snapshots plus the report and file-change summary.
   `--from` defaults to the ledger's recorded baseline revision, and the
   configured native source scope is inherited when include/exclude flags are
   omitted. With saved snapshots, use `vendor-report --old <old> --new <new>`.
   Added declarations outside the ledger's tracked path roots are counted as
   `added_outside_scope` unless `--include-untracked` is passed;
   `files.data_files` lists changed data/build files with old/new SHA-256
   hashes. Discovery-only languages use per-declaration source content
   fingerprints (`old_content_sha256`/`new_content_sha256`) so modified C#/Ruby/
   TS/JS/SML declarations still appear as `changed`.

   Add `--emit-refresh DIR` to write the refresh artifacts: curated old/new
   manifests (the old manifest reuses the SQLite store's exact active manifest
   when refresh is enabled), `refresh.json`, `proposal.json`, `scope.json`,
   `migrate-request.json` and `stale-completion.json`. Apply the generated
   refresh and planning scope with
   `"$PORTING_BIN" scope --config porting.json --from DIR` (use `--dry-run`
   first; `--scope`/`--refresh` apply explicit files), re-initialize the store
   with `reviewed_migration` and `completion` using the emitted old manifest as
   the seed, run `refresh`, fill the reviewer and basis in
   `migrate-request.json`, and apply `migrate` after a dry run. Retire-only
   proposals (retirements with no correspondence) emit a request with
   `new_id: null` and an empty `mappings` list; carried moves (including
   renamed/owner-changed declarations) are emitted as mappings so their
   decisions survive. Export the new seed and regenerate discovery. Rows in
   `stale-completion.json` keep `ported` (ordinary `update` cannot replace it);
   moved rows with changed signatures are included too. Port the change in
   `src/` and re-verify.

   `changed` rows are declarations whose signature moved; a `ported` row there
   needs the change ported and re-verified (priority 0). `moved` rows pair a
   retirement with an addition of the same kind and name (a file or module
   move). `retired` rows should be retired; `added` rows are scope decisions.
   Re-verify changed rows rather than trusting the old completion evidence.
   Use `"$PORTING_BIN" stale --config porting.json --file <stale-completion.json>`
   to join the stale list with the ledger, target references, verification
   profile and policies into an actionable worklist with action hints. Rows
   with a current completion receipt are reported as certified with their
   evidence SHA-256; missing policies are counted and flagged per row.

5. Configure the two pinned manifests and run `refresh`.

6. Review the proposal and apply `migrate` for each identity change.

`refresh` and `migrate` require a store initialized with reviewed migration.
See [references/workflows.md](references/workflows.md).

## Crystal translation notes

These are recurring, verified issues when the target is Crystal:

- An abstract method on a non-generic base is not satisfied by an
  implementation in a generic intermediate class. Inject a typed implementation
  with `macro inherited` in the generic class instead of making the base method
  concrete.
- Calling `to_s` on an abstract union of field values can hit a compiler error
  inside `Enum#to_s` (`no previous definition of 'value'`). Give each concrete
  class a typed string projection and call that.
- `Object` cannot appear in a union type; store a hashing closure or a concrete
  value instead of `Object?`.
- A plain class hashes by identity. Binding-based caches must hash structurally
  (`def_hash`, `Hash`, `NamedTuple`, or a dedicated cell), or they never
  invalidate.
- `Time.monotonic` is deprecated; use `Time.instant` for loading timestamps.

## Gates

A chunk is done when:

- during adoption, strict import is complete and all legacy decisions are
  accounted for before switching the live ledger or its gates;
- `audit` exits 0;
- `reconcile --typed` reports `analyzed` or `partial` with no unexplained
  `unmapped_source` mapping in the chunk;
- the target tests pass;
- the plan and the repository definition of done are updated;
- every `ported` row came from `complete` and names an implementation reference;
- the exported manifest matches the store (run `export` after the last change).

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `missing_store` | run `initialize` with the committed baseline |
| `capability_unavailable` | use a build with `-Dporting_native -Dporting_sqlite` |
| `grammar_unavailable` | add the prebuilt grammar to `PORTING_GRAMMAR_DIR` |
| `reconciliation_unavailable` | typed extraction produced no declarations; check the scope and language |
| `missing_signature` | the target extractor lacks the signature; keep `partial` and note it |
| `invalid_scope` | rerun `reconcile --typed` to write a non-empty planning scope |
| `completion_rejected` | re-verify; source or target inputs changed after the receipt |
| `forbidden_transition` when adding docs to a terminal row | omit `status` from `patch`; update notes/references without reassigning the status |
| `ambiguous_identity` candidates differ only by `#occ:` suffix | one legacy row covered repeated declarations; split it into identical rows per exact baseline ID in a reviewed TSV copy and rerun the full input |
| `reconcile` shows `falsely_ported` divergences or test-provider warnings | advisory mapping signal, not an audit failure; fix with reviewed rules only when the correspondence is real |
| `rules file not found` when using a temp store | relative rules/generated paths resolve from the config directory; place the temp config at repo root or use absolute paths |
| stale rows after a bump | run `refresh` and `migrate`, then `stale --file stale-completion.json` |
| audit fails after shards or vendor trees appear | declare `workflow.planning.scope`; audit then requires rows only for scoped symbols |
| target shard fails to compile after `shards update` | fix the shard upstream and pin its fixed tag; do not downgrade the port |
| Chiasmus server has no new binary | rebuild only for version parity; search/read_symbol/map already work |

On Windows use `porting.exe` and Windows grammar libraries. Process-backed
verification is unavailable there, so run `verify` and `complete` on macOS or
glibc Linux CI; `inventory`, `update` and `plan` work on Windows.
