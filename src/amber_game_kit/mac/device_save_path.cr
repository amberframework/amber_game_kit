module AmberGameKit::Mac
  # Where a Mac game keeps its device save:
  # ~/Library/Application Support/<bundle identifier>/save.json
  # (specs give another root folder).
  struct DeviceSavePath
    getter bundle_identifier : String
    getter root_folder : String

    def initialize(@bundle_identifier : String, @root_folder : String = (Path.home / "Library" / "Application Support").to_s)
    end

    def folder : Path
      Path.new(root_folder) / bundle_identifier
    end

    def file : Path
      folder / "save.json"
    end
  end
end
