# Development

## Prerequisites

- Crystal `>= 1.22.3` with Shards
- `git`
- Optional backends only: tree-sitter runtime plus prebuilt language grammars
  (`-Dporting_native`), SQLite (`-Dporting_sqlite`), and macOS or glibc Linux
  for process-backed verification (`-Dporting_process`)
- `ameba` and `rumdl` for `make lint`

## Setup

```bash
git clone https://github.com/dsisnero/porting.git
cd porting
make install
make build
bin/porting capabilities
```

`make install` runs `shards install --skip-postinstall --skip-executables`. The
shard is pinned by commit in `shard.yml` and recorded in `shard.lock`.

## Repository layout

```text
src/porting.cr        requires chiasmus/porting
src/porting_cli.cr    entrypoint, exits with CLI status
src/porting/          app dispatch, canonical kinds, manifest and audit
spec/                 specs that execute bin/porting
skills/               installable parity skill and verified resolver
docs/                 architecture, development, testing and workflow notes
lib/                  installed shards (ignored, not committed)
bin/                  built binaries (ignored, not committed)
```

The Porting engine is not implemented here. See
[architecture.md](architecture.md) for the app/engine boundary.

The parity commands accept source scope (`--include`/`--exclude`) and target
scope (`--target-include`/`--target-exclude`). Large ports should always scope
both sides; unscoped typed extraction scans the entire roots.

## Daily commands

```bash
make format       # apply crystal tool format to src and spec
make lint         # format check, rumdl on docs, ameba on src and spec
make build        # shards build porting
make test         # build, then crystal spec
make build-full   # build with native, sqlite and process backends
make test-full    # build-full, then crystal spec with matching backend flags
make clean        # remove temp/ and built binaries
```

## Optional backend builds

Pass the same flags to the build and the specs:

```bash
shards build porting -Dporting_native -Dporting_sqlite -Dporting_process
crystal spec -Dporting_native -Dporting_sqlite -Dporting_process
```

`make build-full` builds all three, and `make test-full` builds that binary and
runs the specs with the same flags so the full binary stays in place. Check the
result with `bin/porting capabilities`; it reports each compiled backend and
whether process verification is available on this platform. A compiled SQLite
backend does not initialize a store by itself, and native discovery does not
install grammars.

## Working on the engine locally

To test engine changes from a local Chiasmus checkout, select it with an
untracked `shard.override.yml`:

```yaml
dependencies:
  chiasmus:
    path: /absolute/path/to/chiasmus.cr
```

Run `make install` again and rebuild. Keep the override untracked; it is
ignored by git. Never commit a path override or a modified `shard.lock` that
points at a local path.

## Moving the Chiasmus pin

1. Update the commit in `shard.yml`.
2. Run `make install` so `shard.lock` and `lib/chiasmus` match.
3. Run `make lint`, `make test`, and `make build-full` with the matching
   `crystal spec -D...` flags.
4. Note the old and new commit SHAs in the commit message.

## Grammars

`grammars/manifest.json` pins the supported tree-sitter grammars by repository
and commit. The bundle covers Go, Rust, Java, C#, SML, Crystal, Ruby,
Python, TypeScript, TSX and JavaScript. TypeScript/JavaScript, C# and SML have
no typed adapter: their test-provider query currently reports a failure (or no
tests), and reconciliation uses discovery declarations without typed surfaces.
SML is registered for `.sml`, `.sig` and `.fun` sources with signatures as
interfaces, structures/functors as namespaces, types, constructors/exceptions
and lexically qualified values/functions. Build
the bundle into `./grammars` with the tree-sitter CLI on `PATH`:

```bash
make grammars
```

The build script clones the pinned sources into `temp/grammars-src`, builds
`libtree-sitter-<language>.<dylib|so|dll>`, and skips existing outputs unless
`--force` is passed. Generated libraries are ignored; the manifest is committed.

Release archives include `grammars/` next to the binary and the CLI finds it
automatically. `PORTING_GRAMMAR_DIR` overrides that lookup for a custom bundle.

## Releases

Tags matching `v*` run `.github/workflows/release.yml`. It builds
`bin/porting` with native discovery, SQLite and process backends for
`darwin-aarch64`, `darwin-x86_64`, `linux-x86_64` and `windows-x86_64`. Then
`scripts/release_assets.rb` writes `porting-manifest.json` with the binary
SHA-256 and capability list, packs `porting-<platform>.tar.gz` and writes the
matching `.sha256`; every platform ships the same tar.gz format so one Ruby
extractor serves them all.

`scripts/release_bundle.rb` makes each archive self-contained before it is
packed. Crystal links OpenSSL, libyaml, libpcre2, libgc, SQLite and the
tree-sitter runtime dynamically, and on a runner those resolve to Homebrew,
CI-only or MSYS2 paths that a user does not have, so the bundler copies every
non-system dependency into the archive and rewrites how it is found:

- macOS: `lib/*.dylib` with `@loader_path` install names, ad-hoc signed with
  `codesign`;
- Linux: `lib/*.so*` with an `$ORIGIN` rpath, written with `patchelf`;
- Windows: the imported DLLs next to `porting.exe`.

Packaging fails when a dependency is neither bundled nor a known system
library, so a release cannot silently ship a Homebrew path again. Local
packaging on Linux needs `patchelf`; macOS needs `install_name_tool` and
`codesign`, which ship with the platform.

The `porting-parity` skill resolves a release with
`skills/porting-parity/scripts/resolve.sh` (or `resolve.ps1` on Windows). The
resolver is Ruby (`resolve.rb`) and needs Ruby 2.6 or later. It downloads the
host archive, verifies the checksum and manifest platform, and caches the
binary under `$PORTING_CACHE_DIR` (default `~/.cache/porting`). Without
`PORTING_VERSION` it walks `gh api repos/<repo>/releases` newest first and
takes the first published release that ships both `porting-<platform>.tar.gz`
and its `.sha256`, so releases without binary assets are skipped rather than
breaking the resolver. Use `PORTING_VERSION=<tag>` to pin a release.

Only `v*` tags start the binary release workflow. Publish the skill with a
distinct tag (`skills-v0.1.6`) so a skill release never competes for the `v*`
namespace and never becomes the tag the resolver has to reject:

```bash
gh skill publish --dry-run
gh skill publish --tag skills-v0.1.6
ruby scripts/verify_skill_release.rb skills-v0.1.6
```

`verify_skill_release.rb` downloads the tarball GitHub serves for the tag,
compares every `skills/porting-parity/` file against the repository tree by git
blob identity, runs the archived resolver fixtures from inside the archive,
and — when a release ships the host bundle — installs that release through the
archived resolver and checks the reported capabilities. `gh skill publish`
creates the release through the REST API, so the tag it creates does not
trigger the binary workflow.

## Skills

`skills/porting-parity` is the installable parity workflow:

```bash
gh skill install dsisnero/porting porting-parity --agent opencode --scope project
```

The skill carries templates, references and the binary resolver only. All
ledger behavior lives in the `porting` CLI.

## Watching CI without polling

GitHub cannot reach a laptop, so `gh webhook forward` opens a websocket to
GitHub's webhook relay, creates a temporary webhook on the repository and
forwards each delivery to a local URL as a normal HTTP POST. `scripts/gh_webhook.rb`
receives those deliveries, verifies `X-Hub-Signature-256`, drops duplicate
`X-GitHub-Delivery` ids, prints one JSON summary per event and optionally wakes
the agent session whose CI work just finished:

```bash
gh extension install cli/gh-webhook
export WEBHOOK_SECRET="$(openssl rand -hex 32)"
ruby scripts/gh_webhook.rb --port 8787 --spool temp/webhooks \
  --workflow Release --ref v --resume &
gh webhook forward --repo=dsisnero/porting \
  --events=workflow_run,release --secret="$WEBHOOK_SECRET" \
  --url=http://127.0.0.1:8787/github
```

`--resume` reads `OPENCODE_SESSION_ID` (or `--session`) and runs
`opencode --session <id> --prompt <summary>` for terminal `workflow_run`,
`check_suite` and `release` events, so a finished run resumes the conversation
instead of a blocking `gh run watch`. `--workflow` and `--ref` narrow which
events may wake the session (everything is still printed and spooled), which
keeps unrelated `CLI checks` runs quiet. Without `--resume` the server only
reports events; `--spool` keeps the full payloads under `temp/webhooks`.
`ruby scripts/test_gh_webhook.rb` covers signature checking, payload summaries,
filters and the terminal-action set.

Timer-based alternatives still work when no relay is wanted: `gh run watch`
blocks the current turn, and the harness automations can poll `gh run view` on
an interval and send a prompt when the run finishes.

## CI

`.github/workflows/ci.yml` builds and tests on Ubuntu, macOS and Windows with
the latest Crystal release. The core matrix installs shards, checks formatting,
builds, and runs the specs. Windows additionally builds `-Dporting_process` to
assert the unsupported-capability path. Linux installs SQLite/OpenSSL headers,
the tree-sitter runtime and the tree-sitter CLI, builds the Go/Crystal grammar
bundle, then builds and tests all backends including the parity spec.

## Environment quirk: exFAT sidecars

This checkout may live on an exFAT volume, where macOS creates AppleDouble
`._*` sidecars. They can break format and test discovery, so `make format`,
`make lint` and `make test` strip them first via `make sidecars`. Scratch data
belongs in `./temp`, which is ignored and cleaned by `make clean`.
