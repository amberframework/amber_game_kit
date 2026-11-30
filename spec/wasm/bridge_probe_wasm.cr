# A tiny world built with the kit's bridge, to prove the rules side compiles
# to wasm32-wasi and answers the same as the native build. Build it with
# tooling (see the GK2 report) and keep the built .wasm out of git.
require "../../src/amber_game_kit"

module BridgeProbe
  struct ActionResult
    include JSON::Serializable
    include AmberGameKit::Rules::ActionResult

    getter? accepted : Bool
    getter text : String

    def initialize(@accepted : Bool, @text : String = "")
    end
  end

  # Pushes the ball with a velocity in world pixels per second.
  struct PushBall
    include JSON::Serializable

    getter push_x : Float64
    getter push_y : Float64
  end

  class Yard
    include AmberGameKit::Movement::TileGrid

    LIST_OF_ROWS = [
      "##########",
      "#........#",
      "#..##....#",
      "#.......D#",
      "##########",
    ]

    def tile_size : Int32
      16
    end

    def columns : Int32
      LIST_OF_ROWS.first.size
    end

    def rows : Int32
      LIST_OF_ROWS.size
    end

    def blocked?(column : Int32, row : Int32) : Bool
      return true unless (0...rows).includes?(row) && (0...columns).includes?(column)
      LIST_OF_ROWS[row][column] == '#'
    end

    def doorway_at(column : Int32, row : Int32) : AmberGameKit::Movement::Doorway?
      return nil if blocked?(column, row)
      return nil unless LIST_OF_ROWS[row][column] == 'D'
      AmberGameKit::Movement::Doorway.new(column, row, 0, 24.0, 26.0)
    end
  end

  module Atlas
    YARD = Yard.new

    def self.place(place_index : Int32) : AmberGameKit::Movement::TileGrid
      YARD
    end
  end

  class World
    include JSON::Serializable
    include AmberGameKit::Rules::World(PushBall)

    getter list_of_bodies : Array(AmberGameKit::Physics::Body) = [
      AmberGameKit::Physics::Body.new(AmberGameKit::Movement::Point.new(40.0, 30.0), radius: 5.0, friction_per_second: 0.8, restitution: 0.5),
      AmberGameKit::Physics::Body.new(AmberGameKit::Movement::Point.new(100.0, 40.0), radius: 6.0, mass: 2.0, restitution: 0.5),
    ]
    getter clock : AmberGameKit::Physics::PhysicsClock = AmberGameKit::Physics::PhysicsClock.new

    def initialize
    end

    def advance(elapsed_ms : Float64) : Nil
      step = AmberGameKit::Physics::AdvanceBodies.new(list_of_bodies, clock, elapsed_ms, Atlas::YARD).perform
      @list_of_bodies = step.list_of_bodies
      @clock = step.clock
    end

    def apply(action : PushBall) : ActionResult
      ball = list_of_bodies.first
      push = AmberGameKit::Movement::Point.new(action.push_x, action.push_y)
      @list_of_bodies = [ball.moving_at(ball.velocity + push)] + list_of_bodies[1..]
      ActionResult.new(true)
    end

    def refusal_for_an_unreadable_action : ActionResult
      ActionResult.new(false, "That push could not be read")
    end

    def self.action_set : AmberGameKit::Input::ActionSet
      AmberGameKit::Input::ActionSet.new.axis2(:push).tap_target(:walk_to)
    end
  end
end

AmberGameKit::Bridge.export_rules(prefix: "probe", world: BridgeProbe::World, action: BridgeProbe::PushBall,
  place_lookup: BridgeProbe::Atlas, input_capacity: 65_536)

AmberGameKit::Bridge.export_json("probe", "export_names") do
  AmberGameKit::Bridge.list_of_export_names.join("\n")
end
