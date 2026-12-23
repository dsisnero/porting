# Ledger model

The live ledger is the SQLite project store at `plans/project/`. A generated
JSON manifest at `plans/inventory/<language>_baseline.json` is the seed and the
reviewable export. There is no TSV and no `.metadata.json` sidecar.

The store is the only place that carries revisions, references and completion
evidence. The JSON manifest is produced by discovery and can be regenerated;
review changes by exporting the store after each workflow batch.

## Store versus manifest

| Artifact | Role | Committed |
| --- | --- | --- |
| `plans/project/` | live ledger, revisions, evidence | no; ignore it |
| `plans/inventory/<language>_baseline.json` | seed and review export | yes |
| `plans/generated/parity/<language>/` | snapshots and reports | yes, if useful |
| receipts directory | verification evidence | yes, when completion is enabled |

A fresh clone initializes the store from the committed manifest. Do not edit
the manifest to change status; change the store and export again.

## Manifest shape

```json
{
  "schema_version": 1,
  "baseline": {
    "source_revision": "<vendor commit>",
    "source_manifest_sha256": "<hash of the discovered ID set>",
    "parser_mode": "tree-sitter"
  },
  "scope": {"include_paths": ["."], "exclude_patterns": []},
  "kinds": ["constant", "function", "type"],
  "rows": [
    {
      "id": "src/add.go::function::Add",
      "subject": {"kind": "function", "name": "Add"},
      "decision": {"recorded_status": "missing"},
      "references": []
    }
  ]
}
```

`porting` validates the document on read: schema version, unique IDs, nonblank
subject kind and reference shape. The skill's check adds the workflow rules.

## Canonical kinds

Discovery reports native labels. The baseline maps them to a small
language-neutral set and drops auxiliary captures.

| Canonical | Native labels |
| --- | --- |
| `type` | class, struct, record, enum, type, union, lib |
| `interface` | interface, trait, protocol |
| `function` | func, function |
| `method` | method |
| `constructor` | ctor, constructor |
| `constant` | const, constant, enum_member |
| `namespace` | module, mod, namespace |
| `macro` | macro |
| `test` | test |

A `definition.` prefix maps through the suffix (`definition.class` becomes
`type`, `definition.enum` becomes `type`, `definition.constructor` becomes
`constructor`). Dropped: `package`, `field`, `params`, `return_type`,
`reference.*`, unknown `definition.*` labels such as `definition.import`, and
any other label not in the table.

## IDs and names

An ID is `{file}::{canonical_kind}::{name}`, where `name` is the discovery name
or typed qualified name (`Counter.Increment` for a Go method).
Overloads include engine declaration IDs; indistinguishable semantic IDs use occurrence
IDs that can change when the declaration moves. An ID is an opaque exact key;
do not parse it to infer status.

`subject.name` is the fallback identity when reconciliation cannot match an
exact ID. The baseline writes the discovery name there, which is what makes Go
methods and Java qualified names line up.

## Statuses

| Status | Meaning | Who writes it |
| --- | --- | --- |
| `missing` | discovered, not started | seed, `update` |
| `in_progress` | work started | `update` |
| `partial` | some behavior ported | `update` |
| `ported` | evidence-backed completion | `complete` only |
| `skipped` | deliberately not ported; requires nonblank notes | `update` |
| `intentional_divergence` | deliberate difference; requires nonblank notes and a `documentation` reference | `update` |

`skipped` and `intentional_divergence` are terminal non-work states: ordinary
updates can assign them from an ordinary status, but cannot replace them (even
with the same value), and `worklist`/`plan` omit them. Their notes and editable
references can still be changed by omitting `status` from the update patch.
Retire a dropped or renamed symbol with `migrate`; use these statuses when the
source declaration still exists but is intentionally not ported or behaves
differently.

## References

A reference is `{"role", "locator", "scheme"}`. Use `scheme: "path"` for
repository files and a locator relative to `target_root`.

- `role: implementation` — the Crystal file or symbol that ports the source.
- `role: test` — a spec or fixture.
- `role: documentation` — a file documenting an intentional divergence.
- `role: target_symbol` — an exact target identity when it differs from the
  file path.

The check requires at least one nonplaceholder reference for `ported` and
`partial`, and a documentation reference for `intentional_divergence` (plus
notes for both `intentional_divergence` and `skipped`). Implementation, test
and documentation references must be files; `update` can edit all three roles.
Target-symbol references carry a nonblank identity; the engine validates their
execution/completion meaning. Audit rejects
paths that escape `target_root`, and rejects missing paths. Line anchors are
advisory; reference the file, not a line range.

## Gates

`porting audit` fails when:

- the schema, status, kind or reference shape is invalid;
- an ID is duplicated;
- a discovered symbol is missing from the ledger;
- a ledger row is no longer discovered (resolve it with `refresh`/`migrate`);
- a reference does not exist.

The declared `kinds` deliberately selects the tracked set. Other kinds are
outside that set; widen it and regenerate the baseline to start tracking them.

Pass `--include-tests` to `baseline` and `audit` to add test-scoped discovery
items as `test` rows. Use `--kinds` to narrow the tracked canonical set;
regenerate the baseline after changing it.

This gate checks shape and drift. Execution evidence is checked by the engine's
`check` and `complete` commands, not by `audit`.
