# Contributing

Thanks for helping. A change is ready when its specs pass on the pinned toolchain and the sample game still meets its budget.

Follow the [Code of Conduct](.github/CODE_OF_CONDUCT.md) and [Amber’s contributor process](https://github.com/amberframework/amber/blob/v2-dev/.github/CONTRIBUTING.md).

## How a change starts

1. Find or open an issue. Read the comments and linked pull requests to see who is working on it.
2. Comment `/claim` on its own line. Wait for confirmation of your assignment and the `claimed` label. Retry the command if labeling was interrupted.
3. Open a draft against `main`. Under a single `## Issue` heading, write `Closes #N` or `Part of #N` on a separate line for each issue. The check accepts one to ten distinct open issues in this repository. You must be the sole assignee of each, with the `claimed` label in place.
4. If you stop, comment `/release` on its own line. Send one command per comment. A holder releases their own assignment. The last holder also drops the label. A maintainer with write access who is not a holder can release a reserved issue or clear its assignments. Retry an interrupted release.

Every pull request runs the check. For a typo, broken link or initial rollout of this process, a maintainer with write access may request an exception under `## Issue` with `No issue:` followed by at least three words on the same line. The check verifies the author's repository permission and rejects mixed issue and exception declarations. A reviewer decides whether the reason applies before merging.

The `Contributor process / claimed issue` status runs from the default branch. It refreshes after pull request edits and pushes, issue assignments, label changes, closure, reopening and claim commands. Comment `/recheck` on a line by itself on the pull request to retry. On the issue it refreshes all linked open pull requests. Commands run one at a time per issue with up to 100 waiting. If GitHub cancels a command when the queue fills, check the issue and submit it again.

Run `node --test .github/contributor.test.cjs` from the root with Node.js to test the workflows against simulated GitHub responses. The board workflow adds new issues and pull requests to [Amber: open work](https://github.com/orgs/amberframework/projects/6) when a maintainer configures `AMBER_PROJECT_TOKEN` with project write access.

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

Steps, in order:

1. Release pull request: `version:` in `shard.yml`, `ruby scripts/version_references.rb write`, and a `CHANGELOG.md` section for the release with its upgrade notes. The changelog section is the source of the release notes. When Amber moves, update `supported_amber_version` and the end of `list_of_supported_amber_commits` in `toolchain.lock.json`, both `shard.yml` files and lockfiles, and the README's "Pinned toolchain" row.
2. Guide run on the pull request's final commit: `git push origin release-X.Y.Z:refs/heads/guide-run/X.Y.Z` (`.github/workflows/guide_run.yml`). Read its summary for anything not covered.
3. A fresh review, and green CI on the pull request, the 61-minute soak included. Merge with a merge commit.
4. Tag and publish at once, because the guide names the new version from the merge on and its step 1 fails until the release exists:
   - `git tag -s vX.Y.Z <merge commit> -m "Amber Game Kit vX.Y.Z"`, signed with the AgentC Consulting key `239A2359DA411C878DE2C8C37C7636A83E58439F`. Check that `git show vX.Y.Z:shard.yml` says `version: X.Y.Z`.
   - The source tarball: `git archive --prefix=amber_game_kit-X.Y.Z/ vX.Y.Z | gzip -n -9 > amber_game_kit-X.Y.Z.tar.gz`.
   - `SHA256SUMS` with the tarball's line (`shasum -a 256 amber_game_kit-X.Y.Z.tar.gz`), and `SHA256SUMS.asc`, its detached signature with the same key (`gpg --armor --detach-sign SHA256SUMS`).
   - The GitHub release `vX.Y.Z`: the changelog section, the `Commit:` line, the key, the tarball recipe and its sha256; attach the tarball, `SHA256SUMS` and `SHA256SUMS.asc`.
5. Run guide step 1 as written, against the published release.
6. Move the pins that name the previous release: Amber CLI's game template (with a CLI release) and the premium layer.

## Pull requests

Describe what a player or a game author will notice, link the issue, and paste the spec and budget output. Keep one change per pull request.
