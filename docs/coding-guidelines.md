# Coding Guidelines

## Language and style

- Crystal 1.22.3 or later. Source files are UTF-8, LF, two-space indentation.
- Run `crystal tool format src spec` before committing. `make lint` enforces
  the check and `ameba` with `.ameba.yml`.
- Prefer the standard library. New dependencies belong in `shard.yml` with a
  pinned commit and a reason in the commit message.
- Keep the app thin. Implementation belongs in the Chiasmus engine, not in
  `src/`. This repository wires the entrypoint and characterizes its behavior.

## CLI contract

- Preserve the versioned JSON envelope and the exit codes documented in
  [architecture.md](architecture.md). A change to either is a breaking change
  that needs a docs update and a spec.
- Errors are structured: `code`, `message`, and optional `details`. Never print
  free-form text to stdout on a failing command.
- New commands or flags need a spec that runs `bin/porting` and asserts the
  versioned response.
- Optional backends must stay behind `flag?(:porting_native)`,
  `flag?(:porting_sqlite)` and `flag?(:porting_process)`. The default build must
  stay free of native and database dependencies.

## Specs

- Characterize behavior through the built binary where practical; that is how
  users see the contract.
- Use `File.tempname` plus `ensure FileUtils.rm_rf` for scratch state. Do not
  write under the repository root.
- Assert exact versioning fields, exit statuses and capability flags. Do not
  loosen an assertion to make a change pass; fix the behavior or document a
  deliberate divergence.

## Documentation

- `README.md` describes what the project is and how to use it, and links every
  file in `docs/`.
- Porting and development notes live in `docs/development.md`, not in the
  README.
- Markdown is linted by `rumdl`; keep prose lines within 80 columns and keep
  links relative for in-repo targets.

## Generated and local files

- Put scratch data under `./temp`. It is ignored and removed by `make clean`.
- `lib/`, `bin/`, `shard.override.yml` and AppleDouble `._*` files stay out of
  git.
- Never commit a local path override for the Chiasmus shard.
