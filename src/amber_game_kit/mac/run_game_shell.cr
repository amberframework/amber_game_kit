module AmberGameKit::Mac
  # What a game gives the shell: its window settings, a frame handler and a
  # quit handler. The shell calls them on the main thread from AppKit's run
  # loop, which runs inside Crystal's main fiber.
  abstract class GameOnMac
    abstract def frame(elapsed_ms : Float64) : Nil
    abstract def will_quit : Nil
  end

  # The window and run settings a game hands the shell.
  struct ShellSettings
    getter title : String
    getter world_width : Float64
    getter world_height : Float64
    getter window_scale : Float64
    getter frames_per_second : Int32
    getter? playtest : Bool
    getter recording_path : String?
    getter clear_color : Color
    # World units the HUD band covers at the top of the picture.
    getter hud_band_height : Float64

    def initialize(@title : String, @world_width : Float64, @world_height : Float64, @window_scale : Float64,
                   @frames_per_second : Int32, @playtest : Bool, @recording_path : String?, @clear_color : Color,
                   @hud_band_height : Float64)
    end
  end

  # When a game starts on the Mac, then the shell opens its window and runs
  # AppKit's loop until the app quits; this call does not return before then.
  struct RunGameShell
    # Keeps the game reachable from the collector while C holds only its pointer.
    @@running_game : GameOnMac? = nil

    def initialize(@settings : ShellSettings, @game : GameOnMac)
    end

    def perform : Nil
      # AppKit's loop runs on the main thread inside Crystal's main fiber, and
      # the game's frame runs inside it. Under execution contexts (the default
      # runtime) the monitor thread may detach the main thread's scheduler
      # while the frame is in a `Fiber.syscall` (a file open in a save, for
      # one); the main fiber, AppKit's frames on its stack, then resumes on a
      # pool thread and the frame tick pops its autorelease pool there
      # (GK8M2 pool crash: signal 11 at 0x10 in objc_autoreleasePoolPop).
      # The single-thread scheduler never moves a fiber off its thread;
      # tooling/build_mac_app.rb passes -Dwithout_mt.
      {% unless flag?(:without_mt) %}
        {% raise "AmberGameKit::Mac::RunGameShell needs -Dwithout_mt: AppKit's frames must stay on the main thread (tooling/build_mac_app.rb passes it)" %}
      {% end %}
      @@running_game = @game
      title = @settings.title
      recording_path = @settings.recording_path || ""
      native_settings = LibGameShell::Settings.new(
        title: title.to_unsafe, world_width: @settings.world_width.to_f32, world_height: @settings.world_height.to_f32,
        window_scale: @settings.window_scale.to_f32, frames_per_second: @settings.frames_per_second,
        is_playtest: @settings.playtest? ? 1 : 0, recording_path: recording_path.to_unsafe,
        clear_r: @settings.clear_color.red, clear_g: @settings.clear_color.green, clear_b: @settings.clear_color.blue,
        hud_band_height: @settings.hud_band_height.to_f32)
      callbacks = LibGameShell::Callbacks.new(
        frame: ->(data : Void*, elapsed_ms : Float64) { RunGameShell.call_frame(data, elapsed_ms) },
        will_quit: ->(data : Void*) { RunGameShell.call_will_quit(data) },
        data: Box(GameOnMac).box(@game))
      LibGameShell.game_shell_run(pointerof(native_settings), pointerof(callbacks))
    end

    # An exception must not unwind through AppKit's frames: it is printed and the app quits.
    def self.call_frame(data : Void*, elapsed_ms : Float64) : Nil
      Box(GameOnMac).unbox(data).frame(elapsed_ms)
    rescue error
      Log.error(exception: error) { "A frame failed; the app quits" }
      LibGameShell.game_shell_quit
    end

    def self.call_will_quit(data : Void*) : Nil
      Box(GameOnMac).unbox(data).will_quit
    rescue error
      Log.error(exception: error) { "The quit handler failed" }
    end
  end
end
