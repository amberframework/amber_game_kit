require "amber_game_kit"

module AmberGameKit::Mac
  # When the world is worth keeping (a lap finished, the app quits), then it
  # is written as the kit's SaveEnvelope, the same format a phone keeps, to a
  # temporary file renamed over the save so a crash never leaves half a save.
  struct WriteDeviceSave
    def initialize(@path : DeviceSavePath, @game_identifier : String, @game_format_version : Int32,
                   @history : AmberGameKit::Saves::WorldHistory, @world_json : String)
    end

    def perform : Nil
      Dir.mkdir_p(@path.folder, mode: 0o700)
      envelope = AmberGameKit::Saves::SaveEnvelope.new(@game_identifier, @game_format_version, "", @history.world_identifier,
        @history.change_count, @history.list_of_hosting_stints, Time.utc.to_unix_ms, @world_json)
      temporary = Path.new("#{@path.file}.writing")
      File.write(temporary, envelope.to_json, perm: 0o600)
      File.rename(temporary, @path.file)
    end
  end
end
