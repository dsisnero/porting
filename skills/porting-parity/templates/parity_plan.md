# Parity plan

> **Where we are:** `<one sentence on the current chunk>`
>
> **Next up:** `<first unported symbol or feature>`

The SQLite store is the per-symbol ledger; the exported manifest is for review.
This file only holds the live handoff, gates and links. Do not copy row status
here.

## Gates

```bash
"$PORTING_BIN" inventory --config porting.json
"$PORTING_BIN" audit --config porting.json --language <language>
"$PORTING_BIN" reconcile --typed --config porting.json --source-language <language>
"$PORTING_BIN" plan --config porting.json
```

Fresh clone only:

```bash
"$PORTING_BIN" initialize --config porting.json --request temp/init.json
```

After a workflow batch:

```bash
"$PORTING_BIN" export --config porting.json \
  --out plans/inventory/<language>_baseline.json
```

## Current chunk

- [ ] `<symbol id>` — `<what it needs>`
- [ ] `<symbol id>` — `<what it needs>`

## Open decisions

- `<divergence or naming decision, with the row id>`

## Reports

- `plans/generated/parity/<language>/report.md`
- `plans/generated/parity/<language>/report.json`

## History

Move completed chunks under `plans/parity/` and link them here. Keep this file
under 200 lines and 16,000 bytes.
