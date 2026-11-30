require "spec"
require "../src/amber_game_kit"

module AmberGameKit::SpecSupport
  # A tile map drawn from text rows: '#' is blocked, 'D' is a doorway to
  # place 2 arriving at (40, 50), anything else is open floor.
  class TextGrid
    include AmberGameKit::Movement::TileGrid

    getter list_of_rows : Array(String)
    getter tile_size : Int32

    def initialize(@list_of_rows : Array(String), @tile_size : Int32 = 16)
    end

    def columns : Int32
      list_of_rows.first.size
    end

    def rows : Int32
      list_of_rows.size
    end

    def blocked?(column : Int32, row : Int32) : Bool
      return true unless (0...rows).includes?(row) && (0...columns).includes?(column)
      list_of_rows[row][column] == '#'
    end

    def doorway_at(column : Int32, row : Int32) : AmberGameKit::Movement::Doorway?
      return nil if blocked?(column, row)
      return nil unless list_of_rows[row][column] == 'D'
      AmberGameKit::Movement::Doorway.new(column, row, 2, 40.0, 50.0)
    end
  end

  ROOM_WITH_A_WALL = [
    "######",
    "#....#",
    "#.##.#",
    "#..#.#",
    "#....#",
    "######",
  ]

  OPEN_FIELD = [
    "##########",
    "#........#",
    "#........#",
    "#........#",
    "#........#",
    "#........#",
    "#........#",
    "##########",
  ]

  def self.envelope(world_identifier : String = "w1", change_count : Int64 = 0_i64,
                    list_of_hosting_stints : Array(AmberGameKit::Saves::HostingStint) = [stint("a", 0)],
                    world_json : String = %({"score":1}), game_format_version : Int32 = 1,
                    game_identifier : String = "probe") : AmberGameKit::Saves::SaveEnvelope
    AmberGameKit::Saves::SaveEnvelope.new(game_identifier, game_format_version, "ABCD", world_identifier, change_count,
      list_of_hosting_stints, 1_700_000_000_000_i64, world_json)
  end

  def self.stint(stint_identifier : String, first_change_count : Int64 | Int32) : AmberGameKit::Saves::HostingStint
    AmberGameKit::Saves::HostingStint.new(stint_identifier, first_change_count.to_i64)
  end
end
