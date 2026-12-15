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

`plans/parity.md` can be generated from the SQLite plan overlay so only the
focus and ordered next queue are maintained, never duplicated row facts:

```sh
bin/porting plan-doc --config porting.json --init
bin/porting plan-doc --config porting.json --request temp/plan.json
bin/porting plan-doc --config porting.json --out plans/parity.md
bin/porting plan-doc --config porting.json --file plans/parity.md --check
```

A legacy ledger rarely matches the current vocabulary exactly. `import` accepts
`--status-map LEGACY=CANONICAL` (repeatable) for statuses the store does not
know (`skipped`, `intentional_divergence`), `--ref-prefix PREFIX` to align
root-relative references with `target_root`, and `--expand-dir-refs` to replace
a directory reference with the files it contains. A reference written as a
declaration ID (`src/style.cr::method::Style.x`) is split into a `path`
implementation reference plus a `symbol` target-symbol reference, so audit
validates the file and the exact declaration is preserved. Its result separates
`unmatched_outside_scope` rows from `unmatched_id_drift` and lists the
`suggested_includes` the ledger implies.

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
snapshots and the report for review. To compare saved snapshots instead:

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
`stale-completion.json`. Rows whose upstream declaration changed keep their
recorded status until re-verified — ordinary `update` cannot replace `ported` —
so `stale-completion.json` is the re-verification list.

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
