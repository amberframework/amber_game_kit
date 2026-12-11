# Rules side of the Amber Game Kit. Compiles natively (for specs) and to wasm32-wasi
# (for the page). It never requires Amber; the relay base lives in
# "amber_game_kit/relay".
require "json"

module AmberGameKit
  VERSION = "0.1.4"
end

require "./amber_game_kit/error"
require "./amber_game_kit/movement"
require "./amber_game_kit/physics"
require "./amber_game_kit/saves"
require "./amber_game_kit/input"
require "./amber_game_kit/rules"
require "./amber_game_kit/bridge"
