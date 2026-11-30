require "json"

module AmberGameKit::Saves
  # The part of a save that outlives the world JSON: which world this is, how
  # many changes it has had, and who hosted when. The bridge keeps one beside
  # the live world.
  struct WorldHistory
    include JSON::Serializable

    getter world_identifier : String
    getter change_count : Int64
    getter list_of_hosting_stints : Array(HostingStint)

    def initialize(@world_identifier : String, @change_count : Int64, @list_of_hosting_stints : Array(HostingStint))
    end

    # A brand-new world, hosted by this phone from change 0.
    def self.begin_new_world : WorldHistory
      new(Random::Secure.hex(16), 0_i64, [HostingStint.begin_at(0_i64)])
    end

    # The history of a loaded save, with a new stint because this phone now hosts it.
    def self.continue_from(envelope : SaveEnvelope) : WorldHistory
      list_of_hosting_stints = envelope.list_of_hosting_stints + [HostingStint.begin_at(envelope.change_count)]
      new(envelope.world_identifier, envelope.change_count, list_of_hosting_stints)
    end

    def after_one_change : WorldHistory
      WorldHistory.new(world_identifier, change_count + 1, list_of_hosting_stints)
    end
  end
end
