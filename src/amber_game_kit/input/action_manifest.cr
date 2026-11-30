require "json"

module AmberGameKit::Input
  # The JSON `_action_manifest` answers: every declared action in order.
  struct ActionManifest
    include JSON::Serializable

    getter manifest_version : Int32 = 1
    getter list_of_actions : Array(DeclaredAction)

    def initialize(@list_of_actions : Array(DeclaredAction))
    end
  end
end
