#!/usr/bin/ruby
# Ramps simulated games against the relay in up to three layouts until the
# relay (plus Caddy where there is one) strains:
#
#   direct  the relay alone on plain HTTP, generator on ws://
#   caddy   the relay behind Caddy terminating TLS 1.3 (internal CA)
#   beryl   the relay serving TLS 1.3 itself on Beryl (server.ssl), with a
#           self-signed certificate made for this run in OUT_DIR
#
# Results go to <out_dir>/<label>-<mode>.jsonl. In both TLS modes the generator
# checks the certificate against the run's CA file (--ca-file).
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/relay_load/run_capacity.rb [--modes direct,caddy,beryl] [--generators N] [--beryl-relay PATH] RELAY_BINARY RELAY_DIR CADDY_BINARY GENERATOR OUT_DIR LABEL WS_PATH [generator args...]
#
# The relay runs with production settings except the caps that would turn the
# ramp's games away before the relay strains, so the ramp measures the relay,
# not the caps: every generator socket comes from one loopback address, so the
# per-network caps (connections, rooms opened an hour) are lifted, and so are
# the game cap, the rooms held in memory and the game_cost budget (its game
# counts are lists, which an AMBER_* variable cannot set). The relay's
# server.max_connections becomes 0 (no limit, as the relay ran before it had
# one), so sockets past production's cap are measured, not left waiting in the
# listen backlog. server.keep_alive_timeout_under_pressure_seconds becomes 0
# with it: the pressure it answers is 90% of that cap, and Amber refuses to
# boot with it above 0 and no cap ("needs server.max_connections above 0").
# The runner writes them into <out_dir>/relay_home-<label>/config/environments/production.yml
# beside links to everything else in RELAY_DIR, and starts the relay there.
# Every process it starts is stopped by its own pid when the run ends.
#
# Each loopback connection takes an ephemeral port (macOS: 49152-65535, about
# 16,000 per local address). Behind Caddy every game holds eight (four sockets
# to Caddy, four from Caddy to the relay), so in caddy mode the relay listens on
# ::1 and Caddy dials it there; the two legs then draw on separate port pools
# and the ramp reaches about 4,000 games instead of 2,000. Between modes the
# runner waits out TIME_WAIT (CADDY_MODE_PAUSE) so one mode's closed sockets do
# not hold the next one's ports.
#
# CADDY_SHA256, when set, must match the Caddy binary or the run stops.
#
# --generators N splits every step's games across N generator processes
# against the one relay (one process stops scaling near 10,000 sockets). Each
# writes <label>-<mode>.g<i>.jsonl; the runner merges them into
# <label>-<mode>.jsonl: traffic counts and games summed, latency p50/p95 the
# maximum over the processes (each process only holds its own samples), relay
# and Caddy CPU and memory from process 0 only (every process reads the same
# relay), generator CPU summed. The steps must be the generator's --steps;
# each process gets its share of every step and its own --game-offset.
#
# --beryl-relay PATH runs beryl mode on a second relay build, one with
# `require "amber/tls"` (main's relay leaves TLS out), so direct and caddy
# measure the production binary. Without it every mode runs RELAY_BINARY.
#
# Generator self-check: each step line carries games_performed_distinct and
# game_performs (summed across processes). A process whose step did not start
# every requested game exactly once writes a generator_self_check_failed
# verdict and exits 3; the runner keeps that verdict (its reason prefixed
# with the process, g0, g1, ..., since each process checks only its share)
# and exits 3 at the end. The merge is in generator_reports.rb; both are
# tested by lib/amber_game_kit/tooling/relay_load/test/run_capacity_test.rb.
#
# GENERATOR is the relay_load build:
#   crystal-alpha build --release -Dpreview_mt -Dexecution_context lib/amber_game_kit/tooling/relay_load/relay_load_main.cr -o build/relay_load
require "date"
require "fileutils"
require "json"
require "yaml"
require_relative "generator_reports"
require_relative "../p256_private_key_file"

list_of_modes = %w[direct caddy beryl]
generator_count = 1
beryl_relay_binary = nil
loop do
  case ARGV.first
  when "--beryl-relay"
    ARGV.shift
    beryl_relay_path = ARGV.shift.to_s
    abort "--beryl-relay takes the path of a relay build" if beryl_relay_path.empty? || beryl_relay_path.start_with?("--")
    beryl_relay_binary = File.expand_path(beryl_relay_path)
    abort "--beryl-relay #{beryl_relay_binary} is not an executable file" unless File.file?(beryl_relay_binary) && File.executable?(beryl_relay_binary)
  when "--modes"
    ARGV.shift
    list_of_modes = ARGV.shift.to_s.split(",")
  when "--generators"
    ARGV.shift
    generator_count = Integer(ARGV.shift.to_s)
  else
    break
  end
end
abort "--generators takes a count of 1 or more" unless generator_count >= 1
unknown = list_of_modes - %w[direct caddy beryl]
abort "unknown mode #{unknown.join(", ")}" unless unknown.empty?
relay_binary, relay_dir, caddy_binary, generator, out_dir, label, ws_path, *generator_args = ARGV
abort "usage: run_capacity.rb [--modes direct,caddy,beryl] [--generators N] [--beryl-relay PATH] RELAY_BINARY RELAY_DIR CADDY_BINARY GENERATOR OUT_DIR LABEL WS_PATH [args]" unless ws_path
relay_binary, relay_dir, generator, out_dir = [relay_binary, relay_dir, generator, out_dir].map { |path| File.expand_path(path) }
FileUtils.mkdir_p(out_dir)
RELAY_PORT = 43190
CADDY_PORT = 8443
BERYL_PORT = 8444
health_path = ws_path.sub(%r{/ws\z}, "/health")

# Each game holds four sockets on both ends; the default 256 open files runs
# out at about 50 games.
[65_536, 32_768, 16_384, 10_240].each do |limit|
  begin
    Process.setrlimit(:NOFILE, limit, [limit, Process.getrlimit(:NOFILE)[1]].max)
    break
  rescue Errno::EINVAL, Errno::EPERM
    next
  end
end
puts "open file limit #{Process.getrlimit(:NOFILE).inspect}"

def wait_for(url, ca_file = nil)
  60.times do
    return true if system("curl", "-sf", *(ca_file ? ["--cacert", ca_file] : []), "-o", "/dev/null", url)
    sleep 0.25
  end
  abort "no answer from #{url}"
end

# The caps lifted for a capacity run (see the top of this file).
LIFTED_CAP = 1_000_000
# A game's production.yml may hold timestamps and dates (Quest's
# save_handback.handback_window_ends_at); they load as Time and Date and are
# written back as YAML timestamps, which Amber reads as the same instant.
# Every other Ruby class is still refused.
LIST_OF_PERMITTED_YAML_CLASSES = [Time, Date].freeze
LIST_OF_LIFTED_GAME_LIMITS = %w[max_active_games max_rooms_in_memory max_connections_per_network
                                max_new_rooms_per_network_per_hour].freeze

# A directory the relay runs in: RELAY_DIR's entries linked, except
# config/environments/production.yml, written with the caps lifted.
def prepare_relay_home(relay_dir, out_dir, label)
  relay_home = File.join(out_dir, "relay_home-#{label}")
  FileUtils.rm_rf(relay_home)
  environments = File.join(relay_home, "config", "environments")
  FileUtils.mkdir_p(environments)
  link_entries(relay_dir, relay_home, %w[config])
  link_entries(File.join(relay_dir, "config"), File.join(relay_home, "config"), %w[environments])
  link_entries(File.join(relay_dir, "config", "environments"), environments, %w[production.yml])
  production = File.join(relay_dir, "config", "environments", "production.yml")
  settings = File.exist?(production) ? (YAML.safe_load(File.read(production), permitted_classes: LIST_OF_PERMITTED_YAML_CLASSES) || {}) : {}
  game_limits = settings["game_limits"] || {}
  LIST_OF_LIFTED_GAME_LIMITS.each { |key| game_limits[key] = LIFTED_CAP }
  settings["game_limits"] = game_limits
  server = settings["server"] || {}
  server["max_connections"] = 0
  server["keep_alive_timeout_under_pressure_seconds"] = 0
  settings["server"] = server
  shares = [0.10, 0.25, 0.50, 1.0]
  settings["game_cost"] = { "list_of_relay_only_shares" => shares,
                            "list_of_games_on_tls_listener" => shares.map { LIFTED_CAP.to_f },
                            "list_of_games_through_proxy" => shares.map { LIFTED_CAP.to_f } }
  File.write(File.join(environments, "production.yml"), settings.to_yaml)
  relay_home
end

def link_entries(from_dir, to_dir, list_of_skipped)
  return unless Dir.exist?(from_dir)
  Dir.children(from_dir).each do |name|
    next if list_of_skipped.include?(name)
    File.symlink(File.join(from_dir, name), File.join(to_dir, name))
  end
end

def start_relay(relay_binary, relay_dir, out_dir, label, health_url, extra_env = {}, ca_file = nil)
  env = { "AMBER_ENV" => "production", "AMBER_SERVER_HOST" => "127.0.0.1", "AMBER_SERVER_PORT" => RELAY_PORT.to_s,
          "AMBER_SERVER_SECRET_KEY_BASE" => "0" * 64, "AMBER_LOGGING_COLORIZE" => "false",
          "AMBER_LOGGING_SEVERITY" => "warn" }.merge(extra_env)
  pid = Process.spawn(env, relay_binary, chdir: prepare_relay_home(relay_dir, out_dir, label), out: [File.join(out_dir, "#{label}-relay.log"), "a"], err: [:child, :out])
  is_ready = false
  begin
    wait_for(health_url, ca_file)
    is_ready = true
  ensure
    # A relay that never answered (or a Ctrl-C while waiting) is stopped here,
    # since the caller never gets its pid.
    stop(pid) unless is_ready
  end
  pid
end

def stop(pid)
  return unless pid
  Process.kill("TERM", pid)
  Process.wait(pid)
rescue Errno::ESRCH, Errno::ECHILD
end

def generator_command(generator, url, relay_pid, caddy_pid, report, args, ca_file)
  command = [generator, "--url", url, "--relay-pid", relay_pid.to_s, "--report", report]
  command += ["--caddy-pid", caddy_pid.to_s] if caddy_pid
  command += ["--ca-file", ca_file] if ca_file
  command + args
end

# The --steps list in the generator args, and the args without it.
def split_steps(args)
  index = args.index("--steps")
  return [nil, args] unless index
  [args[index + 1].split(",").map { |text| Integer(text) }, args[0...index] + args[(index + 2)..]]
end

# Process i's share of a step of `games`: the remainder goes to the first ones.
def share_of(games, index, count)
  games / count + (index < games % count ? 1 : 0)
end

def run_generator(generator, url, relay_pid, caddy_pid, report, args, ca_file = nil, generator_count = 1)
  if generator_count == 1
    is_ok = system(*generator_command(generator, url, relay_pid, caddy_pid, report, args, ca_file))
    $self_check_failed ||= $?.exitstatus == 3
    return is_ok
  end
  list_of_steps, other_args = split_steps(args)
  abort "--generators needs the generator's --steps in the arguments" unless list_of_steps
  list_of_reports = (0...generator_count).map { |index| report.sub(/\.jsonl\z/, ".g#{index}.jsonl") }
  list_of_reports.each { |path| File.delete(path) if File.exist?(path) }
  list_of_pids = list_of_reports.each_with_index.map do |path, index|
    steps = list_of_steps.map { |games| [share_of(games, index, generator_count), 1].max }
    command = generator_command(generator, url, relay_pid, caddy_pid, path, other_args, ca_file) +
              ["--steps", steps.join(","), "--game-offset", (index * 1_000_000).to_s]
    Process.spawn(*command, out: [path.sub(/\.jsonl\z/, ".out"), "w"], err: [:child, :out])
  end
  begin
    list_of_running = list_of_pids.dup
    until list_of_running.empty?
      sleep 0.5
      list_of_running.reject! { |pid| Process.wait(pid, Process::WNOHANG) }
      # Once one process strains, the others have no step left to measure
      # together with it.
      has_strained = list_of_reports.any? { |path| File.exist?(path) && File.read(path).include?('"verdict"') }
      $self_check_failed ||= list_of_reports.any? { |path| File.exist?(path) && File.read(path).include?("generator_self_check_failed") }
      break if has_strained
    end
  ensure
    list_of_pids.each { |pid| stop(pid) }
  end
  merge_generator_reports(list_of_reports, report, list_of_steps)
  true
end

# A throwaway P-256 key and self-signed certificate for 127.0.0.1, which is
# also the CA file the generator trusts in beryl mode.
def make_test_certificate(out_dir)
  folder = File.join(out_dir, "beryl-cert")
  FileUtils.mkdir_p(folder)
  key_file = File.join(folder, "test.key")
  cert_file = File.join(folder, "test.crt")
  system("openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes",
         "-keyout", key_file, "-out", cert_file, "-days", "2", "-subj", "/CN=127.0.0.1",
         "-addext", "subjectAltName=IP:127.0.0.1", err: File::NULL) or abort("openssl could not make the test certificate")
  # LibreSSL's openssl can write the scalar 31 bytes long; Beryl reads 32 only.
  AmberGameKit::Tooling::P256PrivateKeyFile.rewrite_to_full_width(key_file)
  [key_file, cert_file]
end

relay_health = "http://127.0.0.1:#{RELAY_PORT}#{health_path}"
relay_health_ipv6 = "http://[::1]:#{RELAY_PORT}#{health_path}"
# Seconds between modes, so the last mode's TIME_WAIT sockets give their ports back.
MODE_PAUSE = (ENV["MODE_PAUSE_SECONDS"] || "45").to_i
expected_caddy_sha = ENV["CADDY_SHA256"].to_s
if list_of_modes.include?("caddy") && !expected_caddy_sha.empty?
  actual = IO.popen(["shasum", "-a", "256", caddy_binary], &:read).split.first.to_s
  abort "caddy sha256 #{actual} is not the recorded #{expected_caddy_sha}" unless actual == expected_caddy_sha
  puts "caddy sha256 verified #{actual}"
end
list_of_modes_run = []
pause_between = lambda do
  sleep MODE_PAUSE unless list_of_modes_run.empty?
end

if list_of_modes.include?("direct")
  pause_between.call
  list_of_modes_run << "direct"
  relay_pid = start_relay(relay_binary, relay_dir, out_dir, label, relay_health)
  begin
    run_generator(generator, "ws://127.0.0.1:#{RELAY_PORT}#{ws_path}", relay_pid, nil, File.join(out_dir, "#{label}-direct.jsonl"), generator_args, nil, generator_count)
  ensure
    stop(relay_pid)
  end
end

if list_of_modes.include?("caddy")
  caddy_home = File.join(out_dir, "caddy-home")
  FileUtils.mkdir_p(caddy_home)
  caddyfile = File.join(out_dir, "Caddyfile")
  File.write(caddyfile, <<~CADDY)
    {
      admin off
      skip_install_trust
      auto_https disable_redirects
      storage file_system #{caddy_home}
    }
    https://127.0.0.1:#{CADDY_PORT} {
      tls internal {
        protocols tls1.3
      }
      reverse_proxy [::1]:#{RELAY_PORT}
    }
  CADDY
  pause_between.call
  list_of_modes_run << "caddy"
  relay_pid = start_relay(relay_binary, relay_dir, out_dir, label, relay_health_ipv6, { "AMBER_SERVER_HOST" => "::1" })
  caddy_pid = nil
  begin
    caddy_pid = Process.spawn({ "HOME" => caddy_home, "XDG_DATA_HOME" => caddy_home, "XDG_CONFIG_HOME" => caddy_home },
                              caddy_binary, "run", "--config", caddyfile, "--adapter", "caddyfile",
                              out: [File.join(out_dir, "#{label}-caddy.log"), "a"], err: [:child, :out])
    caddy_root = File.join(caddy_home, "pki", "authorities", "local", "root.crt")
    40.times { break if File.exist?(caddy_root); sleep 0.25 }
    wait_for("https://127.0.0.1:#{CADDY_PORT}#{health_path}", caddy_root)
    run_generator(generator, "wss://127.0.0.1:#{CADDY_PORT}#{ws_path}", relay_pid, caddy_pid, File.join(out_dir, "#{label}-caddy.jsonl"), generator_args, caddy_root, generator_count)
  ensure
    stop(caddy_pid)
    stop(relay_pid)
  end
end

if list_of_modes.include?("beryl")
  pause_between.call
  list_of_modes_run << "beryl"
  key_file, cert_file = make_test_certificate(out_dir)
  tls_env = { "AMBER_SERVER_PORT" => BERYL_PORT.to_s, "AMBER_SERVER_SSL_KEY_FILE" => key_file, "AMBER_SERVER_SSL_CERT_FILE" => cert_file }
  relay_pid = start_relay(beryl_relay_binary || relay_binary, relay_dir, out_dir, label, "https://127.0.0.1:#{BERYL_PORT}#{health_path}", tls_env, cert_file)
  begin
    run_generator(generator, "wss://127.0.0.1:#{BERYL_PORT}#{ws_path}", relay_pid, nil, File.join(out_dir, "#{label}-beryl.jsonl"), generator_args, cert_file, generator_count)
  ensure
    stop(relay_pid)
  end
end

if $self_check_failed
  warn "generator self-check failed: a step did not start every requested game exactly once (see the verdict lines)"
  exit 3
end
