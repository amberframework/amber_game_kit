# Security policy

## Reporting a vulnerability

Please report security problems privately through a [GitHub security advisory](https://github.com/amberframework/amber_game_kit/security/advisories/new), or by email to agent_c@agentc.consulting. Include the kit commit, what an attacker could do, and the steps to see it.

Please keep the details private until a fix is released.

## What is in scope

- The relay base (`src/amber_game_kit/relay/`): rooms, seats, host handoff, reopen and seat tokens, direct-link signaling, TURN credentials, the TLS listener, visitor limits and bans.
- The page modules (`web/kit/`): invite links, device saves, save file import, the relay link.
- The rules bridge and the save envelope (`src/amber_game_kit/`).
- The tooling that builds and deploys a game (`tooling/`), including toolchain verification and the dev server's local certificate authority.

## Supported versions

The kit is pre-release (0.1.x). Fixes land on the newest commit; games take them by moving their pinned kit commit.

## How the kit limits harm

- Saves live on players' devices; the relay keeps nothing between sessions, and no save carries names, addresses or tokens.
- Every tool, toolchain archive and GitHub Action is pinned to an exact version and checked by hash; a mismatch stops the build.
- The relay and the dev server accept TLS 1.3 only.
