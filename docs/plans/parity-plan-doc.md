# Option 1 implementation plan: SQLite-backed `plans/parity.md`

> **Status:** implemented (`plan-doc` command, SQLite plan overlay, tests); this
> document remains the design record.
>
> **Scope:** add a small plan overlay to the existing SQLite project store and
> generate `plans/parity.md` from it. The plan layer owns only **focus** and
> the **ordered next queue**. Ledger status, notes, references, evidence,
> reconciliation results and row history remain in `ledger_rows` and the
> existing row update/complete APIs.

## 1. Boundary and non-duplication rule

`plans/parity.md` is generated; it is not an editable ledger copy.

| Concern | Owner |
| --- | --- |
| Symbol status, notes, refs, completion evidence | SQLite ledger / `update` / `complete` |
| Reconciliation mapping and diagnostics | `reconcile` report |
| Ordered worklist suggestions | `worklist` / `plan` |
| Current focus and ordered next queue | plan overlay (`plan_state`, `plan_items`) |
| Rendered handoff document | `plan-doc` renderer output (`plans/parity.md`) |
| Historical evidence and completed chunks | existing `plans/parity-history.md` / receipts |

Rules:

- A plan item references a ledger row by exact `row_id` (or reviewed alias).
  It never stores row status, notes, references or evidence.
- Row decisions that need recording are written with the existing ledger
  `update` request (`patch.notes`), not the plan API.
- Plan mutations do not touch `ledger_rows`, do not change `project.revision`,
  and do not invalidate row operation receipts.
- Row mutations do not touch plan tables. A subsequent render/check refreshes
  any derived row status shown in the Markdown.
- No hand-maintained counts, gate output, reports list or history in
  `plans/parity.md`. Only `focus`, `next` queue data and derived references
  are rendered.

## 2. SQLite shape

Add three additive tables to the existing store database without changing
`PRAGMA user_version`, so existing v1–v3 ledger semantics, row revisions, seeds
and operation receipts stay untouched. The overlay is created explicitly by
`plan-doc --init` (or `--seed`) and records its own `schema_version = 1` in
`plan_state`.

```sql
CREATE TABLE plan_state (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  revision INTEGER NOT NULL CHECK (revision >= 0),
  focus TEXT NOT NULL DEFAULT ''
);

CREATE TABLE plan_items (
  id TEXT PRIMARY KEY NOT NULL COLLATE BINARY,
  position INTEGER NOT NULL UNIQUE CHECK (position > 0),
  row_id TEXT REFERENCES ledger_rows(id),
  text TEXT NOT NULL DEFAULT '',
  CHECK (row_id IS NOT NULL OR text <> '')
);

CREATE TABLE plan_operations (
  operation_id TEXT PRIMARY KEY NOT NULL COLLATE BINARY,
  revision_after INTEGER NOT NULL UNIQUE,
  changeset_json TEXT NOT NULL,
  receipt_json TEXT NOT NULL
);
```

- `plan_state` starts at revision 0 with empty focus. `plan_items` is ordered
  by `position`; positions are normalized contiguously after every mutation.
- A non-null `row_id` must resolve to an active ledger row; it is kept unique
  so the same row is not queued twice. A task item (`row_id` null) requires
  short `text`.
- `plan_operations` mirrors the existing idempotency/receipt pattern:
  `operation_id`, `expected_revision` (plan revision, not ledger revision),
  `dry_run`, conflict on reused operation id with different payload.
- Plan tables use `CREATE TABLE IF NOT EXISTS`; `--init` is idempotent and
  preserves existing plan state. `plan_operations` is a separate idempotency
  log, so plan and ledger operations never share revisions or receipts.

## 3. API surface

Add one app command, `porting plan-doc`, rather than a second ledger:

```text
porting plan-doc --config porting.json
    Show current plan JSON (revision, focus, ordered items).

porting plan-doc --config porting.json --request temp/plan.json
    Apply a dry-run or committed plan mutation.

porting plan-doc --config porting.json --out plans/parity.md
    Render the Markdown handoff and row links.

porting plan-doc --config porting.json --file plans/parity.md --check
    Fail when the file is stale, has bad links/IDs or exceeds budget.

porting plan-doc --config porting.json --export plans/generated/parity/plan.json
    Write the reviewable plan export.

porting plan-doc --config porting.json --init
    Upgrade or create the empty plan overlay without touching ledger rows.

porting plan-doc --config porting.json --seed plans/generated/parity/plan.json
    Upgrade/create the plan overlay and load the committed plan state.

porting plan-doc --config porting.json --link-id <row-id>
    Return the stable Markdown link for a ledger row.
```

### Mutation request

The request modifies only plan fields; unknown fields fail with `invalid_input`.
Using the schema `version: 1` and the existing envelope/protocol:

```json
{
  "version": 1,
  "operation_id": "plan-2026-12-14-1",
  "expected_revision": {"project_id": "<store project id>", "number": 3},
  "dry_run": false,
  "patch": {
    "focus": "Finish the v2 parity gaps",
    "add": [
      {"row_id": "form.go::method::Form.Get", "text": "finish value accessors"}
    ],
    "update": [
      {"id": "<plan-item-id>", "text": "updated action"}
    ],
    "remove": ["<plan-item-id>"],
    "order": ["<plan-item-id>", "..."]
  }
}
```

- `focus` is optional; omit to leave unchanged, send `""` to clear.
- `add` appends or inserts (optional `position`), `update` changes `text` or
  `row_id`, `remove` deletes, `order` reorders existing items. All operations
  apply atomically in one transaction and return the complete plan + receipt.
- Validation rejects unknown row IDs, retired rows, duplicate row IDs, blank
  task items, duplicate operation IDs with different payloads and stale plan
  revisions.
- `plan-doc --init`/`--seed` do not require a plan mutation revision; they
  validate the seed against the ledger and create/replace the plan overlay
  only. `--init` creates an empty overlay; `--seed` requires the store already
  exist.

## 4. Rendering and row links

`plans/parity.md` is emitted by one renderer with a fixed minimal template:

```markdown
# Parity plan

> Generated by `porting plan-doc`; edit through the plan API.

## Focus
<focus or "Not set">

## Next up
1. [<row-id>](plans/generated/parity/go/rows.md#row-<sha>) — <status> — <short text>
2. ...

## Ledger
`plans/inventory/go_baseline.json` rev 52 ·
`plans/generated/parity/go/report.json`
```

- Derived status comes from the ledger row at render time; it is never stored
  in the plan.
- Row details are generated in `plans/generated/parity/<language>/rows.md`
  with stable anchors `row-<sha256(row_id)[0..12]>`; the index carries the
  full ID, path, current status and links to the ledger/report. `plan-doc`
  writes it during render and checks anchors during `--check`.
- The language defaults to `source_language` in `plans/parity_rules.yml` and
  can be overridden with `--language`; the generated index lives at
  `plans/generated/parity/<language>/rows.md`.
- `--link-id` prints the same stable link for use in other documents.
- The rendered file is deterministic; `--check` compares rendered bytes with
  the checked-in file byte for byte after validating IDs and links.
- Budget enforced by render/check: full file ≤200 lines / 16 KB; focus
  ≤500 chars; item text ≤240 chars; queue ≤30 items. There is no separate
  hand-authored byte budget because the Markdown is fully generated.

## 5. Store lifecycle and review files

- Live state: `plans/project/` SQLite (ignored).
- Review export: `plans/generated/parity/plan.json` (committed), containing
  `version`, `revision`, `focus`, ordered items with stable item IDs and
  optional `row_id`/`text`.
- Rendered document: `plans/parity.md` (committed).
- Fresh clone:
  1. `initialize` the ledger store from the committed baseline as today;
  2. `plan-doc --seed plans/generated/parity/plan.json`;
  3. `plan-doc --out plans/parity.md`.
- After a workflow batch:
  1. update/complete ledger rows with existing APIs;
  2. apply one `plan-doc --request` mutation if focus/queue changed;
  3. `plan-doc --out plans/parity.md`;
  4. `plan-doc --export plans/generated/parity/plan.json`.

No extra state file or Markdown markers are required.

## 6. Implementation steps

1. **Engine store/model (Chiasmus `src/porting/`).**
   Add `plan_state`/`plan_items`/`plan_operations` schema v4, models
   (`PlanState`, `PlanItem`, `PlanRequest`, `PlanChangeset`, `PlanReceipt`),
   revision/idempotency/dry-run operations and explicit upgrade/seed paths.
   Keep all plan writes in plan tables and leave `project.revision` unchanged.
2. **App command and renderer (`porting` `src/porting/`).**
   Add `plan-doc` dispatch, request validation, deterministic Markdown/row-index
   renderer, `--check`, `--export`, `--seed`, `--link-id`; expose the command
   in `capabilities` and usage. Use existing ledger/report projections rather
   than reimplementing status logic.
3. **Template and skill docs.**
   Replace the hand-maintained sections in
   `skills/porting-parity/templates/parity_plan.md` with the generated
   minimal shape; document `plan-doc` in the skill references and README.
4. **Tests.**
   Engine/SQLite specs: upgrade v1–v3 preserves ledger rows/revision and
   receipts; plan mutation revision conflict/idempotency/dry-run; row and plan
   updates coexist without revision conflicts; invalid/stale/duplicate row IDs.
   App specs: full render exact output, byte-for-byte `--check`, row-link
   anchors, budget failures, export/seed round trip, strict request validation.
5. **Pilot migration.**
   Convert one existing repository (`huh.cr` or `crig`) to the minimal plan:
   put only focus + next row queue in the overlay, move row decisions to
   ledger notes via existing `update`, leave history in `parity-history.md`,
   add `plan-doc --check` to the repository gate, and verify the update
   workflow is one mutation command.

## 7. Acceptance criteria

- A normal feature update above requires at most one plan mutation request
  plus render/check/export; no manual editing of `plans/parity.md`.
- Updating a ledger row via `update`/`complete` and updating the plan in the
  same session never cause cross-revision conflicts or duplicate row status.
- `plan-doc --check` fails on stale Markdown, broken/missing row links,
  unknown/retired IDs, or budget violations.
- `plans/parity.md` contains only focus, ordered next items and the small
  generated ledger footer; no history, gate commands, status counts duplicated
  by hand or row notes copied from the ledger.
- Existing `inventory`, `audit`, `reconcile`, `update`, `complete`, `plan`,
  `worklist` and `export` contracts remain byte-compatible for unchanged
  configs.
