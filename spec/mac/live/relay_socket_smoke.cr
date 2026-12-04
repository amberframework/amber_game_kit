# A live check of ShellRelaySocket through the shim, with no window: the same
# steps as mac/native/spec/relay_socket_smoke.c, from Crystal, so the
# LibGameShell structs are proven against the C ones. Read-only toward the
# relay: one join for a room that does not exist, answered `no_room`.
#   (cd mac/native && for f in game_shell.m game_shell_relay.m game_shell_relay_table.c; do
#      clang -fobjc-arc -O2 -c $f -o ../../build/${f%.*}.o; done)
#   crystal-alpha build spec/mac/live/relay_socket_smoke.cr -o build/relay_socket_smoke_cr \
#     --link-flags "$PWD/build/game_shell.o $PWD/build/game_shell_relay.o $PWD/build/game_shell_relay_table.o"
#   build/relay_socket_smoke_cr wss://agentc.consulting/rally/ws
require "../../../src/amber_game_kit/mac"

module RelaySocketSmoke
  def self.wait_until(timeout : Time::Span, &) : Bool
    deadline = Time.instant + timeout
    while Time.instant < deadline
      return true if yield
      sleep 10.milliseconds
    end
    false
  end

  def self.fail(message : String) : NoReturn
    STDERR.puts "FAIL #{message}"
    exit 1
  end
end

url = ARGV.first? || "wss://agentc.consulting/rally/ws"
opener = AmberGameKit::Mac::ShellRelaySocketOpener.new
STDOUT.puts "tls_minimum_version 0x#{opener.counters.tls_minimum_version.to_s(16)}"
socket = opener.open(url) || RelaySocketSmoke.fail("open refused")
RelaySocketSmoke.fail("not open: #{socket.status}") unless RelaySocketSmoke.wait_until(10.seconds) { socket.open? }
code = String.build { |text| 4.times { text << "BCDFGHJKLMNPQRSTVWXZ"[Random::Secure.rand(20)] } }
player_identifier = AmberGameKit::Mac::MakePlayerIdentifier.new.perform
join = AmberGameKit::Relay::Envelope.new("join", code, player_identifier).to_json
RelaySocketSmoke.fail("send refused") unless socket.send_text(join)
STDOUT.puts "sent #{join}"
list_of_texts = [] of String
has_no_room = RelaySocketSmoke.wait_until(10.seconds) do
  list_of_texts.concat(socket.list_of_received_texts)
  list_of_texts.any?(&.includes?(%("kind":"no_room")))
end
list_of_texts.each { |text| STDOUT.puts "received #{text}" }
RelaySocketSmoke.fail("no `no_room` within 10 s") unless has_no_room
socket.close(1000)
RelaySocketSmoke.fail("not closed: #{socket.status}") unless RelaySocketSmoke.wait_until(5.seconds) { socket.closed? }
sleep 200.milliseconds
status = socket.status
STDOUT.puts "closed: #{status}"
RelaySocketSmoke.fail("TLS version is not 1.3") unless status.negotiated_tls_version == LibGameShell::TLS_PROTOCOL_VERSION_TLS13
STDOUT.puts "PASS"
