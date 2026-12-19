# Testing

## Philosophy

The specs characterize the command that users run. They build and execute
`bin/porting` as a subprocess and assert the versioned JSON protocol, exit
statuses and capability flags. The engine's own unit and integration suite
lives in the Chiasmus shard; this repository proves the app wires and exposes it
correctly.

## Running the suite

```bash
make test
```

`make test` builds `bin/porting` first, because `spec/porting_spec.cr` executes
that binary. Running `crystal spec` alone works only after a build.

For optional backends, use the same flags on both commands, or run the combined
target:

```bash
make test-full

shards build porting -Dporting_native -Dporting_sqlite -Dporting_process
crystal spec -Dporting_native -Dporting_sqlite -Dporting_process
```

`make test-full` leaves `bin/porting` built with all three backends; plain
`make test` rebuilds it without flags.

## What is covered

`spec/porting_spec.cr` covers:

- help output naming the `porting` executable;
- `capabilities` reporting protocol v1, `porting.cli-v1`, the command list,
  the app commands, and each compiled backend flag;
- inventory reads with paths resolved from the config file's directory,
  including the config SHA-256 and provenance format;
- `export` writing the configured ledger to JSON;
- the native-only `baseline` command failing with `capability_unavailable` in a
  core build;
- propagation of the engine's versioned usage error and exit status 2.

The app commands that need discovery (`baseline`, `audit`, `reconcile --typed`)
run in CI when `PORTING_GRAMMAR_DIR` is set. The Linux full-backend job builds
the Go and Crystal grammars from `grammars/manifest.json` and sets the variable,
so the parity spec exercises baseline, initialize and audit end to end. The
release workflow builds the complete pinned bundle.

## Writing specs

- Run the binary with `Process.run`, capturing stdout, stderr and the status;
  the existing `run_porting` helper does this.
- Use `File.tempname` for project fixtures and clean up in `ensure` with
  `FileUtils.rm_rf`.
- Assert the version, command, result fields and exit status exactly. Avoid
  substring checks where a structured field is available.
- Backend assertions use compile-time `flag?` so the same spec file passes for
  default and full builds.
- Keep fixtures out of the repository tree; `File.tempname` is enough.

## CI matrix

`.github/workflows/ci.yml` runs the suite on Ubuntu, macOS and Windows. The
core job checks formatting, builds and runs the default specs. Windows also
builds `-Dporting_process` to prove the unsupported-platform path. Linux
installs the native and SQLite prerequisites, builds all backends, and runs the
matching specs. Reproduce a CI failure locally with the same OS and flags
before changing assertions.

## Correctness regressions

The app regression specs exercise import kind/owner ambiguity, malformed input,
report envelopes, scope validation, failed extraction, reference placeholders,
Rust qualified identities, Java overloads and reconciliation publication.
The full native suite needs Go, Crystal, Rust and Java grammars.

Import regressions also cover historical ID headers, reviewed JSON identity
maps, kind and owner changes, duplicate destinations, unused mappings, per-row
ambiguity reasons, status transfer counts, strict publication and dry runs.
Strict failures must preserve an existing output file; conflicting legacy
decisions must leave their destination unchanged. These cases use the actual
CLI and run in both default and full-backend builds.
Repair-report specs verify original evidence, input fingerprints, strict-failure
reports, dry-run reports, and protection against overwriting inputs or output.

```sh
ruby scripts/test_release_resolver.rb
ruby scripts/test_gh_webhook.rb
ruby scripts/verify_skill_release.rb [<tag>]
actionlint .github/workflows/ci.yml .github/workflows/release.yml
```

Resolver fixtures run without network access. The release workflow runs full
specs, packages with `scripts/release_assets.rb`, and runs
`scripts/smoke_release.rb` against a freshly extracted archive before allowing
the final publication job. Cross-platform runtime validation happens on the
matching CI runners. Every helper script is Ruby or Crystal; there is no
Python in the repository.

`scripts/release_bundle.rb` runs before packaging: it copies every non-system
runtime library into the archive (macOS `lib/*.dylib` with `@loader_path`
install names, Linux `lib/*.so*` with an `$ORIGIN` rpath, Windows DLLs beside
`porting.exe`) and fails the build when a dependency is neither bundled nor a
system library. That gate is what stops a runner-only Homebrew or MSYS2 path
from reaching an archive.

`scripts/verify_skill_release.rb` covers the published skill archive. It
defaults to the latest release tag and needs `gh` authentication plus network
access, so it is a publishing gate rather than a CI job: it downloads the
tarball GitHub serves for the ref, proves every `skills/porting-parity/` file
matches the repository tree by git blob identity, runs
`scripts/test_release_resolver.rb` from inside the extracted archive, and then
resolves the host release through the archived resolver. Binary coverage is
skipped with a clear message until a release ships
`porting-<platform>.tar.gz`; after that the check installs the release and
asserts `porting.cli-v1` with native discovery, typed extraction and SQLite.

The extracted-release smoke also checks configured Ruby modules and constants,
distinct repeated/generated/anonymous RSpec source occurrences, historical ID
headers, explicit import maps, persisted repair reports and strict incomplete
imports preserving existing output. These checks run from outside the checkout
against each packaged platform binary and its bundled grammars.

## Ruby source-identity integration

The full-backend `app_regression_spec.cr` fixture checks nine Ruby method
occurrences through the actual CLI: a setter, separate singleton/instance pairs,
conditional repeats and nested literal eval definitions. Manifest projection must
retain every identity. Three distinct partial decisions then transfer through a
strict reviewed-map import. Run the full binary and specs with matching native,
SQLite and process flags; the default build continues to cover its core profile.
