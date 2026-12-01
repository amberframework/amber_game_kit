# Your first co-op browser game

From an empty folder to a game you and a friend play in the same room, using the Amber Game Kit as it is today.

> [!NOTE]
> `amber new my_game --type game` will write all of this for you; it arrives with the generator (card GK6). Until then you start from the kit's sample game.

## 1. Install the pinned toolchain

The kit builds only with the exact tools in [`toolchain.lock.json`](../toolchain.lock.json). Install crystal-alpha and minecart from their taps checked out at the locked commits, the same way the kit's CI does:

```sh
brew tap crimson-knight/agent-crystal
git -C "$(brew --repo crimson-knight/agent-crystal)" fetch --quiet origin d886be7a864a2df3532d31a0beb167257881e605
git -C "$(brew --repo crimson-knight/agent-crystal)" checkout --quiet --detach d886be7a864a2df3532d31a0beb167257881e605
brew tap amberframework/amber_cli
git -C "$(brew --repo amberframework/amber_cli)" fetch --quiet origin 6beaf1c891f36d7da83cf6f59536df9af36b6a05
git -C "$(brew --repo amberframework/amber_cli)" checkout --quiet --detach 6beaf1c891f36d7da83cf6f59536df9af36b6a05
HOMEBREW_NO_AUTO_UPDATE=1 brew install crimson-knight/agent-crystal/agent-crystal amberframework/amber_cli/minecart
```

## 2. Start from the sample game

```sh
mkdir my_game
cd my_game
git clone https://github.com/amberframework/amber_game_kit.git ../amber_game_kit
git -C ../amber_game_kit checkout --quiet 4483ed12ad0fecad8a56ce2a7cdf1e3aca872ae8
cp -R ../amber_game_kit/sample_game/. .
```

You now have a whole game: Crystal rules in `src/`, the page in `web/`, an Amber V2 relay in `relay/`, settings in `config/`, and playtest steps and a soak bot in `tooling/`.

## 3. Depend on the kit by commit

The sample game points at the kit by folder. Point both manifests at the kit's commit instead, then let minecart write the lockfiles:

```sh
/usr/bin/ruby -i -pe 'sub(%r{^    path: \.\.(/\.\.)?$}, "    github: amberframework/amber_game_kit\n    commit: 4483ed12ad0fecad8a56ce2a7cdf1e3aca872ae8")' shard.yml relay/shard.yml
rm shard.lock relay/shard.lock
minecart install
(cd relay && minecart install)
```

Both `shard.lock` files now pin the same kit commit with its checksum. Commit them, and use `minecart install --frozen` from here on.

## 4. Build

```sh
/usr/bin/ruby lib/amber_game_kit/tooling/fetch_wasm_toolchain.rb --chrome
/usr/bin/ruby lib/amber_game_kit/tooling/build_wasm.rb
/usr/bin/ruby lib/amber_game_kit/tooling/build_web.rb
cd relay
mkdir -p bin
crystal-alpha build src/relay.cr -o bin/relay
cd ..
```

`build_wasm.rb` checks the toolchain first and stops on any mismatch; it also refuses a build that lacks the `--spill-pointers` pass the wasm32 collector needs.

## 5. Play with a friend

```sh
(cd relay && ./bin/relay)
```

Open <http://127.0.0.1:4232/sample_game/>. Your page opens a room and becomes its host. Press <kbd>Invite</kbd>: the panel shows the room code, the join link and its QR code. Open that link in a second browser window and you have a guest in the same room; press <kbd>Use</kbd> or <kbd>Space</kbd> on either one and both see the lamp change.

> [!NOTE]
> A friend's phone joins by scanning the QR code once the page and the relay are reachable from that phone over HTTPS (a deployed game, through `tooling/deploy.rb`). `tooling/dev_server.rb --phones` serves the page to phones on your network over HTTPS and prints a QR code of its link.

## 6. Check it against the budget

```sh
/usr/bin/ruby lib/amber_game_kit/tooling/playtest.rb --minutes 3 --runner local --serve --run first
/usr/bin/ruby lib/amber_game_kit/tooling/budget_check.rb build/playtest/first.json
```

The playtest drives every action kind on the reference phone profile, has a guest join by the invite link, saves and reloads, and drops the relay link; the budget check prints each measure, its value and its budget, and exits 1 on a miss.

## 7. Make it yours

- Rules: `src/sample_game/world.cr`, `player_action.cr` and `room.cr`; actions are declared once and the page reads them.
- Page: `web/js/sample_game.js`, `web/css/`, and `web/game_config.js` for the game id, save keys, bindings and invite text.
- Relay messages: `relay/config/initializers/game_kit.cr`.
- Budget: lower any number in `config/performance_budget.json`.
- The name `sample_game` appears in each of these; `grep -rn sample_game --exclude-dir=lib .` lists them all.
