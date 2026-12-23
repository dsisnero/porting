# Porting

`porting` is a standalone command for tracking and verifying source-code ports.
It reads inventories, reconciles declarations and plans work. Optional backends
add syntax-tree discovery, persistent project state and execution-backed
completion. The command uses the Porting engine from
[Chiasmus](https://github.com/dsisnero/chiasmus.cr). The app depends on the
Chiasmus shard; its engine is not copied here and Chiasmus does not depend on
this app.

## Build

Install Crystal 1.22.3 or later with Shards, then run:

```sh
git clone https://github.com/dsisnero/porting.git
cd porting
shards install --skip-postinstall --skip-executables
make build
bin/porting capabilities
```

On Windows, the executable is `bin/porting.exe`. The default build supports
`inventory`, `reconcile`, `refresh`, `plan`, and `export`. The parity commands
`baseline`, `audit`, and `reconcile --typed` need native discovery and SQLite.

To enable additional backends, build with the corresponding flags:

```sh
make build-full
bin/porting capabilities
```

Native discovery requires the tree-sitter runtime and prebuilt language
grammars. SQLite storage requires the SQLite runtime. Typed extraction needs
both backends. Process-backed verification requires macOS or glibc Linux.
Check `capabilities` to see what your binary supports.

For a local grammar bundle, install the tree-sitter CLI and run:

```sh
make grammars
```

This builds the pinned languages from `grammars/manifest.json` into `./grammars`,
which the CLI finds automatically. Release archives include the same bundle.

## Read a project inventory

Save a versioned JSON configuration such as `porting.json` alongside your
inventory. Paths resolve from the configuration file's directory.

```json
{
  "version": 1,
  "source_root": "vendor/upstream",
  "target_root": ".",
  "inventory": {"format": "legacy_tsv", "path": "plans/inventory.tsv"}
}
```

```sh
bin/porting inventory --config porting.json
```

Commands emit a versioned JSON result on stdout or a versioned error on stderr.
See the
[Chiasmus command guide](https://github.com/dsisnero/chiasmus.cr/blob/c6f9f43792e73636fd71c724dbaf89f976e194eb/docs/PORTING-CLI.md)
for configuration, inventory formats, command requests and workflow examples.

## Run the parity workflow

The parity commands keep the SQLite project store as the live ledger and use a
generated JSON manifest as the seed and review export:

```sh
bin/porting baseline --config porting.json --language go \
  --out plans/inventory/go_baseline.json
bin/porting import --config porting.json \
  --baseline plans/inventory/go_baseline.json \
  --tsv plans/inventory/legacy.tsv \
  --out plans/inventory/go_baseline.merged.json
# Configure initialize to seed from the imported .merged.json when importing.
bin/porting initialize --config porting.json --request temp/init.json
bin/porting audit --config porting.json --language go
bin/porting reconcile --typed --config porting.json --source-language go
bin/porting worklist --config porting.json --limit 20
bin/porting plan --config porting.json
bin/porting export --config porting.json \
  --out plans/inventory/go_baseline.json
```

Canonical statuses are `missing`, `in_progress`, `partial`, `ported`,
`skipped` and `intentional_divergence`. `skipped` requires nonblank notes;
`intentional_divergence` requires nonblank notes plus a `documentation`
reference. Both are terminal non-work states: `worklist` and `plan` omit them.
`update` can assign the non-work statuses from an ordinary state, but cannot
reassign a terminal status (even to the same value); omit `status` from the
patch to edit notes or references on an existing terminal row.

A legacy ledger rarely matches the current vocabulary exactly. `import` accepts
`--status-map LEGACY=CANONICAL` (repeatable) for legacy status names the store
does not know, `--ref-prefix PREFIX` to align root-relative references with
`target_root`, and `--expand-dir-refs` to replace a directory reference with
the files it contains. A reference written as a
declaration ID (`src/style.cr::method::Style.x`) is split into a `path`
implementation reference plus a `symbol` target-symbol reference, so audit
validates the file and the exact declaration is preserved. Its result separates
`unmatched_outside_scope` rows from `unmatched_id_drift` and lists the
`suggested_includes` the ledger implies.

Legacy ID columns `source_id`, `id`, `source_api_id` and `source_test_id` are
accepted. Missing or ambiguous identity columns fail with an input error.
Matching tries exact canonical IDs, then path/symbol, then a unique same-file
kind suffix (`...::const::NAME` → `Class.NAME`, `...::class::Inner` →
`Outer.Inner`) before reporting `ambiguous_identity` or `identity_not_found`.
For reviewed identity changes, pass `--import-map plans/import-map.json`:

```json
{
  "version": 1,
  "mappings": {
    "lib/example.rb::func::call": "lib/example.rb::method::Example.call"
  }
}
```

Each entry selects one exact ID in the baseline and overrides automatic
matching for that legacy ID. Maps can explicitly bridge kind and owner changes;
they cannot execute code or expand one legacy decision onto multiple rows.
Unknown destinations fail. Unused entries are listed in `unused_mappings`.
If multiple input rows select one destination, all are reported as conflicts
and that destination keeps its baseline decision.

Import results include `migration_complete`, `legacy_rows`,
`unmatched_by_status`, `untransferred_by_status` and a per-row `mapping_report`
with the selected destination, match basis, outcome, reason and candidates.
Default imports can publish a partial result. Add `--require-complete` to fail
with exit 1 and error code `import_incomplete` unless every legacy row transfers.
The error details include the report; failed strict imports leave existing
output untouched. `--dry-run` checks the same rules without writing a manifest.
A successful audit validates the resulting ledger, not preservation of
unmatched legacy decisions. Imported statuses remain recorded claims.

Use `--report temp/import-review.json` to keep a repair report, including on
strict failure or a dry run. It uses the same versioned envelope as a successful
import. Each row retains its original values, notes and references; the report
also records column names, input paths and SHA-256 hashes, and the import rules.
Reports are replaced atomically and must use a path separate from inputs and
the output manifest.

To finish an import, keep the original TSV and edit the reviewed map, then run:

```sh
bin/porting import --config porting.json --baseline baseline.json \
  --tsv legacy.tsv --import-map import-map.json --out merged.json \
  --report temp/import-review.json --require-complete --dry-run
# Inspect mapping_report and repair unresolved or conflicting selections.
# Repeat without --dry-run to publish once migration_complete is true.
```

For a conflict, select distinct correct destinations. If the legacy rows are
genuine duplicates, resolve their decisions and evidence in a reviewed copy of
the TSV and rerun the complete import; do not import only the pending rows over
the partial result. Conversely, when `ambiguous_identity` lists only `#occ:`
variants of one base ID (old discovery collapsed repeated same-name
declarations such as Go `init` into one row), keep the original TSV frozen and
replace that row in a reviewed TSV copy with one identical row per exact
baseline ID; an import map maps one legacy row to one destination. Retain
separate report filenames and both copies' hashes as provenance when keeping
review history. A missing declaration still needs discovery repaired or its
identity reviewed before it can transfer; the import map cannot invent baseline
rows.

`reconcile --typed` accepts `--include-tests` to map test declarations when the
ledger tracks them; `baseline` and `audit` accept the same flag.

When the source root also contains vendored, example or generated trees, declare
the curated set in the config and `audit` only requires rows for those symbols:

```json
{"workflow": {"planning": {"scope": ["vendor/huh/form.go::function::NewForm"]}}}
```

For a large curated ledger, point `scope` at a JSON array instead of inlining it:

```json
{"workflow": {"planning": {"scope": "plans/inventory/rust_scope.json"}}}
```

`audit`, `inventory` and `plan` read that file; `reconcile` writes the resolved
ids back inline, so regenerate the scope or reseed after a reconcile.

Rows outside the scope are reported as a warning, and a scoped id that discovery
never sees is an error. Every scope must contain nonblank strings and be
nonempty. File-backed scopes work in audit, reconciliation and planning.
Typed reconciliation preserves the configured scope unless `--scope` overrides
it. Audit reuses the include/exclude paths recorded by baseline.

Baseline, audit and typed reconciliation fail if any scanned file cannot be
parsed or extracted. Failed reconciliation preserves the config and existing
outputs. Successful reconciliation updates snapshots, report and config after
the engine validates the staged inputs.

Full builds use the same qualified declaration IDs in baseline, audit and
typed snapshots. Overloads receive disambiguating engine IDs. When the engine
only distinguishes occurrences (for example Java variadic overloads), IDs
include an occurrence suffix and can change when declarations move. Regenerate
and review older baselines with bare Rust names before using typed
reconciliation; apply reviewed migrations to an existing store.

`worklist` accepts a raw analyzed/partial reconciliation report or its versioned
CLI envelope. Invalid reports and nonpositive/noninteger `--limit` values fail
with a JSON input error.

`worklist` is code-first: it lists only units the ledger tracks and skips test
and namespace rows. Pass `--include-tests` to include inventory kinds and
`--include-untracked` to see discovered symbols that have no ledger row.

After moving a vendor pin, point at the two git refs and let the CLI snapshot
them in temporary worktrees (the checkout is untouched):

```sh
bin/porting vendor-diff --config porting.json --language rust \
  --from v0.44.0 --to v0.47.2 --limit 20
```

It runs the same classification as `vendor-report`; `--out DIR` also writes both
snapshots, the report and a file-change summary for review. `--from` defaults
to the ledger's recorded `baseline.source_revision`; configured native source
scope (`native.scope.include_paths`/`exclude_patterns`) is inherited when
`--include`/`--exclude` are omitted; `--include-tests` includes test
declarations in both snapshots; `--include-untracked` also lists additions
outside the ledger's tracked path roots (`src`/`tests` here); the default
summary reports those as `added_outside_scope`. `result.files` reports
changed/added/deleted counts by category and SHA-256 hashes for changed
data/build files such as `src/catalog/models.json` and `Cargo.toml`, scoped to
the same include/exclude paths. For discovery-only languages (TypeScript,
JavaScript, Ruby, C#, SML), changed declarations are detected by per-declaration
source SHA-256 fingerprints (`old_content_sha256`/`new_content_sha256`) in the
vendor snapshots, because those adapters do not extract typed signatures.
To compare saved snapshots instead:

```sh
bin/porting vendor-report --config porting.json \
  --old plans/generated/parity/go/source.v1.2.0.entities.json \
  --new plans/generated/parity/go/reconciliation.json/source.entities.json \
  --limit 20
```

It reports `changed` (same declaration, new signature; `ported` rows first),
`moved` (same kind and name under a new id), `retired` (declaration gone
upstream) and `added` (new declaration outside the ledger).

`--emit-refresh DIR` writes the old/new manifests, the `workflow.refresh`
block, the proposal, the curated scope, a `migrate-request.json` template and
`stale-completion.json`. For a refresh-enabled SQLite ledger, the old manifest
reuses the store's exact active manifest bytes so its pinned fingerprint
matches `refresh`. Rows whose upstream declaration changed keep their
recorded status until re-verified — ordinary `update` cannot replace `ported` —
so `stale-completion.json` is the re-verification list. Each stale row records
its kind, priority, reasons, source path, old/new signature and ledger
references; moved declarations whose signature changed are included too.
`migrate-request.json` maps every carried move, including renamed/owner-changed
moves that the generic proposal correspondence cannot infer. When no move or
correspondence exists but retirements do, the emitted request is retire-only:
`old_id` is the first retired ID, `new_id` is `null`, and `mappings` is empty.

`porting stale --config porting.json --file stale-completion.json` joins that
list with the live ledger and configured verification profile/policies. It
reports pending rows, certified rows, non-work rows, missing ledger identities,
missing completion policies, action hints and the target references for each
changed declaration. A row with a current-baseline completion receipt is marked
`state: "certified"` with its evidence SHA-256; `--limit N` truncates the
returned rows.

`porting scope --config porting.json --from DIR` updates the config's
`workflow.refresh` block and `workflow.planning.scope` from an emitted refresh
directory (`refresh.json` and `scope.json`). Use `--scope FILE --refresh FILE`
to apply them explicitly, or `--dry-run` to inspect the validation result.

`baseline`, `audit` and `reconcile --typed` need native discovery and a grammar
bundle. Release archives include the pinned bundle under `grammars/` next to the
binary; set `PORTING_GRAMMAR_DIR` only for a custom bundle. The `porting-parity`
skill documents the full workflow and ships a verified release resolver. The
resolver requires GitHub CLI (`gh`) and Ruby 2.6 or later, takes the newest
published release that ships the host archive, verifies cached files against
the manifest, and publishes fresh cache entries only after checksum and
manifest verification: [skills/porting-parity](skills/porting-parity/SKILL.md).

## Documentation

- [Architecture](docs/architecture.md) — app/engine boundary and protocol
- [Development](docs/development.md) — setup, backends, pin management
- [Coding Guidelines](docs/coding-guidelines.md)
- [Testing](docs/testing.md)
- [PR Workflow](docs/pr-workflow.md)
- [Resuming work](docs/resuming.md)
- [Skills](skills/README.md) — installable parity workflow

## Development

Run the checks from the repository root:

```sh
make lint
make test
```

`make test` builds `bin/porting` first because the specs execute the binary.
See [docs/development.md](docs/development.md) for prerequisites, optional
backend builds, local engine overrides and moving the Chiasmus pin.
