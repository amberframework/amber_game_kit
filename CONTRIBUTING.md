# Contributing

Thanks for helping. A change is ready when its specs pass on the pinned toolchain and the sample game still meets its budget.

Follow the [Code of Conduct](.github/CODE_OF_CONDUCT.md) and [Amber's contributor process](https://github.com/amberframework/amber/blob/v2-dev/.github/CONTRIBUTING.md).

## How a change starts

The shared workflow for issue claims and pull request checks is coming. Until it arrives, maintainers confirm assignments and review issue links manually.

1. Find or open an issue. Read the comments and linked pull requests. Ask to take the work and wait for a maintainer to confirm on the issue.
2. Use a coding assistant to investigate the change and run the checks. Review the diff and results yourself before submitting.
3. Check the issue again for overlapping work. Open a pull request against `main`. Under the Issue heading, use `Closes #N` for a complete fix or `Part of #N` for a partial change.
4. If you stop, leave a comment so a maintainer can free the issue for someone else.

For a typo or broken link, write `No issue:` and explain the correction.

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

The release pull request sets `version:` in `shard.yml` and runs `ruby scripts/version_references.rb write`, which updates the guide, `AmberGameKit::VERSION` and the sample game's lockfiles. Tag its merge commit, so `shard.yml` at the tag names the tag's version. CI runs `ruby scripts/version_references.rb check`, and on every `v*` tag push the Release tag workflow runs `ruby scripts/check_release_tag.rb <tag>`, which fails when the tag and `shard.yml`'s `version:` differ.

Steps, in order:

1. Run the macOS workflows manually on the release commit (`gh workflow run ci.yml -R amberframework/amber_game_kit --ref release-X.Y.Z` and `gh workflow run guide_run.yml -R amberframework/amber_game_kit --ref release-X.Y.Z`, or Actions > CI and Actions > Guide run > Run workflow; pushing the commit with `git push origin release-X.Y.Z:refs/heads/release/X.Y.Z` starts both, together with `calibrate_hosted_runner.yml`; use the push or the manual runs, not both, because a second CI run on the same branch cancels the first) and wait for every macOS job to pass before tagging, the 61-minute soak included. The `v*` tag push runs `ci.yml`, `guide_run.yml` and `calibrate_hosted_runner.yml` again. Read the guide run's summary for anything not covered. Pull requests and default-branch pushes skip macOS until our own macOS test VMs take over. Run it again on the final commit whenever the release pull request changes.
2. Release pull request: `version:` in `shard.yml`, `ruby scripts/version_references.rb write`, and a `CHANGELOG.md` section for the release with its upgrade notes. The changelog section is the source of the release notes. When Amber moves, update `supported_amber_version` and the end of `list_of_supported_amber_commits` in `toolchain.lock.json`, both `shard.yml` files and lockfiles, and the README's "Pinned toolchain" row. When crystal-alpha moves, download each macOS bottle the lock pins and record `crystal_alpha.poured_keg_sha256` for it with `/usr/bin/ruby tooling/record_poured_keg_sha256.rb --bottle FILE --tag TAG`; the Mac build refuses a compiler that differs.
3. A fresh review, green CI on the pull request, and step 1's macOS runs green on the pull request's final commit. Merge with a merge commit.
4. Tag and publish at once, because the guide names the new version from the merge on and its step 1 fails until the release exists:
   - `git tag -s vX.Y.Z <merge commit> -m "Amber Game Kit vX.Y.Z"`, signed with the AgentC Consulting key `239A2359DA411C878DE2C8C37C7636A83E58439F`. Check that `git show vX.Y.Z:shard.yml` says `version: X.Y.Z`.
   - The source tarball: `git archive --prefix=amber_game_kit-X.Y.Z/ vX.Y.Z | gzip -n -9 > amber_game_kit-X.Y.Z.tar.gz`.
   - `SHA256SUMS` with the tarball's line (`shasum -a 256 amber_game_kit-X.Y.Z.tar.gz`), and `SHA256SUMS.asc`, its detached signature with the same key (`gpg --armor --detach-sign SHA256SUMS`).
   - The GitHub release `vX.Y.Z`: the changelog section, the `Commit:` line, the key, the tarball recipe and its sha256; attach the tarball, `SHA256SUMS` and `SHA256SUMS.asc`.
5. Run guide step 1 as written, against the published release.
6. Move the pins that name the previous release: Amber CLI's game template (with a CLI release) and the premium layer.

## Pull requests

Describe what a player or a game author will notice, link the issue, and paste the spec and budget output. Keep one change per pull request.
