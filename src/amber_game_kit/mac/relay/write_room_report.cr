module AmberGameKit::Mac
  # When the room changes, then the room report is written to *path* through
  # a temporary file renamed over it, so a reader never sees half a report.
  struct WriteRoomReport
    def initialize(@path : Path, @room_report : RoomReport)
    end

    def perform : Nil
      Dir.mkdir_p(@path.parent)
      temporary = Path.new("#{@path}.writing")
      File.write(temporary, @room_report.to_pretty_json)
      File.rename(temporary, @path)
    end
  end
end
