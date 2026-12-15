# Workflows

Every command writes one versioned JSON envelope to stdout, or a versioned error
to stderr. Never parse human text.

## Store lifecycle

```bash
# 1. discover the source and write the seed manifest
"$PORTING_BIN" baseline --config porting.json --language go \
  --out plans/inventory/go_baseline.json

# 2. merge an existing curated ledger, when one exists
"$PORTING_BIN" import --config porting.json \
  --baseline plans/inventory/go_baseline.json \
  --tsv plans/inventory/legacy.tsv \
  --out plans/inventory/go_baseline.merged.json

# 3. create the SQLite ledger from the seed
"$PORTING_BIN" initialize --config porting.json --request temp/init.json

# 4. after workflow changes, export the ledger for review
"$PORTING_BIN" export --config porting.json \
  --out plans/inventory/go_baseline.json
```

The initialize request accepts `"completion": true` to opt into completion
policy and `"reviewed_migration": true` to opt into reviewed migrations.
Reviewed migration also requires `workflow.refresh` in `porting.json`.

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

Pass `--source-map {"vendor/upstream/foo.go": "src/foo.cr"}` to infer
implementation refs for imported `ported`/`partial` rows that have none.

`import` accepts the standard `source_id/kind/status/crystal_refs/notes` header
and path/symbol ledgers (for example `id kind path symbol status - notes`). It
matches on canonical ID first, then `path`/`symbol` or `file:symbol`. Statuses,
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

## Discovery-only languages

TypeScript and JavaScript have tree-sitter declarations but no typed
extraction adapter. `reconcile --typed` builds a discovery snapshot for that
side, so matching and `plan` work without typed signatures or callable
surfaces. Expect `missing_signature` diagnostics from that side. Incomplete
discovery or typed extraction fails the command; repair the scan before using
its outputs. Failed reconciliation preserves the original config and generated
files.

## Plan document

`plan-doc` maintains a small SQLite plan overlay (`plan_state`, `plan_items`,
`plan_operations`) without changing `project.revision` or any ledger row. The
plan stores only `focus` and an ordered `next` queue; row facts stay in the
ledger and are rendered on demand into `plans/parity.md` plus a generated row
index under `plans/generated/parity/<language>/rows.md`.

```bash
"$PORTING_BIN" plan-doc --config porting.json --init
"$PORTING_BIN" plan-doc --config porting.json --request temp/plan.json
"$PORTING_BIN" plan-doc --config porting.json --out plans/parity.md
"$PORTING_BIN" plan-doc --config porting.json --file plans/parity.md --check
"$PORTING_BIN" plan-doc --config porting.json --export plans/generated/parity/plan.json
"$PORTING_BIN" plan-doc --config porting.json --seed plans/generated/parity/plan.json
"$PORTING_BIN" plan-doc --config porting.json --link-id '<row-id>'
```

The mutation request uses the same revision/idempotency shape as `update`:

```json
{
  "version": 1,
  "operation_id": "plan-1",
  "expected_revision": {"project_id": "<from plan-doc>", "number": 0},
  "dry_run": false,
  "patch": {
    "focus": "Finish the current parity gaps",
    "add": [{"row_id": "<row-id>", "text": "optional short action"}],
    "update": [{"id": "item-1", "text": "changed"}],
    "remove": ["item-2"],
    "order": ["item-1"]
  }
}
```

Plan patch fields are closed: unknown fields fail, row IDs must be active exact
or reviewed-alias IDs, and duplicate row references are rejected. `--check`
fails when the checked-in Markdown or row index is stale, a row reference is
missing, or the rendered plan exceeds the 200-line/16 KB budget. Row status and
notes changes continue to use `update`/`complete`, never `plan-doc`.

## Ordinary changes

`update` accepts only `missing`, `in_progress` and `partial`, plus `notes` and
editable references:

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
   `{"path", "sha256"}` artifacts and run `refresh`.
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
release and retire rows through a reviewed proposal.

## Exit status

| Status | Meaning |
| --- | --- |
| 0 | success |
| 1 | operation failure, failed verification, rejected completion |
| 2 | invalid usage, malformed config or request |
| 3 | capability unavailable (wrong build, missing grammar, unsupported platform) |
