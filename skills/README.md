# Skills

Installable agent skills for `porting`. Each skill lives in
`skills/<name>/` with a `SKILL.md`, scripts, references and templates, so
`gh skill` discovers it automatically.

## Install

```bash
gh skill preview dsisnero/porting porting-parity
gh skill install dsisnero/porting porting-parity --agent opencode --scope project
```

Use `--scope user` to install for every project, or `--all` to install every
skill in this repository. `gh skill update` picks up later revisions.

## Available

| Skill | Use |
| --- | --- |
| [`porting-parity`](porting-parity/SKILL.md) | Adopt `porting`, generate and gate the JSON inventory, reconcile typed declarations, plan and complete work |

## Design

- `porting` is the only engine and ledger. The skills call its versioned JSON
  CLI; they do not copy discovery, matching or status logic.
- The live ledger is the SQLite project store, so revisions, `update`,
  `verify`, `complete` and `migrate` are transactional. The generated JSON
  manifest is the seed and the reviewable export, not a second ledger.
- Kinds are language-neutral and statuses are limited to the states the store
  can assign.
- The CLI is a cross-platform Crystal binary; the skill carries templates,
  references and the verified resolver in `porting-parity/scripts/`. The
  resolver downloads and checksums the host release, then caches it.
- The canonical home for parity skills is this repository. Crystal Forge
  companion skills
  route parity tasks here and request installation when this skill is missing.

## Publishing and archive verification

Releases are the version the resolver installs from, so publishing is gated:

```bash
gh skill publish --dry-run
gh skill publish --tag skills-v0.1.3
ruby scripts/verify_skill_release.rb skills-v0.1.3
```

Skill tags use `skills-v*`; `v*` stays reserved for binary releases from
`.github/workflows/release.yml`. `gh skill publish` creates its release through
the REST API, so its tag does not trigger the binary workflow.

`scripts/verify_skill_release.rb` checks the archive GitHub actually serves: the
tarball at the tag must contain exactly the committed `skills/porting-parity/`
files, the archived resolver fixtures must pass from inside the extracted
archive, and the archived resolver must install the host release from GitHub
release assets and report the expected capabilities. Pass a branch name instead
of a tag to check a pushed branch before publishing.

## Local installation and verification

Install the complete `porting-parity/` directory into the agent's local skills
directory. The resolver requires `gh` and Ruby 2.6+. Build the local app with
`make build-full` and set `PORTING_BIN` to its absolute path when testing
without a published release. Crystal Forge skills reference this skill for
parity workflows and request installation when it is unavailable.

Run `ruby scripts/test_release_resolver.rb` for local resolver fixtures and
`ruby scripts/smoke_release.rb <archive> <version> <platform>` to exercise an
extracted release. Release publishing waits for the complete platform matrix
and its extracted-archive smoke tests. Scripts in this repository are Ruby or
Crystal only.
