# The Mac shell for a kit game (reports/week-relay-2026-11-28/GK8/mac-design.md):
# bindings to mac/native/game_shell.m and the game-agnostic Crystal pieces
# around them. Required by a game's Mac entry point only, never by the rules
# entry (`require "amber_game_kit"`), so the wasm build never sees it.
require "amber_game_kit"
require "log"

module AmberGameKit::Mac
  # AppKit owns the main thread while a game runs, so fibers never run: the
  # game's entry point sets this log's backend to synchronous dispatch.
  Log = ::Log.for(self)
end

require "./mac/lib_game_shell"
require "./mac/*"
