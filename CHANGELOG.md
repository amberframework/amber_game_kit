# Changelog

Earlier releases are described in their [release notes](https://github.com/amberframework/amber_game_kit/releases).

## 0.1.3

We recommend that every game update.

### Changed

- Updates Amber and Beryl. The README's "Pinned toolchain" table names the exact versions.
- 0.1.3 supports Amber 2.0.0-beta.20 and later. On an older commit, `verify_toolchain.rb` names the one to move to.
- The toolchain moves to crystal-alpha 1.22.3-incremental-10 and minecart 2025.11.25.10 revision 7 (#29).
- A new game's relay sends Amber's security headers with its page, its files and its error pages (#25).
- The relay ships HTTP/1.1 connection limits sized for 1,500 players (#23), and allocates nothing for each game message it passes on (#19).
- A closed tab or a reload closes its socket at once, so the next player takes over after the handoff grace (#28).
- The relay can carry WebSockets over HTTP/2 (#20). HTTP/2 stays off by default.
- `shard.yml` names the release it ships in (#10).

### Added

- A Mac app from the same rules: the native shell, its build and playtest tools, key bindings shared with the page, and relay co-op with invites (#18, #21).
- `deploy.rb` lists the page's origin for the game's direct TLS socket (#28).

### Where the relay runs

- On an x86_64 Linux server, as the static musl build that `build_linux_relay.rb` and `deploy.rb` make.
- On an Apple silicon Mac, for development and the local TLS relay (guide, step 8).
- arm64 Linux servers are not covered by 0.1.3.

### Upgrading a game from 0.1.2 or earlier

1. Move three pins together: the kit commit in `shard.yml` and `relay/shard.yml`, the Amber commit in `relay/shard.yml` (the one in this release's `sample_game/relay/shard.yml`), and the compiler (step 2 of the [guide](docs/guide.md), run from this release). `verify_toolchain.rb` refuses the Amber commit that 0.1.2 used, and any other compiler.
2. Run `minecart install` in the game's root and in `relay/`, and commit both lockfiles.
3. A game with a `tls_port` needs its page's origin in `websockets.allowed_origins`. `deploy.rb` writes it from `public_url`. If you deploy another way, or players use more than one address, write the list yourself (guide, "Which pages may open the game's socket").
4. To send the security headers, add `plug Amber::Pipe::SecurityHeaders.new` after `Amber::Pipe::Error.new` in both pipelines of `relay/config/routes.cr`. By default no page, your own site's included, can then show the game in a frame, and browsers keep to HTTPS on the whole host (guide, "Security headers").
5. If the page sends a final party copy on `pagehide`, add that listener before `link.connect()`.
6. Rebuild the page and the relay, run the playtest, and deploy both.
