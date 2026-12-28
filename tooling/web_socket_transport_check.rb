#!/usr/bin/ruby
# Which transport Chrome picks for the game page's WebSocket: starts the
# built relay with its TLS listener on loopback, plays two phones in the
# pinned chrome-headless-shell (the host opens a room, a guest joins by the
# invite link, both walk), and reads from each Chrome's net log
# (--log-net-log) every WebSocket it opened and the transport it ran over:
# "h2" (RFC 8441 extended CONNECT on an HTTP/2 connection) or "http/1.1"
# (an Upgrade answered 101).
#
#   /usr/bin/ruby tooling/web_socket_transport_check.rb --game-root sample_game --out DIR [--run NAME]...
#
# Runs (all five unless --run names some):
#   production            page and socket on the TLS listener, production
#                         YAML as shipped (server.http2.enabled false):
#                         http/1.1 expected
#   production_tls_route  production YAML as shipped, page on the plain
#                         listener (as from Caddy, another origin), its
#                         <game>-tls-relay-port meta naming the TLS listener:
#                         http/1.1 expected
#   http2_on              the production run with AMBER_SERVER_HTTP2_ENABLED=true, the
#                         operator's switch: h2 expected
#   extended_connect_off  HTTP/2 on and AMBER_SERVER_HTTP2_EXTENDED_CONNECT=false:
#                         http/1.1 expected
#   tls_route_from_plain_page
#                         HTTP/2 on, page on the plain listener (as from
#                         Caddy, another origin), its <game>-tls-relay-port
#                         meta naming the TLS listener, so the socket takes
#                         the TLS route (relay_link.js relayRoutes) after
#                         relay_link.js's warm-up fetch of the TLS origin's
#                         warm_up route: h2 expected (without the warm-up
#                         Chrome held no HTTP/2 connection to that origin and
#                         opened the socket over http/1.1, measured on
#                         m4-mini-02 on 2026-12-05)
#
# Every completed WebSocket must be on the TLS listener, so a page that fell
# back to its own route fails the run. For a page on the plain listener, the
# relay runs from a copy of its config that allows the page's origin, written
# as deploy.rb writes it (allow_page_origin_on_relay.rb).
#
# The relay is config/tooling.json serve_command, built beforehand
# (crystal-alpha build src/relay.cr), and the page needs build_wasm.rb and
# build_web.rb. It runs in production mode with a throwaway secret key base,
# a certificate from a local authority made in DIR/certificates (trusted by
# these Chromes only, through AMBER_GAME_KIT_CHROME_TRUSTED_SPKI), and the
# per-visitor and per-network caps lifted (every phone is 127.0.0.1).
# chrome-headless-shell is the one toolchain.lock.json pins: it is fetched
# into the kit's toolchain folder and its sha256 checked first, and a
# mismatch stops the run.
#
# Writes DIR/<run>.json per run, DIR/web_socket_transport_check.json with
# every run, the net logs and the relay logs, and exits 1 when a run's
# transports or play differ from what it expects.
require_relative "kit_tooling"
require_relative "allow_page_origin_on_relay"
require_relative "chrome_pipe"
require_relative "dev_server"
require_relative "local_tls_relay"
require_relative "owned_process_group"
require_relative "fetch_wasm_toolchain"
require "fileutils"
require "json"
require "securerandom"
require "socket"

module AmberGameKit
  module Tooling
    # Every WebSocket a Chrome net log shows, in the order Chrome sent each
    # opening request: { "transport" => "h2" | "http/1.1", "authority",
    # "path", "status" } (status nil when no answer came). An HTTP/2 one is
    # an HTTP2_SESSION_SEND_HEADERS with ":protocol: websocket" on a stream,
    # answered by HTTP2_SESSION_RECV_HEADERS on that stream; an HTTP/1.1 one
    # is request headers with "Upgrade: websocket" on a GET line, answered on
    # the same source. A log Chrome did not finish (killed before it closed
    # the events list) is read up to its last whole event.
    class ReadWebSocketTransportsFromNetLog
      H2_REQUEST_EVENT = "HTTP2_SESSION_SEND_HEADERS".freeze
      H2_RESPONSE_EVENT = "HTTP2_SESSION_RECV_HEADERS".freeze

      def initialize(net_log_text)
        @net_log_text = net_log_text
      end

      def perform
        net_log = parse_tolerating_an_unfinished_log
        name_by_event_type = (net_log.dig("constants", "logEventTypes") || {}).invert
        list_of_websockets = []
        h2_websocket_by_stream = {}
        h1_websocket_by_source = {}
        (net_log["events"] || []).each do |event|
          params = event["params"] || {}
          list_of_headers = params["headers"]
          next unless list_of_headers.is_a?(Array)
          event_name = name_by_event_type.fetch(event["type"], event["type"].to_s)
          source_id = event.dig("source", "id")
          if event_name == H2_REQUEST_EVENT && header_value(list_of_headers, ":protocol").to_s.casecmp("websocket").zero?
            websocket = { "transport" => "h2", "authority" => header_value(list_of_headers, ":authority"),
                          "path" => header_value(list_of_headers, ":path"), "status" => nil }
            h2_websocket_by_stream[[source_id, params["stream_id"]]] = websocket
            list_of_websockets << websocket
          elsif event_name == H2_RESPONSE_EVENT && (websocket = h2_websocket_by_stream[[source_id, params["stream_id"]]])
            websocket["status"] ||= header_value(list_of_headers, ":status").to_i
          elsif params["line"].to_s.start_with?("GET ") && header_value(list_of_headers, "upgrade").to_s.casecmp("websocket").zero?
            websocket = { "transport" => "http/1.1", "authority" => header_value(list_of_headers, "host"),
                          "path" => params["line"].split(" ")[1], "status" => nil }
            h1_websocket_by_source[source_id] = websocket
            list_of_websockets << websocket
          elsif (websocket = h1_websocket_by_source[source_id]) && list_of_headers.first.to_s =~ %r{\AHTTP/1\.1 (\d{3})}
            websocket["status"] ||= Regexp.last_match(1).to_i
          end
        end
        list_of_websockets
      end

      private

      # Header lines are "name: value"; names compare without case.
      def header_value(list_of_headers, name)
        line = list_of_headers.find { |header| header.to_s.downcase.start_with?("#{name.downcase}: ") }
        line && line.to_s.split(": ", 2)[1]
      end

      # Cuts an unfinished log after each "}," from the end (the last whole
      # event ends at one of them) until what is left closes as JSON.
      def parse_tolerating_an_unfinished_log
        JSON.parse(@net_log_text)
      rescue JSON::ParserError
        cut = @net_log_text.length
        200.times do
          cut = @net_log_text.rindex("},", cut - 1)
          break unless cut
          begin
            return JSON.parse(@net_log_text[0..cut] + "]}")
          rescue JSON::ParserError
            next
          end
        end
        raise Refusal, "the net log has no whole event"
      end
    end

    # Waits until the relay a check started listens on a port. A relay that
    # ended instead (it refuses settings it cannot serve with) is reported at
    # once, with its exit status and the end of its log.
    class WaitForRelayToListen
      POLL_SECONDS = 0.2
      LOG_LINES_SHOWN = 20

      def initialize(relay:, port:, log_path:, timeout: 20)
        @relay = relay
        @port = port
        @log_path = log_path
        @timeout = timeout
      end

      def perform
        deadline = Time.now + @timeout
        until listening?
          raise Refusal, "the relay ended before it listened on #{@port} (#{@relay.status})#{end_of_log}" unless @relay.running?
          raise Refusal, "the relay did not listen on #{@port} within #{@timeout} s#{end_of_log}" if Time.now > deadline
          sleep POLL_SECONDS
        end
        self
      end

      private

      def listening?
        TCPSocket.new(PlanLocalTlsRelay::LOOPBACK, @port).close
        true
      rescue SystemCallError
        false
      end

      def end_of_log
        list_of_lines = File.exist?(@log_path) ? File.readlines(@log_path, encoding: "UTF-8").last(LOG_LINES_SHOWN) : []
        list_of_lines.empty? ? "; its log #{@log_path} is empty" : "; the end of #{@log_path}:\n#{list_of_lines.join}"
      end
    end

    # One run of the transport check (see the file comment): the relay, two
    # phones, their play, and each phone's WebSockets from its net log.
    class CheckWebSocketTransportInChrome
      # What each run expects of every completed WebSocket, and its relay's
      # extra environment.
      RUN_BY_NAME = {
        "production" => { "page_listener" => "tls", "expected_transport" => "http/1.1", "relay_environment" => {} },
        "production_tls_route" => { "page_listener" => "plain", "expected_transport" => "http/1.1", "relay_environment" => {} },
        "http2_on" => { "page_listener" => "tls", "expected_transport" => "h2",
                        "relay_environment" => { "AMBER_SERVER_HTTP2_ENABLED" => "true" } },
        "extended_connect_off" => { "page_listener" => "tls", "expected_transport" => "http/1.1",
                                    "relay_environment" => { "AMBER_SERVER_HTTP2_ENABLED" => "true", "AMBER_SERVER_HTTP2_EXTENDED_CONNECT" => "false" } },
        "tls_route_from_plain_page" => { "page_listener" => "plain", "expected_transport" => "h2",
                                         "relay_environment" => { "AMBER_SERVER_HTTP2_ENABLED" => "true" } },
      }.freeze

      # Every phone is 127.0.0.1, so the caps a public relay keeps per
      # visitor and per network are lifted for the run. The caps on the relay
      # as a whole stay the game's own: two phones fit in them, and the relay
      # refuses to start with a TLS cap above server.max_connections - 2.
      LIFTED_CAP_ENVIRONMENT = {
        "AMBER_TLS_LISTENER_MAX_CONNECTIONS_PER_VISITOR" => "1000000",
        "AMBER_TLS_LISTENER_NEW_CONNECTIONS_PER_VISITOR_PER_MINUTE" => "1000000",
        "AMBER_GAME_LIMITS_MAX_CONNECTIONS_PER_NETWORK" => "1000000",
        "AMBER_GAME_LIMITS_MAX_NEW_ROOMS_PER_NETWORK_PER_HOUR" => "1000000",
      }.freeze

      # Wraps the page's WebSocket so the check can see what each phone sent
      # and heard: kinds counted, and every distinct walker position seen in
      # a `position` or a `snapshot` (by player), so "both move" is a reading.
      MESSAGE_RECORDER_SCRIPT = <<~JS.freeze
        (() => {
          const Native = window.WebSocket;
          if (!Native || Native.transportCheckRecorded) return;
          const record = window.__transportCheck = { listOfSocketUrls: [], sentByKind: {}, receivedByKind: {},
            feetByPlayerInPositions: {}, feetByPlayerInSnapshots: {} };
          const count = (counts, kind) => { counts[kind] = (counts[kind] || 0) + 1; };
          const note = (feetByPlayer, playerId, feet) => {
            const list = feetByPlayer[playerId] = feetByPlayer[playerId] || [];
            if (!list.includes(feet) && list.length < 50) list.push(feet);
          };
          function Recorded(...listOfArguments) {
            const socket = new Native(...listOfArguments);
            record.listOfSocketUrls.push(String(listOfArguments[0]));
            const nativeSend = socket.send.bind(socket);
            socket.send = (data) => { try { count(record.sentByKind, JSON.parse(data).kind); } catch {} return nativeSend(data); };
            socket.addEventListener("message", (event) => {
              let envelope;
              try { envelope = JSON.parse(event.data); } catch { return; }
              count(record.receivedByKind, envelope.kind);
              try {
                if (envelope.kind === "position") {
                  const feet = JSON.parse(envelope.body || "{}");
                  note(record.feetByPlayerInPositions, envelope.player_id, `${feet.feet_x},${feet.feet_y}`);
                } else if (envelope.kind === "snapshot") {
                  for (const walker of JSON.parse(envelope.body).list_of_walkers || []) {
                    note(record.feetByPlayerInSnapshots, walker.player_id, `${walker.feet_x},${walker.feet_y}`);
                  }
                }
              } catch {}
            });
            return socket;
          }
          Recorded.prototype = Native.prototype;
          Object.assign(Recorded, { CONNECTING: 0, OPEN: 1, CLOSING: 2, CLOSED: 3, transportCheckRecorded: true });
          window.WebSocket = Recorded;
        })();
      JS

      # Adds <meta name="<game>-tls-relay-port" content="<port>"> as the head
      # appears, before the page's modules read it: a production page names
      # its TLS listener so; the sample's own page names none.
      def self.tls_relay_port_meta_script(game, tls_port)
        <<~JS
          (() => {
            const name = #{"#{game}-tls-relay-port".to_json};
            const add = () => {
              if (!document.head) return false;
              if (document.head.querySelector(`meta[name="${name}"]`)) return true;
              const meta = document.createElement("meta");
              meta.name = name;
              meta.content = #{tls_port.to_s.to_json};
              document.head.appendChild(meta);
              return true;
            };
            if (add()) return;
            const observer = new MutationObserver(() => { if (add()) observer.disconnect(); });
            observer.observe(document, { childList: true, subtree: true });
          })();
        JS
      end

      attr_reader :result

      def initialize(run_name:, game_root:, config:, out_dir:, certificates:, certificate_directory:, chrome_binary:, output: $stdout)
        @run_name = run_name
        @run = RUN_BY_NAME.fetch(run_name) { raise Refusal, "unknown run #{run_name}; runs: #{RUN_BY_NAME.keys.join(", ")}" }
        @game_root = game_root
        @config = config
        @out_dir = out_dir
        @certificates = certificates
        @certificate_directory = certificate_directory
        @chrome_binary = chrome_binary
        @output = output
        @list_of_phones = []
      end

      def perform
        tls_port, plain_port = two_free_ports
        plan = PlanLocalTlsRelay.new(certificates: @certificates, certificate_directory: @certificate_directory,
                                     game_url: @config["url"], tls_port: tls_port, plain_port: plain_port)
        page_url = if @run["page_listener"] == "tls"
                     "https://#{PlanLocalTlsRelay::LOOPBACK}:#{tls_port}#{plan.base_path}"
                   else
                     "http://#{PlanLocalTlsRelay::LOOPBACK}:#{plain_port}#{plan.base_path}"
                   end
        ENV["AMBER_GAME_KIT_CHROME_TRUSTED_SPKI"] = plan.chrome_trusted_spki
        relay_game_root = @run["page_listener"] == "plain" ? stage_game_root_allowing(page_url) : @game_root
        relay = start_relay(plan, relay_game_root)
        begin
          [tls_port, plain_port].each { |port| WaitForRelayToListen.new(relay: relay, port: port, log_path: relay_log_path).perform }
          play = play_two_phones(page_url, tls_port)
        ensure
          @list_of_phones.each(&:close)
          stop_relay(relay)
          FileUtils.rm_rf(staged_game_root)
        end
        @result = judge(page_url, tls_port, play)
        File.write(File.join(@out_dir, "#{@run_name}.json"), JSON.pretty_generate(@result) + "\n")
        self
      end

      private

      def two_free_ports
        list_of_servers = Array.new(2) { TCPServer.new(PlanLocalTlsRelay::LOOPBACK, 0) }
        list_of_ports = list_of_servers.map { |server| server.addr[1] }
        list_of_servers.each(&:close)
        list_of_ports
      end

      def staged_game_root
        File.join(@out_dir, "game_root-#{@run_name}")
      end

      # The game's root as links, with a real copy of relay/config, so the
      # relay reads a production.yml that allows page_url's origin and the
      # game's own file stays as committed.
      def stage_game_root_allowing(page_url)
        FileUtils.rm_rf(staged_game_root)
        staged_relay = File.join(staged_game_root, "relay")
        FileUtils.mkdir_p(staged_relay)
        link_children(@game_root, staged_game_root, except: "relay")
        link_children(File.join(@game_root, "relay"), staged_relay, except: "config")
        FileUtils.cp_r(File.join(@game_root, "relay", "config"), staged_relay)
        AllowPageOriginOnRelay.new(environment_file: File.join(staged_relay, "config", "environments", "production.yml"), page_url: page_url).perform
        staged_game_root
      end

      def link_children(source, target, except:)
        (Dir.children(source) - [except]).each { |name| File.symlink(File.join(source, name), File.join(target, name)) }
      end

      def start_relay(plan, relay_game_root)
        # Direct links off: two phones on one Mac would move their positions
        # to a data channel, and the check reads play off the relay socket.
        environment = plan.relay_environment.merge(LIFTED_CAP_ENVIRONMENT).merge(@run["relay_environment"]).merge(
          "AMBER_ENV" => "production", "AMBER_SERVER_SECRET_KEY_BASE" => "transport-check-#{SecureRandom.hex(16)}",
          "AMBER_LOGGING_SEVERITY" => "warn", "AMBER_WEBRTC_ENABLED" => "false"
        )
        @output.puts("[#{@run_name}] relay on TLS #{plan.tls_port}, plain #{plan.plain_port}")
        OwnedProcessGroup.start(@config.fetch("serve_command"), environment: environment, grace_seconds: 5, chdir: relay_game_root,
                                                                 out: [relay_log_path, "w"], err: [:child, :out])
      end

      # TERM to the relay group, KILL after 5 s.
      def stop_relay(relay)
        relay.stop
      end

      def relay_log_path
        File.join(@out_dir, "relay-#{@run_name}.log")
      end

      def open_phone(label, tls_port)
        list_of_init_scripts = [MESSAGE_RECORDER_SCRIPT]
        if @run["page_listener"] == "plain"
          list_of_init_scripts << CheckWebSocketTransportInChrome.tls_relay_port_meta_script(@config.fetch("game"), tls_port)
        end
        net_log = File.join(@out_dir, "netlog-#{@run_name}-#{label}.json")
        phone = ChromePipe.new(label: label, init_scripts: list_of_init_scripts, binary: @chrome_binary,
                               list_of_extra_launch_flags: ["--log-net-log=#{net_log}"])
        @list_of_phones << phone
        [phone, net_log]
      end

      # Host opens a room, guest joins by the invite link, both walk; answers
      # what each page recorded and where its net log is.
      def play_two_phones(page_url, tls_port)
        host, host_net_log = open_phone("host", tls_port)
        host.navigate(page_url)
        host.wait_for("sampleGame.isReady && sampleGame.isLinkOpen && sampleGame.role === 'host' && sampleGame.code.length === 4", timeout: 30)
        code = host.eval("sampleGame.code")
        invite_link = host.eval("new URL('?join=' + #{code.to_json}, document.baseURI).href")
        guest, guest_net_log = open_phone("guest", tls_port)
        guest.navigate(invite_link)
        is_guest_joined = begin
          guest.wait_for("sampleGame.isReady && sampleGame.isLinkOpen && sampleGame.role === 'guest' && sampleGame.code === #{code.to_json}", timeout: 20)
        rescue RuntimeError
          false
        end
        host_player_id = host.eval("sampleGame.playerId")
        guest_player_id = guest.eval("sampleGame.playerId")
        walk_both(host, guest) if is_guest_joined
        sleep 1
        { "code" => code, "invite_link" => invite_link, "is_guest_joined" => is_guest_joined,
          "phones" => {
            "host" => { "player_id" => host_player_id, "record" => host.eval("window.__transportCheck"), "net_log" => host_net_log },
            "guest" => { "player_id" => guest_player_id, "record" => guest.eval("window.__transportCheck"), "net_log" => guest_net_log },
          } }
      end

      def walk_both(host, guest)
        [%w[ArrowRight ArrowRight], %w[ArrowDown ArrowDown], %w[ArrowLeft ArrowLeft], %w[ArrowUp ArrowUp]].each do |code, key_name|
          guest.hold_key(code, key_name, 0.4)
          host.hold_key(code, key_name, 0.4)
        end
      end

      def judge(page_url, tls_port, play)
        host = play["phones"]["host"]
        guest = play["phones"]["guest"]
        # The host hears the guest's positions; the guest hears the host's
        # walker in the host's snapshots. Two or more distinct spots each way
        # means both moved and each saw the other move.
        guest_spots_heard_by_host = (host["record"]["feetByPlayerInPositions"] || {})[guest["player_id"]] || []
        host_spots_heard_by_guest = (guest["record"]["feetByPlayerInSnapshots"] || {})[host["player_id"]] || []
        phones = play["phones"].map do |label, phone|
          list_of_websockets = ReadWebSocketTransportsFromNetLog.new(File.read(phone["net_log"])).perform
          [label, { "player_id" => phone["player_id"], "list_of_websockets" => list_of_websockets,
                    "list_of_socket_urls" => phone["record"]["listOfSocketUrls"],
                    "sent_by_kind" => phone["record"]["sentByKind"], "received_by_kind" => phone["record"]["receivedByKind"],
                    "net_log" => File.basename(phone["net_log"]) }]
        end.to_h
        list_of_opened = phones.values.flat_map { |phone| phone["list_of_websockets"].select { |websocket| websocket["status"].to_i.between?(101, 299) } }
        expected = @run["expected_transport"]
        transport_by_phone = phones.map { |label, phone| [label, phone["list_of_websockets"].map { |websocket| websocket["transport"] }.uniq] }.to_h
        is_transport_as_expected = !list_of_opened.empty? && list_of_opened.all? { |websocket| websocket["transport"] == expected }
        list_of_authorities = list_of_opened.map { |websocket| websocket["authority"] }.uniq
        is_on_tls_listener = list_of_authorities == ["#{PlanLocalTlsRelay::LOOPBACK}:#{tls_port}"]
        is_play_ok = play["is_guest_joined"] && guest_spots_heard_by_host.size >= 2 && host_spots_heard_by_guest.size >= 2
        { "run" => @run_name, "page_url" => page_url, "tls_port" => tls_port, "expected_transport" => expected,
          "is_on_tls_listener" => is_on_tls_listener,
          "transport_by_phone" => transport_by_phone, "room_code" => play["code"], "invite_link" => play["invite_link"],
          "is_guest_joined" => play["is_guest_joined"],
          "guest_positions_heard_by_host" => guest_spots_heard_by_host.size,
          "host_positions_heard_by_guest" => host_spots_heard_by_guest.size,
          "phones" => phones, "chrome" => File.basename(@chrome_binary),
          "passed" => is_transport_as_expected && is_on_tls_listener && is_play_ok }
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    out_option = AmberGameKit::Tooling.take_option(arguments, "--out") or raise AmberGameKit::Tooling::Refusal, "--out DIR is required"
    out_dir = File.expand_path(out_option)
    list_of_run_names = []
    while (run_name = AmberGameKit::Tooling.take_option(arguments, "--run"))
      list_of_run_names << run_name
    end
    list_of_run_names = AmberGameKit::Tooling::CheckWebSocketTransportInChrome::RUN_BY_NAME.keys if list_of_run_names.empty?
    raise AmberGameKit::Tooling::Refusal, "unknown arguments: #{arguments.join(" ")}" unless arguments.empty?
    config = AmberGameKit::Tooling.game_tooling_config(game_root)
    lock = AmberGameKit::Tooling.toolchain_lock
    AmberGameKit::Tooling::FetchPinnedToolchain.new(lock: lock, toolchain_dir: AmberGameKit::Tooling.default_toolchain_dir(lock),
                                                    is_with_chrome_headless_shell: true).perform
    chrome_binary = ChromePipe.chrome_headless_shell_binary(lock: lock)
    FileUtils.mkdir_p(out_dir)
    certificate_directory = File.join(out_dir, "certificates")
    certificates = AmberGameKit::Tooling::PrepareDevCertificates.new(directory: certificate_directory, list_of_addresses: ["127.0.0.1"]).perform
    list_of_results = list_of_run_names.map do |name|
      AmberGameKit::Tooling::CheckWebSocketTransportInChrome.new(
        run_name: name, game_root: game_root, config: config, out_dir: out_dir, certificates: certificates,
        certificate_directory: certificate_directory, chrome_binary: chrome_binary
      ).perform.result
    end
    FileUtils.rm_rf(certificate_directory)
    File.write(File.join(out_dir, "web_socket_transport_check.json"), JSON.pretty_generate(list_of_results) + "\n")
    list_of_results.each do |result|
      transports = result["transport_by_phone"].map { |label, list| "#{label}=#{list.join("+")}" }.join(" ")
      puts "#{result["run"]}: #{transports} on_tls_listener=#{result["is_on_tls_listener"]} guest_joined=#{result["is_guest_joined"]} " \
           "guest_spots_heard_by_host=#{result["guest_positions_heard_by_host"]} host_spots_heard_by_guest=#{result["host_positions_heard_by_guest"]} " \
           "expected=#{result["expected_transport"]} #{result["passed"] ? "PASS" : "FAIL"}"
    end
    exit(list_of_results.all? { |result| result["passed"] } ? 0 : 1)
  end
end
