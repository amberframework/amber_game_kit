#!/usr/bin/ruby
# Tests run_capacity.rb's merge of per-process generator reports and its
# exit status 3 after a generator self-check failure. The end-to-end cases
# run the real runner in direct mode against a stand-in relay (answers the
# health check) and a stand-in generator (writes report lines the way
# relay_load does), so they need port 43190 free and curl.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/relay_load/test/run_capacity_test.rb
require "minitest/autorun"
require "json"
require "open3"
require "socket"
require "tmpdir"
require "date"
require "fileutils"
require "yaml"
require_relative "../generator_reports"

module RunCapacityTest
  RUNNER = File.expand_path("../run_capacity.rb", __dir__)
  RELAY_PORT = 43190

  # A stand-in relay: answers every request with 200, so the runner's health
  # check passes, until the runner stops it.
  STAND_IN_RELAY = <<~'STAND_IN'
    #!/usr/bin/ruby
    require "socket"
    server = TCPServer.new(ENV.fetch("AMBER_SERVER_HOST"), Integer(ENV.fetch("AMBER_SERVER_PORT")))
    loop do
      client = server.accept
      client.readpartial(4096) rescue nil
      client.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      client.close
    end
  STAND_IN

  # A stand-in generator: writes relay_load's header, one line a step and,
  # with STAND_IN_GENERATOR=fail_first_process, makes the process at game
  # offset 0 fail the self-check at its second step and exit 3, after the
  # others have written all their steps (they then wait to be stopped, as a
  # real process still ramping would).
  STAND_IN_GENERATOR = <<~'STAND_IN'
    #!/usr/bin/ruby
    require "json"
    report = ARGV[ARGV.index("--report") + 1]
    list_of_steps = ARGV[ARGV.index("--steps") + 1].split(",").map { |text| Integer(text) }
    offset = ARGV.index("--game-offset") ? Integer(ARGV[ARGV.index("--game-offset") + 1]) : 0
    does_fail = ENV["STAND_IN_GENERATOR"] == "fail_first_process" && offset.zero?
    step = lambda do |games, distinct|
      { "games" => games, "games_running" => games, "games_performed_distinct" => distinct, "game_performs" => games,
        "position_p95_ms" => 10.0, "combined_cpu_percent" => 5.0, "generator_cpu_percent" => 3.0 }.to_json
    end
    File.open(report, "a") do |file|
      file.sync = true
      file.puts({ form: "compact", game_offset: offset }.to_json)
      list_of_steps.each_with_index do |games, index|
        if does_fail && index == 1
          sleep 0.5 # every other process has written all its steps by now
          file.puts(step.call(games, games - 1))
          file.puts({ verdict: "generator_self_check_failed", reason: "#{games - 1} distinct games performed (#{games} performs) for #{games} requested",
                      games_supported: list_of_steps[0], strained_at: games }.to_json)
          exit 3
        end
        file.puts(step.call(games, games))
      end
      sleep 30 if ENV["STAND_IN_GENERATOR"] == "fail_first_process"
    end
  STAND_IN

  def self.write_executable(path, text)
    File.write(path, text)
    File.chmod(0o755, path)
    path
  end

  # Runs the real runner in direct mode; returns [exit status, output, out dir].
  def self.run_runner(dir, generator_mode, generator_count, list_of_steps)
    relay = write_executable(File.join(dir, "stand_in_relay"), STAND_IN_RELAY)
    generator = write_executable(File.join(dir, "stand_in_generator"), STAND_IN_GENERATOR)
    out_dir = File.join(dir, "out")
    command = ["/usr/bin/ruby", RUNNER, "--modes", "direct", "--generators", generator_count.to_s, relay, dir, "/usr/bin/true",
               generator, out_dir, "test", "/my_game/ws", "--steps", list_of_steps.join(",")]
    output, status = Open3.capture2e({ "STAND_IN_GENERATOR" => generator_mode }, *command)
    [status.exitstatus, output, out_dir]
  end

  def self.read_lines(path)
    File.readlines(path).map { |line| JSON.parse(line) }
  end

  def self.step_line(games, distinct, performs)
    { "games" => games, "games_running" => games, "games_performed_distinct" => distinct, "game_performs" => performs,
      "combined_cpu_percent" => 1.0 }.to_json
  end
end

class MergeGeneratorReportsTest < Minitest::Test
  def test_a_self_check_failure_in_one_process_becomes_the_merged_verdict
    Dir.mktmpdir do |dir|
      first = File.join(dir, "r.g0.jsonl")
      second = File.join(dir, "r.g1.jsonl")
      File.write(first, [{ form: "x" }.to_json, RunCapacityTest.step_line(5, 5, 5), RunCapacityTest.step_line(10, 9, 10),
                         { verdict: "generator_self_check_failed", reason: "9 distinct games performed (10 performs) for 10 requested",
                           games_supported: 5, strained_at: 10 }.to_json].join("\n") + "\n")
      File.write(second, [{ form: "x" }.to_json, RunCapacityTest.step_line(5, 5, 5)].join("\n") + "\n")
      merged = File.join(dir, "r.jsonl")
      merge_generator_reports([first, second], merged, [10, 20])
      list_of_lines = RunCapacityTest.read_lines(merged)
      assert_equal 2, list_of_lines.first["generator_processes"]
      steps = list_of_lines.select { |line| line.key?("games") }
      assert_equal [10], steps.map { |line| line["games"] }
      assert_equal [10], steps.map { |line| line["games_performed_distinct"] }
      assert_equal [10], steps.map { |line| line["game_performs"] }
      assert_equal({ "verdict" => "generator_self_check_failed",
                     "reason" => "g0: 9 distinct games performed (10 performs) for 10 requested",
                     "games_supported" => 10, "strained_at" => 20 }, list_of_lines.last)
    end
  end

  def test_counts_are_summed_and_no_verdict_is_written_when_every_process_passed
    Dir.mktmpdir do |dir|
      list_of_reports = (0..2).map do |index|
        path = File.join(dir, "r.g#{index}.jsonl")
        File.write(path, [{ form: "x" }.to_json, RunCapacityTest.step_line(4, 4, 4), RunCapacityTest.step_line(7, 7, 7)].join("\n") + "\n")
        path
      end
      merged = File.join(dir, "r.jsonl")
      merge_generator_reports(list_of_reports, merged, [12, 21])
      list_of_lines = RunCapacityTest.read_lines(merged)
      assert_equal [[12, 12, 12], [21, 21, 21]], list_of_lines.drop(1).map { |line| line.values_at("games", "games_performed_distinct", "game_performs") }
      assert(list_of_lines.none? { |line| line.key?("verdict") })
    end
  end
end

class RunCapacityExitStatusTest < Minitest::Test
  def setup
    TCPServer.new("127.0.0.1", RunCapacityTest::RELAY_PORT).close
  rescue Errno::EADDRINUSE
    flunk "port #{RunCapacityTest::RELAY_PORT} is in use; the runner's relay needs it"
  end

  def test_exits_3_with_the_merged_verdict_when_one_of_two_generators_fails_the_self_check
    Dir.mktmpdir do |dir|
      status, output, out_dir = RunCapacityTest.run_runner(dir, "fail_first_process", 2, [10, 20, 30])
      assert_equal 3, status, output
      assert_includes output, "generator self-check failed"
      list_of_lines = RunCapacityTest.read_lines(File.join(out_dir, "test-direct.jsonl"))
      # Both processes wrote the failing step, so the merged file keeps it
      # (summed: 9 + 10 distinct of 20) and then the verdict.
      steps = list_of_lines.select { |line| line.key?("games") }
      assert_equal [[10, 10, 10], [20, 19, 20]], steps.map { |line| line.values_at("games", "games_performed_distinct", "game_performs") }
      verdict = list_of_lines.last
      assert_equal "generator_self_check_failed", verdict["verdict"]
      assert_equal "g0: 9 distinct games performed (10 performs) for 10 requested", verdict["reason"]
      assert_equal [10, 20], verdict.values_at("games_supported", "strained_at")
    end
  end

  def test_exits_3_when_a_single_generator_exits_3
    Dir.mktmpdir do |dir|
      status, output, out_dir = RunCapacityTest.run_runner(dir, "fail_first_process", 1, [10, 20, 30])
      assert_equal 3, status, output
      verdict = RunCapacityTest.read_lines(File.join(out_dir, "test-direct.jsonl")).last
      assert_equal "generator_self_check_failed", verdict["verdict"]
    end
  end

  def test_exits_0_when_every_generator_passes
    Dir.mktmpdir do |dir|
      status, output, out_dir = RunCapacityTest.run_runner(dir, "pass", 2, [4, 8])
      assert_equal 0, status, output
      list_of_lines = RunCapacityTest.read_lines(File.join(out_dir, "test-direct.jsonl"))
      assert_equal [[4, 4, 4], [8, 8, 8]], list_of_lines.drop(1).map { |line| line.values_at("games", "games_performed_distinct", "game_performs") }
    end
  end

  def test_the_relay_home_lifts_the_server_connection_cap_and_keeps_the_other_server_settings
    Dir.mktmpdir do |dir|
      environments = File.join(dir, "config", "environments")
      FileUtils.mkdir_p(environments)
      File.write(File.join(environments, "production.yml"), { "server" => { "max_connections" => 2000, "read_timeout_seconds" => 30 } }.to_yaml)
      status, output, out_dir = RunCapacityTest.run_runner(dir, "pass", 1, [4])
      assert_equal 0, status, output
      written = YAML.safe_load(File.read(File.join(out_dir, "relay_home-test", "config", "environments", "production.yml")))
      assert_equal 0, written["server"]["max_connections"]
      assert_equal 30, written["server"]["read_timeout_seconds"]
    end
  end

  # Quest's production.yml holds save_handback.handback_window_ends_at, a
  # YAML timestamp, which YAML.safe_load refused (issue #14, S3).
  def test_the_relay_home_keeps_timestamps_and_dates_from_the_game_settings
    Dir.mktmpdir do |dir|
      environments = File.join(dir, "config", "environments")
      FileUtils.mkdir_p(environments)
      File.write(File.join(environments, "production.yml"),
                 "server:\n  max_connections: 2000\nsave_handback:\n  handback_window_ends_at: 2027-03-04T00:00:00Z\n" \
                 "  window_with_offset_and_fraction: 2027-03-04T05:30:00.25+01:00\n  sweep_on: 2027-03-04\n")
      status, output, out_dir = RunCapacityTest.run_runner(dir, "pass", 1, [4])
      assert_equal 0, status, output
      written_text = File.read(File.join(out_dir, "relay_home-test", "config", "environments", "production.yml"))
      written = YAML.safe_load(written_text, permitted_classes: [Time, Date])
      handback = written.fetch("save_handback")
      assert_equal Time.utc(2027, 3, 4), handback["handback_window_ends_at"]
      assert_equal Time.utc(2027, 3, 4, 4, 30, Rational(1, 4)), handback["window_with_offset_and_fraction"]
      assert_equal Date.new(2027, 3, 4), handback["sweep_on"]
      # Written as plain YAML timestamps, not quoted strings, so a Time field reads them.
      assert_match(/^  handback_window_ends_at: 2027-03-04 00:00:00\.000000000 Z$/, written_text)
      assert_equal 0, written["server"]["max_connections"]
    end
  end

  def test_the_relay_home_still_refuses_a_ruby_object_in_the_game_settings
    Dir.mktmpdir do |dir|
      environments = File.join(dir, "config", "environments")
      FileUtils.mkdir_p(environments)
      File.write(File.join(environments, "production.yml"), "server: !ruby/object:OpenStruct\n  max_connections: 2000\n")
      status, output, _out_dir = RunCapacityTest.run_runner(dir, "pass", 1, [4])
      refute_equal 0, status, output
      assert_includes output, "Tried to load unspecified class: OpenStruct"
    end
  end

  # Amber refuses to boot when server.keep_alive_timeout_under_pressure_seconds
  # is above 0 and server.max_connections is 0, so a relay home that lifts the
  # cap must turn the under-pressure timeout off too. Checked against the
  # sample game's own production.yml, which sets both.
  def test_the_relay_home_from_the_sample_game_passes_amber_server_checks
    sample_production = File.expand_path("../../../sample_game/relay/config/environments/production.yml", __dir__)
    Dir.mktmpdir do |dir|
      environments = File.join(dir, "config", "environments")
      FileUtils.mkdir_p(environments)
      FileUtils.cp(sample_production, File.join(environments, "production.yml"))
      status, output, out_dir = RunCapacityTest.run_runner(dir, "pass", 1, [4])
      assert_equal 0, status, output
      written = YAML.safe_load(File.read(File.join(out_dir, "relay_home-test", "config", "environments", "production.yml")))
      server = written.fetch("server")
      assert_equal 0, server["max_connections"]
      assert_equal 0, server["keep_alive_timeout_under_pressure_seconds"],
                   "Amber refuses to boot: keep_alive_timeout_under_pressure_seconds needs server.max_connections above 0"
      assert_equal 905, server["keep_alive_timeout_seconds"]
    end
  end

  def test_refuses_a_beryl_relay_path_that_is_not_an_executable_file
    Dir.mktmpdir do |dir|
      output, status = Open3.capture2e("/usr/bin/ruby", RunCapacityTest::RUNNER, "--beryl-relay", dir, "a", "b", "c", "d", "e", "f", "g")
      assert_equal 1, status.exitstatus
      assert_includes output, "is not an executable file"
      output, status = Open3.capture2e("/usr/bin/ruby", RunCapacityTest::RUNNER, "--beryl-relay", "", "a")
      assert_equal 1, status.exitstatus
      assert_includes output, "--beryl-relay takes the path of a relay build"
    end
  end
end
