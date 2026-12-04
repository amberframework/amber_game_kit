module AmberGameKit::Mac::Playtest
  # One scripted stage's outcome, in the order the stages ran.
  struct StageResult
    include JSON::Serializable

    getter stage : String
    getter? passed : Bool
    getter detail : String
    getter finished_at_ms : Float64

    def initialize(@stage : String, @passed : Bool, @detail : String, @finished_at_ms : Float64)
    end
  end
end
