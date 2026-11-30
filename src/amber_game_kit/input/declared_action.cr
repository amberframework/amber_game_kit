require "json"

module AmberGameKit::Input
  # One action a game declares, as the manifest lists it.
  struct DeclaredAction
    include JSON::Serializable

    getter action_identifier : String
    getter action_kind : ActionKind

    def initialize(@action_identifier : String, @action_kind : ActionKind)
    end
  end
end
