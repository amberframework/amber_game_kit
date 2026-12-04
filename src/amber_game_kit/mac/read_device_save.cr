require "amber_game_kit"

module AmberGameKit::Mac
  # When the app starts, then the device save is read through the kit's
  # LoadSave (game check, digest check, format migrations). No save yet is
  # an empty result with no message; a refused or unreadable save keeps its
  # message for the HUD and is left on disk untouched.
  struct ReadDeviceSave
    record Result, envelope : AmberGameKit::Saves::SaveEnvelope?, message : String

    def initialize(@path : DeviceSavePath, @game_identifier : String, @migration : AmberGameKit::Saves::SaveFormatMigration)
    end

    def perform : Result
      return Result.new(nil, "") unless File.exists?(@path.file)
      outcome = AmberGameKit::Saves::LoadSave.new(File.read(@path.file), @game_identifier, @migration).perform
      Result.new(outcome.envelope, outcome.message)
    rescue error : IO::Error | File::Error
      Result.new(nil, "The save could not be read: #{error.message}")
    end
  end
end
