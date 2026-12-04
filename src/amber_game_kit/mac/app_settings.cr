module AmberGameKit::Mac
  # A game's Mac settings as its config/mac_app.json gives them.
  # tooling/build_mac_app.rb writes build/mac/mac_app_settings.cr, which sets
  # <crystal_module>::Mac::APP_SETTINGS to one of these; config/bindings.json,
  # when the game has one, becomes keyboard_binding_overrides.
  struct AppSettings
    getter bundle_identifier : String
    getter display_name : String
    getter window_scale : Float64
    getter frames_per_second : Int32
    getter keyboard_binding_overrides : KeyboardBindings

    def initialize(@bundle_identifier : String, @display_name : String, @window_scale : Float64, @frames_per_second : Int32,
                   @keyboard_binding_overrides : KeyboardBindings = KeyboardBindings.new)
    end

    # The keys a game's actions answer to: the page layer's defaults with
    # config/bindings.json on top. Raises KeyboardBindingsError naming every
    # binding that does not fit the game's actions.
    def keyboard_bindings_for(action_set : AmberGameKit::Input::ActionSet) : KeyboardBindings
      list_of_problems = keyboard_binding_overrides.list_of_problems_for(action_set)
      raise KeyboardBindingsError.new(list_of_problems.join("; ")) unless list_of_problems.empty?
      KeyboardBindings.defaults_for(action_set).overridden_by(keyboard_binding_overrides)
    end
  end

  # What a run was asked to do, from the app's command line:
  #   [--playtest] [--record PATH] [--report PATH] [--check-save] [--save-root FOLDER]
  struct RunOptions
    getter? playtest : Bool
    getter recording_path : String?
    getter report_path : String?
    getter? check_save : Bool
    # A folder in place of ~/Library/Application Support (the playtest keeps its save in its job folder).
    getter save_root : String?

    def initialize(@playtest : Bool = false, @recording_path : String? = nil, @report_path : String? = nil,
                   @check_save : Bool = false, @save_root : String? = nil)
    end

    def self.from_arguments(list_of_arguments : Array(String)) : RunOptions
      RunOptions.new(playtest: list_of_arguments.includes?("--playtest"), recording_path: value_after(list_of_arguments, "--record"),
        report_path: value_after(list_of_arguments, "--report"), check_save: list_of_arguments.includes?("--check-save"),
        save_root: value_after(list_of_arguments, "--save-root"))
    end

    private def self.value_after(list_of_arguments : Array(String), flag : String) : String?
      index = list_of_arguments.index(flag)
      index ? list_of_arguments[index + 1]? : nil
    end

    # Where the device save lives for this run.
    def save_path_for(bundle_identifier : String) : DeviceSavePath
      root = save_root
      root ? DeviceSavePath.new(bundle_identifier, root) : DeviceSavePath.new(bundle_identifier)
    end
  end
end
