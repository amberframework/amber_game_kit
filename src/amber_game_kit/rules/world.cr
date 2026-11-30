require "json"

module AmberGameKit::Rules
  # The contract a game's world implements so the bridge can run it. The
  # world also needs `def initialize` with no arguments (a fresh world),
  # `include JSON::Serializable` (or `to_json` and `self.from_json`) for the
  # round trip, and may override the class methods below. *A* is the game's
  # action type: `include AmberGameKit::Rules::World(Quest::PlayerAction)`.
  module World(A)
    abstract def advance(elapsed_ms : Float64) : Nil
    abstract def apply(action : A) : ActionResult

    # The answer for an action whose JSON could not be read.
    abstract def refusal_for_an_unreadable_action : ActionResult

    abstract def to_json(json : JSON::Builder)

    macro included
      # The world's format version and its upgrade steps (version 1, none, by default).
      def self.save_format_migration : ::AmberGameKit::Saves::SaveFormatMigration
        ::AmberGameKit::Saves::SaveFormatMigration.new
      end

      # The actions the page binds controls to (none by default).
      def self.action_set : ::AmberGameKit::Input::ActionSet
        ::AmberGameKit::Input::ActionSet.new
      end
    end
  end
end
