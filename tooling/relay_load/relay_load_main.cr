# The relay_load command: reads the options, ramps games until the relay
# strains, and exits 3 when a step failed the generator self-check (see
# `RelayLoad::CheckThatEveryGameRanOnce`). The generator itself is in
# relay_load.cr, which specs require without starting a run.
#
#   crystal-alpha build --release -Dpreview_mt -Dexecution_context lib/amber_game_kit/tooling/relay_load/relay_load_main.cr -o build/relay_load
#   build/relay_load --url ws://127.0.0.1:4232/sample_game/ws --relay-pid 1234 --form keyed
require "option_parser"
require "./relay_load"

settings = RelayLoad::RunSettings.new
has_given_turn = false
list_of_given_rates = [] of String
OptionParser.parse do |parser|
  parser.banner = "Usage: relay_load [options]"
  parser.on("-h", "--help", "print these options") do
    STDOUT.puts parser
    exit
  end
  parser.on("--url URL", "relay WebSocket URL (ws:// or wss://)") { |value| settings.relay_url = value }
  parser.on("--relay-pid PID", "relay process to measure") { |value| settings.relay_pid = value.to_i64 }
  parser.on("--caddy-pid PID", "Caddy process to measure") { |value| settings.caddy_pid = value.to_i64 }
  parser.on("--ca-file PATH", "CA certificates that vouch for a wss:// relay") { |value| settings.ca_file = value }
  parser.on("--tcp-nodelay SETTING", "on or off (default on, as browsers): TCP_NODELAY on the generator's own sockets") do |value|
    abort "--tcp-nodelay takes on or off" unless %w[on off].includes?(value)
    settings.tcp_nodelay = value == "on"
  end
  parser.on("--transport TRANSPORT", "h1 (the default: an HTTP/1.1 Upgrade per phone) or h2 (an extended CONNECT stream of an HTTP/2 connection per phone, over TLS 1.3 with ALPN h2; falls back to h1 as a browser does)") do |value|
    transport = RelayLoad::Transport.from_label?(value)
    abort "--transport takes h1 or h2" unless transport
    settings.transport = transport
  end
  parser.on("--phones-per-connection N", "with --transport h2, phones whose streams share one HTTP/2 connection (default 1, as browser tabs)") do |value|
    count = value.to_i?
    abort "--phones-per-connection takes a whole number of at least 1" unless count && count >= 1
    settings.phones_per_connection = count
  end
  parser.on("--place NAME", "the place name simulated phones walk in (default start)") { |value| settings.place_name = value }
  parser.on("--form FORM", "keyed (a JSON object, the default) or compact (a JSON array) position bodies") do |value|
    abort "--form takes #{RelayLoad::LIST_OF_POSITION_FORMS.join(" or ")}" unless RelayLoad::LIST_OF_POSITION_FORMS.includes?(value)
    settings.position_form = value
  end
  parser.on("--positions-per-second N", "each phone's position rate while walking") { |value| settings.positions_per_second = value.to_f }
  parser.on("--snapshots-per-second N", "each host's world rate while any screen is relay-fed (default #{RelayLoad::DEFAULT_SNAPSHOTS_PER_SECOND}, measured active play)") do |value|
    settings.snapshots_per_second = value.to_f
    list_of_given_rates << "relay-fed #{value}"
  end
  parser.on("--snapshots-per-second-all-channel N", "each host's world rate while every screen is on a channel (default #{RelayLoad::DEFAULT_SNAPSHOTS_PER_SECOND_ALL_CHANNEL}, measured active play)") do |value|
    settings.snapshots_per_second_all_channel = value.to_f
    list_of_given_rates << "all-channel #{value}"
  end
  parser.on("--snapshot-rates-source TEXT", "where the snapshot rates came from, for the report") { |value| settings.snapshot_rates_source = value }
  parser.on("--step-seconds N", "how long each step is measured") { |value| settings.step_seconds = value.to_i }
  parser.on("--allowance-ms N", "designed position delay (the relay tick)") { |value| settings.position_allowance_ms = value.to_f }
  parser.on("--strain-p99-ms N", "stop at a step whose 99th-percentile delivery (positions and worlds) passes N ms") do |value|
    settings.delivery_p99_limit_ms = value.to_f
  end
  parser.on("--strain-on-loss", "stop at a step in which any relayed position or world went missing or stayed undelivered, a phone left for good, or nothing was delivered") do
    settings.strains_on_message_loss = true
  end
  parser.on("--latency-limit-ms N", "the p95 position and world limit (default 100)") { |value| settings.latency_limit_ms = value.to_f }
  parser.on("--drain-seconds N", "after each step, how long the relay has to pass on the last messages before missing ones count as undelivered (default 1)") { |value| settings.drain_seconds = value.to_f }
  parser.on("--warmup-seconds N", "the pause after a step's games open, before it is measured (default 5)") { |value| settings.warmup_seconds = value.to_i }
  parser.on("--world-bytes N", "the padding in each world snapshot (default 2500)") { |value| settings.world_bytes = value.to_i }
  parser.on("--steps LIST", "comma-separated game counts") { |value| settings.list_of_game_steps = value.split(',').map(&.to_i) }
  parser.on("--workers N", "generator threads") do |value|
    settings.worker_count = value.to_i
    settings.generator_cpu_limit_percent = settings.worker_count * 90.0
  end
  parser.on("--report PATH", "append JSON lines here") { |value| settings.report_path = value }
  parser.on("--p2p MODE", "off, direct or turn: whether screens open direct links") do |value|
    mode = RelayLoad::P2pMode.parse?(value)
    abort "--p2p takes off, direct or turn" unless mode
    settings.p2p_mode = mode
  end
  parser.on("--turn SETTING", "on or off (default off, as production): STUN/TURN servers, srflx candidates and the TURN retry") do |value|
    abort "--turn takes on or off" unless %w[on off].includes?(value)
    settings.has_turn_servers = value == "on"
    has_given_turn = true
  end
  parser.on("--relay-only-share F", "share of p2p GAMES in which no link opens (0 to 1)") { |value| settings.relay_only_share = value.to_f }
  parser.on("--relay-only-screen-share F", "share of p2p GUESTS whose link never opens (0 to 1)") { |value| settings.relay_only_screen_share = value.to_f }
  parser.on("--game-offset N", "added to every game number (one range per generator process)") { |value| settings.game_offset = value.to_i }
  parser.on("--generator-cpu-limit N", "stop when the generator uses this much CPU (percent of one core)") { |value| settings.generator_cpu_limit_percent = value.to_f }
end
if settings.transport.http2? && URI.parse(settings.relay_url).scheme != "wss"
  abort "--transport h2 needs a wss:// --url (HTTP/2 is negotiated in TLS ALPN)"
end
settings.positions_per_second = 6.0 if settings.compact? && settings.positions_per_second == 12.5
if settings.p2p_mode.turn?
  abort "--p2p turn needs a TURN server; drop --turn off" if has_given_turn && !settings.has_turn_servers?
  settings.has_turn_servers = true
end
if list_of_given_rates.size == 2 && settings.snapshot_rates_source == RelayLoad::DEFAULT_SNAPSHOT_RATES_SOURCE
  settings.snapshot_rates_source = "given: #{list_of_given_rates.join(", ")}"
end
ramp = RelayLoad::RampGamesUntilTheRelayStrains.new(settings)
ramp.perform
# A failed self-check means the report does not measure what it claims.
exit 3 if ramp.did_fail_self_check?
