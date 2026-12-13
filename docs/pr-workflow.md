# PR Workflow

## Before opening a PR

1. Branch from `main` with a focused change. Do not mix refactors with behavior
   changes.

2. Run the full gate set locally:

   ```bash
   make lint
   make test
   ```

3. If you touched optional backend code, also run:

   ```bash
   make build-full
   crystal spec -Dporting_native -Dporting_sqlite -Dporting_process
   ```

4. Confirm `bin/porting capabilities` still reports the expected protocol and
   flags.

5. Update `README.md` or the relevant `docs/` page for any user-visible change,
   and make sure every doc link still resolves.

6. Verify the shard pin: `shard.yml`, `shard.lock` and `lib/chiasmus` agree.

## Commit messages

Use conventional prefixes: `feat:`, `fix:`, `docs:`, `test:`, `build:` or
`release:`. The first line is a one-line summary. The body lists what changed,
the gate results, and any intentional divergence from Chiasmus. When the pin
moves, record the old and new commit SHAs.

Commit one completed change at a time so the history stays bisectable.

## Review checklist

- The CLI contract is unchanged, or the change is explicitly documented as
  breaking.
- Specs cover the new behavior and are not weakened.
- No engine code was copied into `src/`; engine fixes landed upstream and
  arrived through the pin.
- Optional backend behavior remains behind compile-time flags.
- Docs and examples match the shipped flags and output.
- `temp/`, `lib/`, `bin/` and `._*` sidecars are not staged.

## Merging

CI must be green on Ubuntu, macOS and Windows. Squash-merge with the
conventional message intact, then delete the branch. If the change moved the
Chiasmus pin, say so in the merge description so the next session can resume
from the commit alone.
