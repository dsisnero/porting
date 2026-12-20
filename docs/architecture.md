# Architecture

## Purpose

`porting` is a standalone command that tracks and verifies source-code ports. It
reads inventories, reconciles source and target declarations, and produces
plans. The command is a thin application shell over the Porting engine that
lives in the pinned Chiasmus shard.

## Boundary

The repository intentionally contains almost no engine code:

```text
src/porting.cr       requires chiasmus/porting (the engine)
src/porting_cli.cr   requires the engine CLI and exits with its status
spec/                characterization specs that run bin/porting
```

`src/porting.cr` re-exports the engine so the specs can load the same code the
executable uses. `src/porting_cli.cr` is the only entrypoint: it calls
`Porting::App.run(ARGV, program_name: "porting")` and exits with the returned
status. The app layer delegates engine commands to `Porting::CLI` and adds the
ledger projections (`baseline`, `audit`, `export`, `reconcile --typed`).

The engine is installed by Shards into `lib/chiasmus`, pinned in `shard.yml` and
`shard.lock`. Chiasmus does not depend on this app; the dependency points one
way. The engine owns discovery, typed extraction, matching, planning and
completion. The app owns CLI dispatch and the manifest/snapshot projections in
`src/porting/`. Do not copy engine behavior into the app; fix it in Chiasmus,
then move the pin.

## Layers

| Layer | Location | Responsibility |
| --- | --- | --- |
| Entrypoint | `src/porting_cli.cr` | program name, exit status |
| App dispatch | `src/porting/app.cr` | app commands, capabilities, envelopes |
| App projections | `src/porting/catalog.cr`, `manifest.cr`, `audit.cr`, `stale_report.cr`, `vendor_files.cr` | canonical kinds, baseline/snapshot JSON, ledger audit, stale-completion worklist, vendor file-change summary |
| Engine | `lib/chiasmus/src/porting/` | inventory, discovery, reconciliation, completion, migration, planning |
| CLI adapter | `lib/chiasmus/src/porting/cli*` | argument parsing, versioned envelopes |
| Inventory | `lib/chiasmus/src/porting/inventory/` | `legacy_tsv`, `json`, `sqlite` readers |
| Project state | `lib/chiasmus/src/porting/project/` | persistent store, receipts |
| Backends | compile-time flags | `porting_native`, `porting_sqlite`, `porting_process` |

The engine is also exposed as `chiasmus-porting` inside Chiasmus; this app and
that entrypoint share the same implementation. See the
[Chiasmus command guide](https://github.com/dsisnero/chiasmus.cr/blob/c6f9f43792e73636fd71c724dbaf89f976e194eb/docs/PORTING-CLI.md)
for the configuration schema, request shapes and workflow semantics.

## Protocol

Every successful command writes one JSON envelope to stdout:

```json
{"version":1,"command":"inventory","config_sha256":"...","result":{}}
```

Failures write a versioned error envelope to stderr with `code`, `message` and
optional `details`. Exit statuses are part of the contract:

| Status | Meaning |
| --- | --- |
| 0 | success |
| 1 | operation failure |
| 2 | invalid usage or input |
| 3 | unavailable capability |

The capability string is `porting.cli-v1`, reported by
`bin/porting capabilities` together with the compiled backend flags.

## Build-time backends

Backends are selected at compile time, not runtime:

- `-Dporting_native` adds tree-sitter discovery. It needs the tree-sitter
  runtime and explicitly configured, prebuilt grammars.
- `-Dporting_sqlite` adds persistent project state and receipts.
- Typed extraction requires both `porting_native` and `porting_sqlite`.
- `-Dporting_process` adds process-backed verification on macOS or glibc Linux.

The default build supports `inventory`, `reconcile`, `refresh` and `plan` using
the standard library and the shard dependencies only.

## Configuration

Project commands take `--config FILE`; paths resolve from the config file's
directory, not the working directory. The config is a strict `version: 1` JSON
object with `source_root`, `target_root`, and optional `inventory`, `native` and
`workflow` objects. Duplicate and unknown fields fail. The result records the
SHA-256 of the exact config bytes.
