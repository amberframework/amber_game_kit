# A live check of ShellRelaySocket through the shim, with no window: the same
# steps as mac/native/spec/relay_socket_smoke.c, from Crystal, so the
# LibGameShell structs are proven against the C ones. Read-only toward the
# relay: one join for a room that does not exist, answered `no_room`.
#   (cd mac/native && for f in game_shell.m game_shell_relay.m game_shell_relay_table.c; do
#      clang -fobjc-arc -O2 -c $f -o ../../build/${f%.*}.o; done)
#   crystal-alpha build spec/mac/live/relay_socket_smoke.cr -Dwithout_mt -o build/relay_socket_smoke_cr \
#     --link-flags "$PWD/build/game_shell.o $PWD/build/game_shell_relay.o $PWD/build/game_shell_relay_table.o"
#   build/relay_socket_smoke_cr wss://HOST/PATH/ws   (a relay you may send one wrong code to)
#   build/relay_socket_smoke_cr wss://127.0.0.1:8443/GAME/ws --playtest --relay-trust-anchor AUTHORITY.crt
#                                                    (a relay from tooling/local_tls_relay.rb)
#   build/relay_socket_smoke_cr wss://127.0.0.1:8443/GAME/ws --expect-refused
#                                                    (the same relay without the anchor: the handshake must fail)
#   build/relay_socket_smoke_cr --offline            (CI: URL refusal, TLS floor, and the relay, room,
#                                                     QR, join-code, token and route code linked and run)
#
# --offline runs the relay link, the room link (a host seating a guest and
# pacing its party copies), the QR encoder and packer, join-code reading,
# token reading and writing and the route builder over fake sockets, so a
# library any of them pulls in (PCRE2 through a Regex, say) shows in this
# binary's `otool -L` and CI's system-only check catches it.
require "../../../src/amber_game_kit/mac"
require "../relay/support/relay_link_builders"
require "../relay/support/fake_room_game"
require "file_utils"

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

  def self.check(is_true : Bool, message : String) : Nil
    fail(message) unless is_true
  end

  # The kit's relay, room, invite and token code, run once over fake sockets.
  def self.run_offline : Nil
    settings = AmberGameKit::Mac::RelaySettings.from_public_url(public_url: "https://example.test/game/", tls_port: 8443,
      game_identifier: "smoke_game", max_message_bytes: 61_440)
    list_of_routes = AmberGameKit::Mac::ListRelayRoutes.new(settings).perform
    check(list_of_routes.map(&.url) == ["wss://example.test:8443/game/ws", "wss://example.test/game/ws"], "routes #{list_of_routes}")

    game = FakeRoomGame.new
    opener = AmberGameKit::Mac::FakeRelaySocketOpener.new
    room_link = room_link_with(game, opener)
    room_link.host_room(0.0)
    opener.latest_socket.open_now
    room_link.advance(0.0)
    socket = opener.latest_socket
    socket.receive(relay_text("welcome", code: "BCDF", role: "host", world_identifier: game.world_identifier,
      list_of_player_ids: [room_link.player_identifier]))
    socket.receive("ping")
    socket.receive(relay_text("peer_joined", player_id: "phone-1"))
    socket.receive(relay_text("peer_joined", player_id: "phone-2"))
    socket.receive(relay_text("action", player_id: "phone-1", body: %({"act":"move"})))
    room_link.advance(16.0)
    room_link.advance(31_000.0)
    check(room_link.send_final_party_copy(31_016.0), "no final party copy")
    list_of_kinds = socket.list_of_sent_envelopes.map(&.kind)
    check(list_of_kinds.count("party_copy") == 3, "party copies #{list_of_kinds}")
    check(game.list_of_applied_actions == ["phone-1:move"], "actions #{game.list_of_applied_actions}")
    check(room_link.relay_link.counters.server_pings_received == 1, "server pings #{room_link.relay_link.counters}")

    join_url = AmberGameKit::Invite::BuildJoinUrl.new(settings.public_url, room_link.code).perform
    check(AmberGameKit::Invite::ReadJoinCode.new(join_url).perform == "BCDF", "join code from #{join_url}")
    list_of_rows = AmberGameKit::Invite::MakeQrModules.new(join_url).perform
    modules = AmberGameKit::Mac::PackQrModules.new(list_of_rows).perform
    check(modules.size == list_of_rows.size * list_of_rows.size, "QR modules #{modules.size}")

    folder = Path.new(Dir.tempdir, "relay-smoke-#{Random::Secure.hex(6)}")
    tokens_path = folder / "relay_tokens.json"
    AmberGameKit::Mac::WriteRelayTokens.new(tokens_path, room_link.relay_tokens).perform
    read_back = AmberGameKit::Mac::ReadRelayTokens.new(tokens_path, Time.utc.to_unix_ms).perform
    check(read_back.hosted_room.try(&.code) == "BCDF", "tokens read back #{read_back.to_json}")
    FileUtils.rm_rf(folder)

    guest_game = FakeRoomGame.new
    guest_opener = AmberGameKit::Mac::FakeRelaySocketOpener.new
    guest_link = room_link_with(guest_game, guest_opener)
    guest_link.join_room("BCDF", 0.0)
    guest_opener.latest_socket.open_now
    guest_link.advance(0.0)
    guest_opener.latest_socket.receive(relay_text("welcome", code: "BCDF", role: "guest", world_identifier: "w-phone",
      body: world_body("phone-1"), list_of_player_ids: ["phone-1"], host_player_id: "phone-1"))
    guest_link.advance(16.0)
    check(guest_link.snapshots_received == 1 && guest_link.role.guest?, "guest welcome")
    STDOUT.puts "relay link, room link, party copy pacer, QR, join code, tokens and routes: ran"
  end
end

list_of_arguments = ARGV.dup
url = list_of_arguments.first? || begin
  STDERR.puts "usage: relay_socket_smoke_cr wss://HOST/PATH/ws [--playtest --relay-trust-anchor PATH] [--expect-refused]   (or --offline)"
  exit 2
end
room_arguments = AmberGameKit::Mac::ReadRoomLaunchArguments.new(list_of_arguments).perform
if refused_anchor = room_arguments.refused_relay_trust_anchor
  RelaySocketSmoke.fail("--relay-trust-anchor #{refused_anchor} needs --playtest")
end
opener = AmberGameKit::Mac::ShellRelaySocketOpener.new(room_arguments.relay_trust_anchor_path)
counters = opener.counters
tls_minimum_version = counters.tls_minimum_version
STDOUT.puts "tls_minimum_version 0x#{tls_minimum_version.to_s(16)}, trusting a playtest anchor: #{counters.is_trusting_anchor == 1}"
RelaySocketSmoke.fail("a ws:// URL opened") if opener.open("ws://example.test/game/ws")
RelaySocketSmoke.fail("the TLS floor is not 1.3") unless tls_minimum_version == LibGameShell::TLS_PROTOCOL_VERSION_TLS13
if url == "--offline"
  RelaySocketSmoke.run_offline
  STDOUT.puts "PASS (offline)"
  exit 0
end
socket = opener.open(url) || RelaySocketSmoke.fail("open refused")
if list_of_arguments.includes?("--expect-refused")
  RelaySocketSmoke.fail("no answer within 10 s: #{socket.status}") unless RelaySocketSmoke.wait_until(10.seconds) { socket.closed? }
  status = socket.status
  STDOUT.puts "closed without opening: #{status}, server_trust_refusals #{opener.counters.server_trust_refusals}"
  RelaySocketSmoke.fail("the socket opened") if status.has_opened?
  STDOUT.puts "PASS (refused)"
  exit 0
end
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
RelaySocketSmoke.fail("sends still in flight after 2 s") unless opener.wait_for_sends(2000)
socket.close(1000)
RelaySocketSmoke.fail("not closed: #{socket.status}") unless RelaySocketSmoke.wait_until(5.seconds) { socket.closed? }
sleep 200.milliseconds
status = socket.status
STDOUT.puts "closed: #{status}"
RelaySocketSmoke.fail("TLS version is not 1.3") unless status.negotiated_tls_version == LibGameShell::TLS_PROTOCOL_VERSION_TLS13
STDOUT.puts "PASS"
