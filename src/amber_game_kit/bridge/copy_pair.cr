require "json"

module AmberGameKit::Bridge
  # The two envelopes the page puts in the input buffer for `_compare_copies`.
  struct CopyPair
    include JSON::Serializable

    getter first_envelope : Saves::SaveEnvelope
    getter second_envelope : Saves::SaveEnvelope
  end

  # What `_compare_copies` answers. An unreadable pair answers `readable: false`.
  struct CopyComparison
    include JSON::Serializable

    getter? readable : Bool
    getter copy_relation : Saves::CopyRelation

    def initialize(@readable : Bool, @copy_relation : Saves::CopyRelation)
    end
  end
end
