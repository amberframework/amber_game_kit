# Specs for the load generator: they require the generator itself (not the
# relay_load command in relay_load_main.cr), so no run starts.
#
#   crystal-alpha spec lib/amber_game_kit/tooling/relay_load/spec
require "spec"
require "socket"
require "../relay_load"

# Builders shared by the relay_load specs.
module RelayLoadSpec
  # A loopback WebSocket URL nothing listens on: every connection is refused
  # at once, so a game's `perform` takes its refused-game path.
  def self.refusing_relay_url : String
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    server.close
    "ws://127.0.0.1:#{port}/my_game/ws"
  end

  def self.settings_against_a_refusing_relay(worker_count : Int32 = 1) : RelayLoad::RunSettings
    settings = RelayLoad::RunSettings.new
    settings.relay_url = refusing_relay_url
    settings.worker_count = worker_count
    settings
  end

  # Keeps *context*'s one thread busy for *duration* without yielding, as the
  # TLS handshake burst did: fibers spawned meanwhile start only after it.
  def self.occupy(context : Fiber::ExecutionContext::Concurrent, duration : Time::Span) : Nil
    context.spawn do
      deadline = Time.instant + duration
      while Time.instant < deadline
      end
    end
  end

  # Waits until *list_of_games* have performed *count* times in all, or
  # *timeout* passes, then a little longer so a doubled start shows too.
  def self.wait_for_performs(list_of_games : Array(RelayLoad::SimulateOneGame), count : Int32, timeout : Time::Span = 5.seconds) : Nil
    deadline = Time.instant + timeout
    until list_of_games.sum(&.perform_count) >= count || Time.instant > deadline
      sleep 10.milliseconds
    end
    sleep 100.milliseconds
  end
end
