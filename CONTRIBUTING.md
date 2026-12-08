# Contributing

Thanks for helping. A change is ready when its specs pass on the pinned toolchain and the sample game still meets its budget.

## Set up

Install the pinned toolchain with the first block of the [README quick start](README.md#quick-start), then from the kit root:

```sh
minecart install --frozen
```

## Run the checks CI runs

```sh
crystal-alpha spec spec/rules spec/relay
crystal-alpha spec tooling/relay_load/spec
/usr/bin/ruby -Itooling tooling/spec/run_all.rb
/usr/bin/ruby tooling/web_spec.rb
crystal-alpha tool format --check src spec tooling/relay_load sample_game/src sample_game/spec sample_game/relay/src sample_game/relay/config sample_game/relay/spec
```

Then build and play the sample game for 3 minutes and check the budget, as in the [README quick start](README.md#quick-start).

## House style

- Crystal follows the official conventions; `shard.yml` stays a package manifest, and settings live in each game's own config files.
- Names read as plain statements: process classes take everything in `initialize` and expose a no-argument `perform`, collections are named `list_of_...`, booleans read as questions.
- Ruby tooling runs on macOS `/usr/bin/ruby` (2.6) with the standard library only.
- Page modules are plain ES modules with no bundler and no npm dependencies.
- Every new dependency is pinned to an exact version and checked by hash.
- Write American English in code, comments, docs and commit messages.

## Releases

A release is a signed tag `vX.Y.Z` and a GitHub release whose notes carry a line `Commit: <the tag's full 40-character commit>`, plus the sha256 of each attached tarball. The guide checks a reader's `git rev-parse HEAD` against that line, so a moved tag is caught.

The release pull request sets `version:` in `shard.yml` and runs `ruby scripts/version_references.rb write`, which updates the guide, `AmberGameKit::VERSION` and the sample game's lockfiles. Tag its merge commit, so `shard.yml` at the tag names the tag's version. CI runs `ruby scripts/version_references.rb check`.

## Pull requests

Describe what a player or a game author will notice, link the issue, and paste the spec and budget output. Keep one change per pull request.
