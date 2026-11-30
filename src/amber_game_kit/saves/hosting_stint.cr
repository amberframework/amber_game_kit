require "json"

module AmberGameKit::Saves
  # One stretch of play under one host. A new stint starts whenever a phone
  # begins hosting the world; `stint_identifier` is a random 64-bit value as
  # 16 hex characters (a string, so JavaScript keeps every bit).
  struct HostingStint
    include JSON::Serializable

    getter stint_identifier : String
    getter first_change_count : Int64

    def initialize(@stint_identifier : String, @first_change_count : Int64)
    end

    def self.begin_at(change_count : Int64) : HostingStint
      new(Random::Secure.hex(8), change_count)
    end
  end
end
