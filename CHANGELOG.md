# Changelog

Earlier releases are described in their [release notes](https://github.com/amberframework/amber_game_kit/releases).

## 0.1.5 (2026-12-28)

Patch release on Amber 2.0.0-beta.21 (`19ee2772`).

### Changed

- Pins crystal-alpha 1.22.3-incremental-12 (compiler commit `add764b`) from `crimson-knight/agent-crystal` at tap commit `0ee95ef`, with its new bottles and macOS compiler checksums, in `toolchain.lock.json`, `README.md` and `docs/guide.md`. This release of the compiler repairs a fault that could give a value the class of another value in a collection, and updates the standard library's Beryl to 0.2.14; its [release notes](https://github.com/crimson-knight/crystal/releases/tag/v1.22.3-incremental-12) say who is affected.
- The toolchain folder is now `wasi-33.0m-crystal-1.22.3-incremental-12`, so the next `fetch_wasm_toolchain.rb` run fills it. The WASI SDK, wasm32 libraries and binaryen archives are the same files as before. The wasm32 libraries keep `incremental-11` in their name: the new compiler declares the same wasm32 C bindings and links nothing new from them.
- Pins `minecart` 2025.11.25.13 (tag `v2025.11.25.13`, commit `38ba09b`, built with crystal-alpha 1.22.3-incremental-11) to `amberframework/amber_cli` tap commit `05de824` in `toolchain.lock.json`, `README.md` and `docs/guide.md`.
- `verify_toolchain.rb` still accepts only the exact pinned crystal-alpha and minecart. When one differs, or its tap is at another commit, the refusal now names the pinned version and prints the command that puts the Mac on it, from an older or a newer version.
- The Mac build checks the installed crystal-alpha itself: `build_mac_app.rb` refuses a compiler binary, `crystal-alpha` wrapper or standard library that differs from the sha256 values in `toolchain.lock.json` (#57).
- `web/kit/KIT_VERSION` and the playtest run file name the kit commit the tool ran from, and beside it, as `kit_commit_pinned`, the commit the game's `shard.lock` pins (#57).
- `deploy.rb` refuses a Caddy site file that uses the game's matcher outside the `BEGIN/END amber-game-kit` block, or that names the game's path only inside a nested block such as `not { path }`. A deploy would have left the first without its matcher (#46).
- The sample relay's health line ends with the address the relay saw for the request, so a check after a deploy proves that Caddy passes the visitor's address on (#58).

### Added

- The relay tells a host in every `welcome` how long its room needs before it takes the next full round of party copies (`party_copy_refill_ms`), and `PartyCopyPacer#roomAllowanceReported` paces the page from it. A host that reloads or changes devices sends no copy the relay drops (#60).
- `PartyCopyPacer` has `stopSending()`, `resumeSending()` and `isSendingStopped()`. The sample game uses them, so a page whose world the room refused sends no copies of that world (#50).
- `WorldOrder#isKeptNewerThan` compares the world a promoted host kept with the relay's (#53).
- The save writer reports each write (`onWritten`) and each write the device refused (`onWriteRefused`). The sample game shows `Saved on this device`, `This device could not keep the save` or `Opened from a save file` (#54).

### Fixed

- `web_socket_transport_check.rb` starts the relay again. It lifted `tls_listener.max_open_connections` to 1,000,000, and the relay refuses to start with that above `server.max_connections` - 2. The check now keeps the game's own cap. A relay that ends while the check waits for it is reported at once, with the end of its log.
- The sample game's soak failed a healthy game now and then ("the walker moved 2.1 world px"): its move check always walked toward the middle of the room, and a walker standing beside the short inner wall walked straight into it. The check now lets a tapped walk finish, then walks from where the walker stands with the arrow that has the most open floor ahead, and counts only movement that way. The 4 px limit is unchanged. Each move check records the start, the end, the arrow, the open distance, the wall ahead and the frames drawn.
- `tap_soak.rb` takes a screenshot the moment a check fails or stops on an error, when the page still answers (`freeze/minute-NNN-move.png`, `-panel_tap.png`, `-rules_tap.png`). The `minute-NNN.png` it already kept is from the end of the round, after more play.
- The sample game's TLS listener cap (`tls_listener.max_open_connections`) was equal to the shared `server.max_connections`, 2,000. A full TLS crowd then took every slot, so Caddy's 443 route and `/<game>/health` on the plain listener got no answer, and the TLS listener's own "listener full" refusal never fired. The sample game now sets it to 1,800, and the relay refuses to start with a TLS listener cap above `server.max_connections - 2` or below 1 (`SettingsRefused`) (#41).
- The install steps in `README.md`, `docs/guide.md` and the CI toolchain action trust the crystal-alpha and minecart formulas (`brew trust --formula`) before they install them. Homebrew refuses a formula from a tap the Mac has not trusted, so the steps failed on a new Mac (#66).
- The toolchain install works after Homebrew's catalog moves past a locked version. `install_homebrew_dependencies.rb` reads the six formulas at a locked Homebrew core commit, checks every bottle before it changes an installed version, and pours each file on its own. The install steps and the command `verify_toolchain.rb` prints use `brew install --ignore-dependencies` for crystal-alpha and minecart, so Homebrew keeps the locked versions. `verify_toolchain.rb` judges each dependency by its installed keg; the versions in crystal-alpha's Homebrew receipt come from the catalog (#71).
- A phone or TV that comes back to its room just after its connection closed is no longer counted twice against the active-game cap, where a host got `full`. A screen that asks to watch a room and is turned away keeps the seat or watch it had (#51).
- The sample game opened at `/sample_game`, without the slash at the end, now goes to `/sample_game/`. It showed an unstyled page that did not start (#56).
- A device save that never had a room no longer records an empty former room code, and one that an earlier kit recorded is removed (#49).
- `relay_load/run_capacity.rb` reads a game's `production.yml` that holds timestamps (#55).

### Upgrading from 0.1.4

1. Move the kit commit in `shard.yml` and `relay/shard.yml` to this release's commit, run `minecart install` in the game's root and in `relay/`, and commit both lockfiles. The next steps use the tools of the new commit, under `lib/amber_game_kit/tooling/`.
2. If `relay/config/environments/production.yml` sets `tls_listener.max_open_connections` equal to `server.max_connections` (the pair 0.1.3 and 0.1.4 told games to copy), lower the TLS cap below the shared cap with room for the plain listener: the sample game uses 1,800 under 2,000. The relay refuses to start when the TLS cap is above `server.max_connections - 2`.
3. Move crystal-alpha to 1.22.3-incremental-12 and minecart to 2025.11.25.13: in the game's root, `/usr/bin/ruby lib/amber_game_kit/tooling/verify_toolchain.rb --game-root .` refuses the older versions and prints the commands that put the Mac on the pinned ones. Then `/usr/bin/ruby lib/amber_game_kit/tooling/fetch_wasm_toolchain.rb --chrome` fills the new toolchain folder.
4. Rebuild the page and the relay, run the playtest, and deploy both.

## 0.1.4 (2026-12-11)

Patch release on Amber 2.0.0-beta.21 (`19ee2772`).

### Changed

- Pins `minecart` 2025.11.25.10 revision 7 to `amberframework/amber_cli` tap commit `3514efe` (rebuilt bottles) in `toolchain.lock.json`, `README.md` and `docs/guide.md` (#33).

### Fixed

- The kit writes every P-256 private key with a 32-byte scalar, so Beryl reads it: `dev_server.rb` (the local TLS relay key of guide step 8), the relay load runner's Beryl key and the spec certificate chain. The macOS openssl wrote about 1 key in 250 with 31 bytes. `dev_server.rb` rewrites a saved 31-byte key at 32 bytes, through a new file renamed over the old one, so a crash leaves the saved key whole; the key, and the certificates for it, stay the same. A saved key on a curve other than P-256, which earlier kits loaded, is now refused with an ArgumentError, because Beryl reads only P-256 keys (#38).
- The relay a tool starts now ends with that tool on every exit path: a finished or failed run, Ctrl-C, TERM, and a tool killed outright (KILL, a crash, a cluster-pool job stopped from outside). This covers `playtest.rb --serve`, `tap_soak.rb --serve`, `dev_server.rb --relay`, `local_tls_relay.rb` and `web_socket_transport_check.rb`. Relays had outlived their jobs on build Macs and held their ports. A relay that ignores TERM is now stopped with KILL after a grace, where the tool used to wait for it forever: 10 s for the serve path, `dev_server.rb --relay` and `local_tls_relay.rb` (on Ctrl-C or TERM too), 5 s for `web_socket_transport_check.rb`. Game tools that start a server of their own can use `tooling/owned_process_group.rb` (#34, #37).
- `relay_load/run_capacity.rb` starts the relay again on a game whose production settings set `server.keep_alive_timeout_under_pressure_seconds` (the sample game and every new game since 0.1.3). It lifted `server.max_connections` to 0 and kept the under-pressure timeout, a pair Amber refuses at boot, so every capacity run stopped at "no answer from .../health". The relay home now sets the under-pressure timeout to 0 with the cap (#39).

### Upgrading from 0.1.3

1. Move the kit commit in `shard.yml` and `relay/shard.yml` to the 0.1.4 commit, run `minecart install` in the game's root and in `relay/`, and commit both lockfiles.
2. If `verify_toolchain.rb` reports a `minecart` bottle mismatch, reinstall `minecart` from `amberframework/amber_cli` at tap commit `3514efe` (guide step 2).
3. No `relay/config/environments/production.yml`, `relay/config/routes.cr` or Amber pin changes are needed from 0.1.3. Games on 0.1.2 or earlier follow the 0.1.3 upgrade notes below first (using the 0.1.4 kit commit).

## 0.1.3

We recommend that every game update.

### Changed

- Updates Amber, Beryl and Mica. The README's "Pinned toolchain" table names the exact versions.
- 0.1.3 supports Amber 2.0.0-beta.21 (commit `19ee2772`) only; a newer Amber needs a newer kit release. `verify_toolchain.rb` tells a game on an older Amber which commit to move to, and a game on a newer one to keep it and wait for a kit release that supports it.
- The toolchain moves to crystal-alpha 1.22.3-incremental-10 and minecart 2025.11.25.10 revision 7 (#29).
- A new game's relay sends Amber's security headers with its page, its files and its error pages (#25). An existing game adds them by hand (step 5 below).
- A new game's relay ships HTTP/1.1 connection limits sized for 1,500 players (#23), and every relay allocates nothing for each game message it passes on (#19). An existing game copies the limits (step 3 below).
- A closed tab or a reload closes its socket at once, so the next player takes over after the handoff grace (#28).
- The relay can carry WebSockets over HTTP/2 (#20). A new game's relay keeps HTTP/2 off; an existing game turns it off itself (step 3 below), because Amber 2.0.0-beta.21 turns it on by default.
- `shard.yml` names the release it ships in (#10).

### Added

- A Mac app from the same rules: the native shell, its build and playtest tools, key bindings shared with the page, and relay co-op with invites (#18, #21).
- `deploy.rb` lists the page's origin for the game's direct TLS socket (#28).

### Where the relay runs

- On an x86_64 Linux server, as the static musl build that `build_linux_relay.rb` and `deploy.rb` make. `deploy.rb` builds for x86_64 only and does not check the server's architecture, so deploy to an x86_64 server.
- On an Apple silicon Mac, for development and the local TLS relay (guide, step 8).
- arm64 Linux servers are not covered by 0.1.3: a relay built by `deploy.rb` does not start on one.

### What a game's relay inherits from Amber 2.0.0-beta.21

0.1.2 pinned Amber 2.0.0-beta.16 (`c49aa654`). Moving to beta.21 changes these defaults for a relay whose `relay/config/environments/production.yml` does not set them:

| Setting | Amber beta.16 (0.1.2) | Amber beta.21, unset | Sample game's production.yml in 0.1.3 |
|---|---|---|---|
| `server.http2.enabled` | no HTTP/2 | `true`: ALPN h2 on TLS, h2c on the plain listener | `false` |
| `server.http2.extended_connect` | no HTTP/2 | `true`: WebSockets over HTTP/2 | `true` (applies only with HTTP/2 on) |
| `server.max_connections` | no such setting, no cap | `0`, no cap | `2000` |
| `server.keep_alive_timeout_seconds` | no such setting | `150` | `905` (above Cloudflare's 900 s) |
| `server.keep_alive_timeout_under_pressure_seconds` | no such setting | `0`, off | `5` |
| `server.request_head_timeout_seconds` | no such setting | `0`, none | `10` |
| `server.request_body_timeout_seconds` | no such setting | `0`, none | `30` |
| `server.write_timeout_seconds` | no such setting | `0`, none | `30` |
| `server.gc_max_heap_mib` | no such setting | `0`, no ceiling | `192` |
| `tls_listener.max_open_connections` (the kit's) | `320` | `320` | `2000` |
| WebSocket `Origin` check | none | on: 403 unless the page's origin is the socket's, or is listed | `deploy.rb` lists `public_url`'s origin (step 4 below) |

### Upgrading a game from 0.1.2 or earlier

1. Move the pins together: the kit commit in `shard.yml` and `relay/shard.yml`, the Amber commit in `relay/shard.yml` (the one in this release's `sample_game/relay/shard.yml`), and the toolchain: crystal-alpha, minecart and the wasm32 libraries, installed by step 2 of the [guide](https://github.com/amberframework/amber_game_kit/blob/v0.1.3/docs/guide.md) run from this release. `verify_toolchain.rb` refuses the Amber commit that 0.1.2 used, and any tool that differs from the lock.
2. Run `minecart install` in the game's root and in `relay/`, and commit both lockfiles.
3. Copy the relay's limits into `relay/config/environments/production.yml`, under the sections of the same names (keep your own `host`, `port` and `secret_key_base`):

   ```yaml
   server:
     http2:
       enabled: false
       extended_connect: true
     max_connections: 2000
     keep_alive_timeout_seconds: 905
     keep_alive_timeout_under_pressure_seconds: 5
     request_head_timeout_seconds: 10
     request_body_timeout_seconds: 30
     write_timeout_seconds: 30
     gc_max_heap_mib: 192

   tls_listener:
     max_open_connections: 1800
   ```

   Why: without them Amber beta.21 serves HTTP/2, leaves connections uncapped and closes idle connections after 150 s. On a $4 droplet the kit measured about 349 KiB per player over HTTP/2 against 131 KiB over HTTP/1.1; every HTTP/2 ramp reached the droplet's 512 MiB near 800 players. An idle timeout below Cloudflare's 900 s makes it answer 520. The comments in this release's `sample_game/relay/config/environments/production.yml` explain each number; size `max_connections`, `gc_max_heap_mib` and `max_open_connections` to your server.
4. A game with a `tls_port` needs its page's origin in `websockets.allowed_origins`. `deploy.rb` writes it from `public_url`. If you deploy another way, or players use more than one address, write the list yourself (guide, "Which pages may open the game's socket").
5. To send the security headers, add `plug Amber::Pipe::SecurityHeaders.new` after `Amber::Pipe::Error.new` in both pipelines of `relay/config/routes.cr`. By default no page, your own site's included, can then show the game in a frame, and browsers keep to HTTPS on the whole host (guide, "Security headers").
6. If the page sends a final party copy on `pagehide`, add that listener before `link.connect()`.
7. Rebuild the page and the relay, run the playtest, and deploy both.
