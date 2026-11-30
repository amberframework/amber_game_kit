require "json"

module AmberGameKit::Saves
  # When a phone opens a save file, then the envelope is read, checked
  # against its digest and this game, and an older world format is upgraded
  # step by step; a save from a newer build is refused with the message the
  # page shows.
  struct LoadSave
    NEWER_VERSION_MESSAGE = "This save is from a newer version; refresh to update"
    UNREADABLE_MESSAGE    = "This save could not be read"
    OTHER_GAME_MESSAGE    = "This save belongs to a different game"
    DAMAGED_MESSAGE       = "This save is damaged"

    record Result, outcome : LoadOutcome, message : String, envelope : SaveEnvelope? = nil do
      def loaded? : Bool
        outcome.loaded?
      end
    end

    def initialize(@save_json : String, @game_identifier : String, @migration : SaveFormatMigration)
    end

    def perform : Result
      envelope = SaveEnvelope.from_json(@save_json)
      return Result.new(LoadOutcome::Newer, NEWER_VERSION_MESSAGE) if envelope.kit_format_version > SaveEnvelope::KIT_FORMAT_VERSION
      return Result.new(LoadOutcome::Refused, OTHER_GAME_MESSAGE) unless envelope.game_identifier == @game_identifier
      return Result.new(LoadOutcome::Refused, DAMAGED_MESSAGE) unless envelope.world_matches_its_digest?
      return Result.new(LoadOutcome::Newer, NEWER_VERSION_MESSAGE) if envelope.game_format_version > @migration.current_version
      upgraded_world_json(envelope)
    rescue JSON::ParseException | JSON::SerializableError
      Result.new(LoadOutcome::Refused, UNREADABLE_MESSAGE)
    end

    private def upgraded_world_json(envelope : SaveEnvelope) : Result
      version = envelope.game_format_version
      world_json = envelope.world_json
      while version < @migration.current_version
        step = @migration.step_from(version)
        return Result.new(LoadOutcome::Refused, "This save's version #{version} has no upgrade") unless step
        world_json = step.upgrade.call(world_json)
        version += 1
      end
      upgraded = SaveEnvelope.new(envelope.game_identifier, version, envelope.room_code, envelope.world_identifier,
        envelope.change_count, envelope.list_of_hosting_stints, envelope.written_at_unix_ms, world_json)
      Result.new(LoadOutcome::Loaded, "", upgraded)
    end
  end
end
