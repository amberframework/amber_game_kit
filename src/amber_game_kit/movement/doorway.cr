module AmberGameKit::Movement
  # A tile that carries the player to another place. `destination` is the
  # index the game's place lookup answers for that place.
  record Doorway, column : Int32, row : Int32, destination : Int32, arrival_x : Float64, arrival_y : Float64
end
