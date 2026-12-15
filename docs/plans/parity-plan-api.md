# Parity plan update API — options for review

> **Status:** draft for review, not implemented.
>
> **Decision:** option 1 was selected for detailed planning; see
> [parity-plan-doc.md](parity-plan-doc.md).
>
> **Goal:** make maintaining `plans/parity.md` small enough that it takes
> well under 5% of a porting session (target: one compact mutation command and
> no manual status copying), while keeping links to the SQLite parity ledger
> first-class.

## 1. Problem

Today each port repository hand-maintains `plans/parity.md`. It mixes four
different things:

1. generated facts (ledger counts, status totals, reconcile diagnostics, gate
   output);
2. current handoff state (`Where we are`, `Next up`, latest commit);
3. narrative notes and decisions tied to individual symbols or batches;
4. historical evidence that already belongs in `plans/parity-history.md`,
   receipts or generated reports.

That causes three costs:

- **Write cost:** every feature edits prose and counts by hand. In Chiasmus,
  `plans/parity.md` was touched in 125 commits; comparable files are
  90–2,784 lines and up to 190 KB.
- **Drift:** counts and statuses in the Markdown can disagree with the SQLite
  store, the exported manifest and the reconcile report.
- **Linking friction:** row IDs are long
  (`vendor/huh/form.go::method::Form.Get`), so authors either omit them or
  copy brittle prose descriptions.

Existing building blocks already cover the ledger side: `inventory`, `plan`
(JSON work units), `worklist`, `reconcile --typed`, `export`, and the existing
[`parity_plan.md` template](../../skills/porting-parity/templates/parity_plan.md).
What is missing is a small, supported way to write and render the document.

## 2. Goals and non-goals

### Goals

- `plans/parity.md` is mostly generated, or generated from a small source
  model, so updating it is a handful of API calls rather than prose surgery.
- Manual edits are bounded to a small handoff block: **≤5% of the document**,
  and the full file stays within the existing 200-line / 16 KB budget.
- Plan entries can reference ledger rows by exact ID. Rendering turns those
  references into stable Markdown links and validates them against the store.
- Updating is idempotent, has a clear request/response shape and works offline
  with both the default and SQLite builds where possible.
- `plans/parity.md` remains readable in Git and reviewable in a normal diff.
- `check` fails when generated content is stale, a linked row is missing, a
  status is hand-copied, or the budget is exceeded.

### Non-goals

- Replacing the SQLite ledger, `plan`, `worklist`, or receipts.
- Copying every ledger row into the plan file.
- A rich project-management UI or issue tracker.
- Making the plan authoritative for status; the ledger remains authoritative.

## 3. Proposed success metric

Measure both effort and content:

- **Session effort:** updating the plan after a feature takes at most **one
  CLI/API mutation** (or one small batch request) and **no manual editing of
  counts, gates, row statuses or history**. The agent reads only the compact
  rendered handoff, not the whole repository history.
- **Content budget:** generated sections are derived from the ledger and
  reports. Hand-authored content is capped at ≤5% of the rendered plan bytes
  (or ≤40 lines, whichever is smaller), enforced by `plan-doc check`.
- **Correctness:** `plan-doc render --check` runs in CI and has the same output
  as a fresh render.

## 4. Options, ranked

Scores are relative: impact on the goals, implementation effort, risk and fit
with the existing `porting` architecture.

| Rank | Option | Update ease | Linking | Effort | Main risk |
| --- | --- | --- | --- | --- | --- |
| 1 | SQLite plan overlay + `plan-doc` API + generated Markdown | High | Native row IDs | High | Schema/CLI surface grows |
| 2 | Committed plan YAML/JSON source + `plan-doc` renderer/checker | High | Validated row refs | Medium | Less transactional than SQLite |
| 3 | Managed blocks inside `plans/parity.md` + CLI patcher | Medium | Via managed directives | Medium | Markdown parsing and manual-edit drift |
| 4 | Derived Markdown from existing `plan`/`worklist` + separate tiny note | High for facts | Via generated index | Low | Loses integrated intent/decisions |
| 5 | Per-chunk plan files with generated index | Medium | Good per chunk | Medium | File sprawl; still needs a writer |

### Option 1 — SQLite-native plan overlay + `plan-doc` API (recommended)

Extend the project store with a small plan overlay next to `ledger_rows` and
`operations`:

```text
plan_state   singleton: focus, next, template_version, revision
plan_entries id/operation_id, kind (focus|next|decision|risk|note),
             row_id nullable FK ledger_rows(id), text, position
```

The live state is in SQLite; a committed review export (for example
`plans/generated/parity/plan.json`) and the rendered `plans/parity.md` are
committed. Operations reuse the existing revision/idempotency pattern from
`update`/`complete` (`expected_revision`, `operation_id`, `dry_run`).

Proposed commands (names can change):

```bash
porting plan-doc set --config porting.json --request temp/plan-set.json
porting plan-doc add --config porting.json --request temp/plan-add.json
porting plan-doc remove --config porting.json --request temp/plan-remove.json
porting plan-doc render --config porting.json --out plans/parity.md
porting plan-doc check --config porting.json --file plans/parity.md
porting plan-doc export --config porting.json --out plans/generated/parity/plan.json
```

A request can reference rows directly:

```json
{
  "version": 1,
  "operation_id": "plan-focus-1",
  "expected_revision": {"project_id": "<id>", "number": 52},
  "patch": {
    "focus": "Finish v2 parity gaps",
    "next": [{"row_id": "form.go::method::Form.Get", "text": "finish value accessors"}]
  }
}
```

`render` owns the whole document (or marker-delimited generated sections) and
derives counts, gate summaries and links from the store/reports. `check`
verifies staleness, unknown row IDs, duplicate entries, broken links and the
hand-authored budget.

**Pros:** one source of truth with the ledger; transactionally safe; row links
are checked against `ledger_rows`; matches how the rest of `porting` works.

**Cons:** SQLite schema version + seed/initialize/export path; more CLI surface;
non-SQLite builds cannot mutate the store (can still render from committed
plan export).

### Option 2 — Committed `plan.yml` / `plan.json` source + renderer/checker

Keep the plan source as a small, committed file next to the manifest:

```yaml
version: 1
focus: Finish v2 parity gaps
next:
  - row: form.go::method::Form.Get
    text: finish value accessors
decisions:
  - row: layout.go::interface::Layout
    text: Crystal uses a module namespace
```

`plan-doc add/set/remove` edits this file atomically with a revision/token in
the file, validates row IDs against `inventory`, and `render` regenerates
`plans/parity.md`. `check` validates links and freshness without SQLite.

**Pros:** no SQLite migration; source is reviewable and mergeable in Git;
works in default builds; very fast to implement; easy to migrate existing
plans by extracting only the handoff fields.

**Cons:** concurrent writers use file locking instead of SQLite transactions;
no built-in operation history (Git provides it); plan and ledger revision can
briefly diverge unless `check` compares fingerprints.

### Option 3 — Managed blocks inside `plans/parity.md`

Keep one Markdown file with HTML comment markers:

```markdown
<!-- plan:focus start -->
Current focus: ...
<!-- plan:focus end -->
<!-- plan:generated start -->
... counts, links, gates rendered from the ledger ...
<!-- plan:generated end -->
```

`plan-doc set/add/remove` patches marked blocks; `render` replaces generated
blocks; `check` detects stale blocks, missing row links and edits outside
allowed markers.

**Pros:** zero extra source files; human-editable; very low migration cost.

**Cons:** Markdown becomes a parser target; merge conflicts and hand edits
outside markers are easy; history and revisions are weaker than options 1–2.
Good as a transition, not the cleanest long-term boundary.

### Option 4 — Auto-derived plan plus tiny separate handoff note (stopgap)

Add `porting plan --format markdown` (or `plan-doc render`) that emits:

- `Where we are` counts and gate summary from the ledger/report;
- `Next up` from `worklist`/`plan` ordered units;
- `Open diagnostics` from reconcile;
- links to reports and row index.

Keep only a short `plans/handoff.md` (or the top 10 lines of
`plans/parity.md`) for human intent/decisions.

**Pros:** smallest implementation, immediate reduction in manual updates, no
schema change; proves which generated sections are useful before adding write
APIs.

**Cons:** does not give a structured API for changing/adding/removing entries
unless paired with option 1/2; decisions and contextual next steps can become
disconnected from row IDs.

### Option 5 — Per-chunk plan files + generated index

Follow the `crig` pattern: small `plans/parity/next/<chunk>.md` records with
frontmatter, and generate the index/table in `plans/parity.md` from them and
the ledger. Add a CLI writer only if repeated edits justify it.

**Pros:** naturally keeps `plans/parity.md` small and archival; chunks are
easy to link and retire; works with existing crig conventions.

**Cons:** more files to create/read/archive; no single SQLite-backed mutation
API by itself; link validation still needs a shared `plan-doc check`.

## 5. Linking strategy (needed by every option)

Rows should be referenced by exact ID and never by pasted counts:

- A plan entry stores `row_id` (validated against the project's exact or
  reviewed-alias resolver).
- `plan`/`plan-doc` renders a stable link target, for example an anchor in
  `plans/generated/parity/<language>/row-index.md`:
  `[Form.Get](plans/generated/parity/go/row-index.md#row-<short-sha>)`.
  The anchor is derived from the row ID (stable across reordering); the index
  contains the full ID, path, mapping/reconcile summary and links to the
  report.
- A helper `porting row-link --id <id>` returns the relative Markdown link or
  JSON so authors and agents never hand-craft anchors.
- `plan-doc check` fails on unknown row IDs, links pointing outside the
  generated/indexed set, and stale report fingerprints.
- Derived counts display the store revision and manifest hash so a reviewer
  can tell whether the handoff matches the ledger.

This gives easy “link off the parity SQL ledger” without making `plans/parity.md`
a copy of the SQL rows.

## 6. Recommended phased rollout

1. **Phase 0 — read-only projection (small, safe):**
   add `plan-doc render`/`plan --format markdown` and the generated row index
   with stable anchors. Convert `plans/parity.md` to a tiny handoff + generated
   sections; add `plan-doc check` for budget, freshness and row links.
2. **Phase 1 — mutation API on the committed plan source (Option 2):**
   add `set/add/remove` with file revision/idempotency and validation against
   the inventory; update skill template and one pilot repository. This gets
   most of the daily benefit without waiting for schema work.
3. **Phase 2 — SQLite overlay (Option 1, if pilot shows concurrent writers,
   operation history or audit receipts need to be first-class):**
   add `plan_state`/`plan_entries`, export/initialize seeding and revisioned
   operations; keep the same command contract so repositories do not change.
4. **Phase 3 — migrate large repositories:** split history into existing
   history files, keep only current focus/next/decisions in the plan source,
   archive completed chunks, and enable `plan-doc check` in CI.

## 7. Decisions requested for review

1. **Source of truth:** committed `plans/parity.plan.yml`/`.json` first
   (faster, reviewable) or SQLite plan tables first (stronger transactions)?
2. **Document shape:** fully generated `plans/parity.md` vs mixed managed
   blocks with a hand-authored budget?
3. **The <5% rule:** enforce session effort (one mutation command), hand-built
   byte fraction (≤5% of the plan), or both? Proposed both.
4. **Row link target:** generated row-index anchors + `porting row-link`,
   versus short `porting://` links resolved by tooling only.
5. **Plan API naming:** new `plan-doc` command group vs extending `plan` with
   subcommands/format flags; avoid breaking the existing versioned `plan`
   response contract.
6. **Multi-language repositories:** one plan per project with language
   sections generated from each manifest, or per-language plan entries linked
   to one handoff?
7. **Migration scope:** pilot on one repository first (suggest `huh.cr` or
   `crig`) before touching all existing `plans/parity.md` files.
