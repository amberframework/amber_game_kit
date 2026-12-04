module AmberGameKit::Mac
  # How often the room link sends, compiled in from `config/mac_app.json`'s
  # `relay_timing` block; the values match the page's `web/game_config.js`.
  struct RelayTiming
    getter snapshot_every_ms : Int32
    getter input_every_ms : Int32
    getter input_keep_alive_ms : Int32
    getter wait_for_host_ms : Int32
    getter party_copy_every_ms : Int32

    def initialize(*, @snapshot_every_ms : Int32, @input_every_ms : Int32, @input_keep_alive_ms : Int32,
                   @wait_for_host_ms : Int32, @party_copy_every_ms : Int32)
    end
  end
end
