# The C ABI of mac/native/game_shell.h. The object file and the system
# frameworks are passed to the linker by tooling/build_mac_app.rb.
@[Link(framework: "AppKit")]
@[Link(framework: "Metal")]
@[Link(framework: "MetalKit")]
@[Link(framework: "QuartzCore")]
@[Link(framework: "GameController")]
@[Link(framework: "AVFoundation")]
@[Link(framework: "CoreMedia")]
@[Link(framework: "CoreVideo")]
@[Link(framework: "CoreText")]
@[Link(framework: "ImageIO")]
@[Link(framework: "UniformTypeIdentifiers")]
@[Link(framework: "Foundation")]
@[Link(framework: "Security")]
lib LibGameShell
  KEY_COUNT        = 128
  CONTROLLER_SLOTS =   4
  HUD_LINES        =   3

  struct Vertex
    x : Float32
    y : Float32
    r : Float32
    g : Float32
    b : Float32
    a : Float32
  end

  alias FrameCallback = (Void*, Float64) -> Void
  alias QuitCallback = Void* -> Void

  struct Settings
    title : LibC::Char*
    world_width : Float32
    world_height : Float32
    window_scale : Float32
    frames_per_second : Int32
    is_playtest : Int32
    recording_path : LibC::Char*
    clear_r : Float32
    clear_g : Float32
    clear_b : Float32
    hud_band_height : Float32
  end

  struct Callbacks
    frame : FrameCallback
    will_quit : QuitCallback
    data : Void*
  end

  struct Keyboard
    held : UInt8[128]
    is_window_key : Int32
  end

  struct Controller
    is_connected : Int32
    is_simulated : Int32
    left_x : Float32
    left_y : Float32
    right_x : Float32
    right_y : Float32
    left_trigger : Float32
    right_trigger : Float32
    button_a : Int32
    button_b : Int32
    button_x : Int32
    button_y : Int32
    button_menu : Int32
    dpad_up : Int32
    dpad_down : Int32
    dpad_left : Int32
    dpad_right : Int32
  end

  struct Mouse
    x : Float32
    y : Float32
    is_primary_held : Int32
    click_count : Int32
  end

  struct SimulatedControllerValues
    left_x : Float32
    left_y : Float32
    right_trigger : Float32
    button_a : Int32
    button_menu : Int32
  end

  struct Counters
    frames_rendered : Int64
    frames_recorded : Int64
    drawables_presented : Int64
    # Posted keys the frame tick handed to [NSApp sendEvent:] (the window was key).
    keys_routed_through_application : Int64
    # Posted keys handed to the window's own sendEvent: (the window was not key).
    keys_routed_through_window : Int64
    frames_dropped_by_recorder : Int64
    stills_written : Int64
  end

  # Relay sockets (mac/native/game_shell_relay.m).
  RELAY_SOCKET_SLOTS         = 4
  RELAY_MAX_MESSAGE_BYTES    = 1024 * 1024
  TLS_PROTOCOL_VERSION_TLS13 = 0x0304

  struct RelayStatus
    state : Int32
    close_code : Int32
    error_code : Int32
    negotiated_tls_version : Int32
    queued_message_count : Int32
    last_pong_age_ms : Int32
    pongs_received : Int32
    has_opened : Int32
  end

  struct RelayCounters
    tls_minimum_version : Int32
    is_trusting_anchor : Int32
    opens_started : Int64
    opens_succeeded : Int64
    opens_failed : Int64
    messages_sent : Int64
    messages_received : Int64
    bytes_sent : Int64
    bytes_received : Int64
    sends_refused : Int64
    binary_frames_dropped : Int64
    overflow_closes : Int64
    late_callbacks_ignored : Int64
    wakes : Int64
    abandoned_tasks_cancelled : Int64
    server_trust_refusals : Int64
  end

  # World units.
  struct Rect
    x : Float32
    y : Float32
    width : Float32
    height : Float32
  end

  enum RoomCommand
    None         = 0
    Host         = 1
    ToggleInvite = 2
    Join         = 3
    Leave        = 4
  end

  fun game_shell_relay_open(url_utf8 : LibC::Char*) : Int32
  fun game_shell_relay_send(socket : Int32, utf8 : LibC::Char*, byte_count : Int32) : Int32
  fun game_shell_relay_poll(socket : Int32, out : LibC::Char*, capacity : Int32) : Int32
  fun game_shell_relay_status(socket : Int32, out : RelayStatus*) : Void
  fun game_shell_relay_ping(socket : Int32) : Void
  fun game_shell_relay_close(socket : Int32, close_code : Int32) : Void
  fun game_shell_relay_counters(out : RelayCounters*) : Void
  fun game_shell_relay_trust_anchor(certificate_path_utf8 : LibC::Char*) : Int32
  fun game_shell_relay_wait_for_sends(timeout_ms : Int32) : Int32
  fun game_shell_set_invite(join_url_utf8 : LibC::Char*, code_utf8 : LibC::Char*, modules : UInt8*, module_count : Int32,
                            panel : Rect*, is_shown : Int32) : Void
  fun game_shell_take_room_command : Int32
  fun game_shell_take_join_text(out : LibC::Char*, capacity : Int32) : Int32

  fun game_shell_run(settings : Settings*, callbacks : Callbacks*) : Void
  fun game_shell_submit_triangles(list : Vertex*, count : Int32) : Void
  fun game_shell_set_hud_text(utf8 : LibC::Char*, line : Int32) : Void
  fun game_shell_keyboard_snapshot(out : Keyboard*) : Void
  fun game_shell_controller_snapshot(slot : Int32, out : Controller*) : Int32
  fun game_shell_mouse_snapshot(out : Mouse*) : Void
  fun game_shell_counters(out : Counters*) : Void
  fun game_shell_quit : Void
  fun game_shell_frame_interval_samples(out : Float64*, capacity : Int32) : Int32
  fun game_shell_frame_work_samples(out : Float64*, capacity : Int32) : Int32
  fun game_shell_resident_bytes : Int64
  fun game_shell_gpu_time_samples(out : Float64*, capacity : Int32) : Int32
  fun game_shell_response_samples(out : Float64*, capacity : Int32) : Int32
  fun game_shell_playtest_post_timed_key(key_code : UInt16, is_down : Int32) : Void
  fun game_shell_playtest_mark_response : Void
  fun game_shell_session_locked : Int32
  fun game_shell_playtest_post_key(key_code : UInt16, is_down : Int32) : Void
  fun game_shell_playtest_add_simulated_controller : Int32
  fun game_shell_playtest_set_simulated_controller(slot : Int32, values : SimulatedControllerValues*) : Void
  fun game_shell_playtest_remove_controller(slot : Int32) : Void
end
