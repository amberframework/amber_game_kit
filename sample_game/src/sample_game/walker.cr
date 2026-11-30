require "json"

module SampleGame
  # One seat's player: who it is and where its feet stand, in world pixels.
  struct Walker
    include JSON::Serializable

    getter player_id : String
    getter feet_x : Float64
    getter feet_y : Float64

    def initialize(@player_id : String, @feet_x : Float64, @feet_y : Float64)
    end

    def standing_at(feet_x : Float64, feet_y : Float64) : Walker
      Walker.new(player_id, feet_x, feet_y)
    end
  end
end
