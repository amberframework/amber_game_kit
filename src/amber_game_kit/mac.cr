# The Mac shell for a kit game (reports/week-relay-2026-11-28/GK8/mac-design.md):
# bindings to mac/native/game_shell.m and the game-agnostic Crystal pieces
# around them. A game requires it from its Mac entry point only:
#
#   require "amber_game_kit/mac"
#
# never from its rules (`require "amber_game_kit"`), so the wasm build never
# sees it. tooling/build_mac_app.rb compiles the native shim and links it.
require "../amber_game_kit"
require "json"
require "log"

module AmberGameKit::Mac
  # AppKit owns the main thread while a game runs, so fibers never run: the
  # game's entry point sets this log's backend to synchronous dispatch.
  Log = ::Log.for(self)
end

require "./mac/lib_game_shell"
require "./mac/*"
require "./mac/playtest/*"

# The relay link (reports/week-relay-2026-11-28/GK8M2/mac-relay-design.md,
# section 2): the relay files the Mac shares with the server, by path, so
# nothing Amber-side (or Regex, so no PCRE2) enters the Mac link.
require "base64"
require "./relay/hmac_sha1"
require "./relay/ice_server"
require "./relay/envelope"
require "./invite/*"
require "./mac/relay/relay_socket"
require "./mac/relay/*"
