# Workflows

Operational commands write one versioned JSON envelope to stdout, or a
versioned error to stderr. Read `--help` only to check available options; parse
JSON for operation results.

## Store lifecycle

```bash
# 1. discover the source and write the seed manifest
"$PORTING_BIN" baseline --config porting.json --language go \
  --out plans/inventory/go_baseline.json

# 2. merge an existing curated ledger, when one exists
"$PORTING_BIN" import --config porting.json \
  --baseline plans/inventory/go_baseline.json \
  --tsv plans/inventory/legacy.tsv \
  --out plans/inventory/go_baseline.merged.json \
  --report temp/import-review.json --require-complete

# 3. after strict import succeeds, initialize a temporary store and audit it
"$PORTING_BIN" initialize --config porting.json --request temp/init.json
"$PORTING_BIN" audit --config porting.json --language go

# 4. after workflow changes, export the ledger for review
"$PORTING_BIN" export --config porting.json \
  --out plans/inventory/go_baseline.json
```

The initialize request accepts `"completion": true` to opt into completion
policy and `"reviewed_migration": true` to opt into reviewed migrations.
Reviewed migration also requires `workflow.refresh` in `porting.json`.
After an import, set its `seed` to the merged manifest, not the fresh baseline;
otherwise the store would start without the imported decisions.

Ignore `plans/project/` in Git. Commit the exported manifest and any receipts
directory.

## Read and reconcile

| Command | Request | Effect |
| --- | --- | --- |
| `inventory` | optional `{"id"}` | read the ledger, revision, `row_count`, raw document |
| `discover` | none | tree-sitter declarations for the configured scope |
| `typed` | none | typed declarations, facts and callable surfaces |
| `reconcile` | none | mappings, surfaces and divergences from declaration snapshots |
| `plan` | optional `{"evidence"}` | deterministic work units for `workflow.planning.scope` |
| `worklist` | none | prioritize reconciliation gaps without completion assessments |

`reconcile --typed` generates the snapshots, writes the reconciliation report
to the output directory, and writes `workflow.planning.reconciliation` plus the
full scope into `porting.json`. `worklist` reads that report and orders
unmapped/ambiguous/missing work; `plan` works when completion assessments are
configured. Scope the scan
with `--include`/`--exclude` for the source tree and
`--target-include`/`--target-exclude` for the Crystal tree; otherwise it covers
the whole `source_root` and `target_root`. Pass `--include-tests` to reconcile
test declarations as well, mirroring `baseline --include-tests`; without it the
typed source snapshot drops Rust tests, so a ledger that tracks them can never
map those rows.

## Migrating an existing ledger

Pass `--source-map source-map.json` to infer implementation refs for imported
`ported`/`partial` rows that have none. The file contains
`{"vendor/upstream/foo.go": "src/foo.cr"}`; it maps reference paths, whereas
`--import-map` maps legacy declaration identities.

`import` accepts the standard `source_id/kind/status/crystal_refs/notes` header
and path/symbol ledgers (for example `id kind path symbol status - notes`).
Historical ID headers `source_api_id` and `source_test_id` work directly.
Missing or ambiguous identity columns fail with an input error. The importer
matches on canonical ID first, then `path`/`symbol` or `file:symbol`, then a
unique same-file kind suffix (bare legacy `const`/nested `class` names). Statuses,
references and notes are copied; the baseline's canonical IDs and kinds win.

A legacy ledger rarely matches the current vocabulary, so `import` maps it
instead of requiring hand edits: `--status-map LEGACY=CANONICAL` (repeatable)
for unknown statuses, `--ref-prefix PREFIX` to make root-relative references
resolve from `target_root`, and `--expand-dir-refs` to turn a directory
reference into its files. The result separates `unmatched_outside_scope` (the
ledger covers files the baseline scan did not, with `suggested_includes`) from
`unmatched_id_drift` (same scope, different ID), and counts each `status_map`
entry. A reference written as a declaration ID
(`src/style.cr::method::Style.x`) becomes a `path` implementation reference plus
a `symbol` target-symbol reference, so audit checks the file while the exact
declaration survives. Header detection accepts provenance comments such as
`# baseline=...` before the column row.

The importer does not validate references. Old ledgers often carry `-` or stale
directories there, so `audit` will fail `ported` rows until refs are backfilled.
That is intentional: imported statuses are claims, not evidence.

### Review and repair an import

Check the selected binary's `--help` for `--import-map`, `--report` and
`--require-complete` first. Protocol v1 or a newly installed skill is not proof
that an older cached binary supports them. Use a compatible verified binary or
build the app with the appropriate engine pin. Never remove strict flags just
to get an older binary to exit successfully.

Keep the original TSV and its full scope. Use a distinct output manifest and
`--report temp/import-review.json --require-complete`. An incomplete strict
import exits 1 with `import_incomplete`, writes the requested repair report and
leaves existing manifest bytes untouched. Do not switch the live ledger or
replace its gates on a partial import, even if audit passes on that candidate.

Read `result.migration_complete`, `unmatched_by_status`,
`untransferred_by_status`, `conflicts` and `mapping_report`. Each report row
keeps the original values, notes and references, row number, selected target,
match basis, outcome, reason and candidate IDs. `legacy_columns` explains the
original values; `provenance` records input paths, hashes and import rules.
Use distinct report paths when retaining review history. Check hashes before
comparing retries so input changes are explicit.

Create a reviewed identity map:

```json
{
  "version": 1,
  "mappings": {
    "lib/example.rb::func::call": "lib/example.rb::method::Example.call"
  }
}
```

Each destination must be one exact baseline ID. Explicit entries override
automatic matching and can bridge reviewed kind or owner changes. The file is
data; no executable Proc is loaded. Unknown destinations and malformed maps
fail with `invalid_import_map`; `unused_mappings` lists entries not applied.

Retry the entire original input, adding the map:

```bash
"$PORTING_BIN" import --config porting.json --baseline baseline.json \
  --tsv legacy.tsv --import-map import-map.json --out merged.json \
  --report temp/import-review.json --dry-run --require-complete
```

The requested report is written during a dry run, but the manifest is not.
Multiple legacy rows selecting one destination are conflicts: none of those
decisions overwrites the baseline decision. Choose the correct distinct targets
or resolve true duplicate decisions and their combined evidence in a reviewed
TSV copy. Rerun the full input; importing only pending rows over a partial result
would miss conflicts against earlier transfers. Do not invent baseline rows,
guess among repeated examples or narrow scope to make the import pass.

One legacy row cannot select several baseline IDs through `--import-map`. When
`ambiguous_identity` lists candidates that are all `#occ:` variants of the same
base ID, old discovery collapsed repeated same-name declarations (for example
two Go `init` functions) into one row and the combined decision applies to every
occurrence. Keep the original TSV frozen; in a reviewed TSV copy replace that
row with one identical row per exact baseline occurrence ID (same status,
references and notes), then rerun the complete reviewed input. Record both the
frozen original and reviewed copy hashes in the report/plan as provenance.

Relative paths in a temporary config resolve from the config file's directory.
For a temporary store, keep the temporary config at the repository root with
`inventory.path` pointing at the temp store (or use absolute paths), otherwise
`plans/parity_rules.yml` and generated snapshots resolve under `temp/`. Read the
reconcile output's `divergences` and `warnings` as advisory: unmapped test or
helper rows commonly report `falsely_ported`, and some languages report failed
test-provider warnings, while the gate is `status` `analyzed`/`partial` with
zero `diagnostics`. Do not downgrade `audit` or add speculative rules just to
clear advisory output.

When every row transfers, repeat without `--dry-run` to publish the merged
manifest. Seed a temporary store from it, run audit and reconciliation, then
export and compare the decisions/evidence with the seed before adopting it.
Audit may reveal stale references or a missing `documentation_refs` field on a
documented divergence. Repair those in a reviewed working copy with actual
rationale files; do not downgrade the status to evade the reference requirement.
Retain the originals and reviewed copies as provenance after switching to the
store workflow.

## Discovery-only languages

TypeScript, JavaScript, Ruby, C# and SML have tree-sitter declarations but no
typed extraction adapter. `reconcile --typed` builds a discovery snapshot for that
side, so matching and `plan` work without typed signatures or callable
surfaces. Expect `missing_signature` diagnostics from that side. Parser or
extractor failures reject the scan; repair them before using its outputs.
Failed reconciliation preserves the original config and generated files.

Configured Ruby discovery inventories modules/namespaces, assigned constants
and lexical RSpec example occurrences. Repeated, dynamic and anonymous examples
receive source-occurrence identities; a loop is not expanded into runtime tests.
`test_inventory: "source_occurrences"` and
`runtime_test_coverage_complete: false` make that boundary explicit. Provider
reports can remain partial with runtime limitations while source discovery
succeeds. Preserve those diagnostics and the full ledger scope. Corrected Ruby
kind/owner identities need reviewed import mappings; the default legacy library
API keeps its old projection. Verify the selected engine build includes these
fixes rather than assuming every release or local shard pin has them.

## Ordinary changes

`update` accepts `missing`, `in_progress`, `partial`, `skipped` and
`intentional_divergence`, plus `notes` and editable references
(`implementation`, `target_symbol`, `test`, `documentation`). `skipped` requires
nonblank notes; `intentional_divergence` requires nonblank notes and a
documentation reference. Both non-work statuses are terminal and omitted from
`worklist`/`plan`: ordinary updates cannot replace a terminal status, including
with the same value. To add or edit notes/references on an existing `skipped` or
`intentional_divergence` row, omit `status` from `patch`. The example below
assigns an ordinary status:

```json
{
  "version": 1,
  "id": "src/add.go::function::Add",
  "expected_revision": {"project_id": "<from inventory>", "number": 0},
  "operation_id": "add-refs-1",
  "patch": {
    "status": "partial",
    "references": [
      {"role": "implementation", "locator": "src/add.cr", "scheme": "path"}
    ]
  },
  "dry_run": false
}
```

`dry_run: true` returns the changeset without writing. Reusing an
`operation_id` is idempotent; a stale `expected_revision` is a conflict. Export
the manifest after a batch of updates.

## Verification and completion

`ported` comes only from `complete`. Verification requires a configured
`workflow.verification` profile and policy, the SQLite backend, and the process
backend (macOS or glibc Linux).

```json
{"version": 1, "id": "src/add.go::function::Add",
 "expected_revision": {"project_id": "<from inventory>", "number": 2},
 "check_ids": ["suite"]}
```

```json
{"version": 1, "id": "src/add.go::function::Add",
 "expected_revision": {"project_id": "<from inventory>", "number": 2},
 "operation_id": "complete-add",
 "evidence": "<sha256 from verify>",
 "dry_run": true}
```

Run `complete` with `dry_run: true` first. A completion is rejected when source
or target inputs changed after the receipt. Commit the receipts directory so a
fresh clone can assess evidence. See the pinned
[command guide](https://github.com/dsisnero/chiasmus.cr/blob/c6f9f43792e73636fd71c724dbaf89f976e194eb/docs/PORTING-CLI.md)
for profile and policy records.

## Vendor baseline changes

1. Keep the current export at `plans/inventory/<language>_baseline.prev.json`.

2. Move the vendor pin.

3. Run `baseline` again. Every row starts `missing`; it is a manifest,
   not a ledger update.

4. Configure `workflow.refresh.old_manifest` and `new_manifest` as
   `{"path", "sha256"}` artifacts and run `refresh`. When `vendor-diff
   --emit-refresh DIR` produced the artifacts, apply the generated refresh and
   planning scope with:

   ```bash
   "$PORTING_BIN" scope --config porting.json --from DIR --dry-run
   "$PORTING_BIN" scope --config porting.json --from DIR
   ```

   `--scope FILE` and `--refresh FILE` apply explicit artifacts instead. The
   command writes the config atomically and preserves other workflow fields.

5. Review the proposal. Apply the identity changes with `migrate`:

```json
{
  "version": 1,
  "old_id": "src/old.go::type::Old",
  "new_id": "src/new.go::type::New",
  "proposal_sha256": "<from refresh>",
  "reviewer": "<name>",
  "basis": "<why these identities are the same>",
  "mappings": [{"old_id": "src/old.go::type::Old", "new_id": "src/new.go::type::New"}],
  "expected_revision": {"project_id": "<from inventory>", "number": 4},
  "operation_id": "migrate-old",
  "dry_run": true
}
```

`refresh` and `migrate` require the SQLite backend and a store initialized with
reviewed migration. Never append rows across baselines; keep one manifest per
release and retire rows through a reviewed proposal. A retire-only proposal
(retirements with no correspondence) uses an empty `mappings` list and omits
`new_id` (or sends `null`); `--emit-refresh` writes that request template when
no unambiguous pair exists.

`vendor-diff` defaults `--from` to the ledger's recorded
`baseline.source_revision`, inherits the configured native source scope when
path flags are omitted, includes test declarations in snapshots when
`--include-tests` is passed, counts additions outside the ledger's tracked path
roots as `added_outside_scope` unless `--include-untracked` is passed, and
reports `files` (category counts plus SHA-256 old/new hashes for data/build
changes such as `models.json` and `Cargo.toml`, filtered to the same scope).
Discovery-only language snapshots carry per-declaration source content hashes
so modified C#/Ruby/TS/JS declarations still appear as `changed` even without
typed signatures. `migrate-request.json` maps every carried move, including
renamed or owner-changed declarations.

After a re-pin, turn `stale-completion.json` into a worklist joined with the
live ledger and verification configuration:

```bash
"$PORTING_BIN" stale --config porting.json \
  --file <stale-completion.json> [--limit N]
```

The result reports pending, certified and non-work rows, missing ledger
identities, missing completion policies, per-row references, old/new
signatures, whether the verification profile and completion policy are
configured, and action hints. Moves with changed signatures are included in the
stale list. A row with a current-baseline completion receipt is `certified`
with its evidence SHA-256. A stale row keeps its recorded status until its port
is updated and evidence is re-verified; do not demote `ported` with ordinary
`update`.

## Exit status

| Status | Meaning |
| --- | --- |
| 0 | success |
| 1 | operation failure, failed verification, rejected completion |
| 2 | invalid usage, malformed config or request |
| 3 | capability unavailable (wrong build, missing grammar, unsupported platform) |
