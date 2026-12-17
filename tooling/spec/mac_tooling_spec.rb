require_relative "spec_helper"
require_relative "../build_mac_app"
require_relative "../mac_playtest"

describe "Mac budget check" do
  include ToolingSpecHelper

  def mac_budget(game_budget = nil)
    default = JSON.parse(File.read(File.join(kit_root, "tooling", "budgets", "mac.json")))
    AmberGameKit::Tooling::MacBudgetForRun.new(default_budget: default, game_budget: game_budget).perform
  end

  def memory_samples(live_heap_growth_per_sample: 0, resident_growth_per_sample: 0)
    (1..7).map do |index|
      { "at_ms" => index * 10_000.0, "live_heap_bytes" => 1_000_000 + index * live_heap_growth_per_sample,
        "heap_size_bytes" => 4_000_000, "resident_kib" => 120_000 + index * resident_growth_per_sample }
    end
  end

  # A report the app writes, meeting every Mac budget.
  def passing_report
    {
      "report_format" => "amber_game_kit.mac_playtest/1", "game" => "sample_game", "expected_stage_count" => 1,
      "list_of_stage_results" => [{ "stage" => "walk", "passed" => true, "detail" => "walked", "finished_at_ms" => 1.0 }],
      "frames" => { "rendered" => 4_500, "recorded" => 4_500, "dropped_by_recorder" => 0, "drawables_presented" => 4_500, "stills_written" => 3 },
      "frame_work_ms" => { "p50" => 2.0, "p95" => 4.0, "max" => 30.0, "count" => 4_500 },
      "frame_interval_ms" => { "p50" => 16.7, "p95" => 17.0, "max" => 30.0, "count" => 4_499, "hitches_over_25_ms" => 1, "note" => "" },
      "input_to_rendered_ms" => { "p50" => 17.5, "p95" => 18.0, "max" => 19.0, "count" => 40, "note" => "" },
      "list_of_memory_samples" => memory_samples(live_heap_growth_per_sample: 1_000),
      "wall_clock_seconds" => 75.2, "dropped_physics_steps" => 0, "save_fingerprint" => "uses=1 lamp=lit",
    }
  end

  def check(report, game_budget = nil)
    AmberGameKit::Tooling::CheckMacPlaytestAgainstBudget.new(run: report, budget: mac_budget(game_budget)).perform
  end

  it "passes a report that meets every Mac budget, with the reported-only lines skipped" do
    result = check(passing_report)
    assert result.passed?, result.table
    assert_includes result.table, "input_to_visible_max_ms"
    assert_includes result.table, "resident_growth_percent"
  end

  it "misses frame work, recorder drops, input-to-visible and too few samples" do
    report = passing_report
    report["frame_work_ms"]["p95"] = 17.0
    report["frames"]["dropped_by_recorder"] = 100
    report["input_to_rendered_ms"]["p95"] = 120.0
    report["input_to_rendered_ms"]["count"] = 2
    missed = check(report).list_of_missed_lines.map(&:measure)
    assert_equal %w[frame_work_p95_ms recorder_dropped_percent input_to_visible_p95_ms input_to_visible_samples], missed
  end

  it "judges memory as a slope over every sample from 20 s, for the live heap and the resident footprint" do
    report = passing_report
    report["list_of_memory_samples"] = memory_samples(live_heap_growth_per_sample: 40_000, resident_growth_per_sample: 4_000)
    assert_equal %w[live_heap_growth_percent resident_growth_percent], check(report).list_of_missed_lines.map(&:measure)
  end

  it "treats a zero or missing memory sample, or fewer than three after warm-up, as a miss" do
    samples = memory_samples
    samples[2]["live_heap_bytes"] = 0
    assert_nil AmberGameKit::Tooling::MemorySlope.new(samples, "live_heap_bytes").growth_percent
    assert_nil AmberGameKit::Tooling::MemorySlope.new(memory_samples.first(3), "live_heap_bytes").growth_percent
    assert_equal 0.0, AmberGameKit::Tooling::MemorySlope.new(memory_samples, "resident_kib").growth_percent
  end

  it "misses a short run, too few frames for the wall clock and missing stills" do
    report = passing_report
    report["wall_clock_seconds"] = 100.0
    report["frames"]["stills_written"] = 2
    assert_equal %w[rendered_frames_percent stills_written], check(report).list_of_missed_lines.map(&:measure)
    report["wall_clock_seconds"] = 30.0
    assert_includes check(report).list_of_missed_lines.map(&:measure), "run_seconds"
  end

  it "lets a game tighten a Mac budget and refuses one that loosens" do
    refute check(passing_report, { "frame_work_p95_ms" => 3.0 }).passed?
    assert_raises(AmberGameKit::Tooling::Refusal) { mac_budget("frame_work_p95_ms" => 20.0) }
    assert_raises(AmberGameKit::Tooling::Refusal) { mac_budget("stills_min_count" => 1) }
  end

  it "routes a Mac report through the command to the Mac budget" do
    Dir.mktmpdir do |dir|
      path = write_json(File.join(dir, "playtest.json"), passing_report)
      output = StringIO.new
      result = AmberGameKit::Tooling::BudgetCheckCommand.new([path], game_root: dir, output: output).perform
      assert result.passed?, output.string
      assert_includes output.string, "budget: PASS (mac runner)"
    end
  end
end

describe "Mac playtest judging" do
  include ToolingSpecHelper

  def judge(report, save_check, movie_bytes: 200_000)
    Dir.mktmpdir do |dir|
      movie = write_file(File.join(dir, "movie.mp4"), "x" * movie_bytes)
      return AmberGameKit::Tooling::JudgeMacPlaytestRun.new(report: report, save_check: save_check, movie_path: movie).perform
    end
  end

  def report
    { "expected_stage_count" => 2, "save_fingerprint" => "uses=2 lamp=dark",
      "list_of_stage_results" => [{ "stage" => "walk", "passed" => true, "detail" => "" }, { "stage" => "use", "passed" => true, "detail" => "" }] }
  end

  it "passes when every stage passed, the movie exists and the relaunch loaded the saved world" do
    assert judge(report, { "loaded_save_fingerprint" => "uses=2 lamp=dark" }).passed?
  end

  it "names a failed stage, a missing stage, an empty movie and a save that did not come back" do
    broken = report
    broken["list_of_stage_results"] = [{ "stage" => "walk", "passed" => false, "detail" => "stuck" }]
    misses = judge(broken, { "loaded_save_fingerprint" => "uses=0 lamp=dark" }, movie_bytes: 10).list_of_misses
    assert_equal ["stage walk: stuck", "only 1 of 2 stages ran", "the movie is missing or empty",
                  "the relaunch loaded \"uses=0 lamp=dark\"; run 1 saved \"uses=2 lamp=dark\""], misses
    assert_includes judge(report, nil).list_of_misses, "the relaunch wrote no save check report"
  end
end

describe "build_mac_app" do
  include ToolingSpecHelper

  def mac_app_json
    { "bundle_identifier" => "spec.game", "display_name" => "Spec Game", "executable_name" => "spec_game",
      "crystal_module" => "SpecGame", "version" => "0.1.0", "build_number" => "1", "minimum_macos" => "26.0",
      "category" => "public.app-category.games", "window_scale" => 3.0, "frames_per_second" => 60 }
  end

  def game_with(config, entry: "src/spec_game_mac.cr")
    dir = Dir.mktmpdir
    write_json(File.join(dir, "config", "mac_app.json"), config)
    write_file(File.join(dir, entry), "# entry\n")
    dir
  end

  it "reads config/mac_app.json and defaults the entry point from the executable name" do
    config = AmberGameKit::Tooling::MacAppConfig.new(game_with(mac_app_json)).perform
    assert_equal "src/spec_game_mac.cr", config.entry_point
    assert_equal "SpecGame", config.crystal_module
  end

  it "refuses a missing key, an unknown key, a bad module name and a missing entry point" do
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::MacAppConfig.new(game_with(mac_app_json.reject { |key, _| key == "crystal_module" })).perform }
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::MacAppConfig.new(game_with(mac_app_json.merge("windw_scale" => 2))).perform }
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::MacAppConfig.new(game_with(mac_app_json.merge("crystal_module" => "spec_game"))).perform }
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::MacAppConfig.new(game_with(mac_app_json.merge("entry_point" => "src/other.cr"))).perform }
  end

  it "writes APP_SETTINGS with page defaults when the game has no bindings file" do
    dir = game_with(mac_app_json)
    source = AmberGameKit::Tooling::MacAppSettingsSource.new(AmberGameKit::Tooling::MacAppConfig.new(dir).perform,
                                                            AmberGameKit::Tooling::SharedBindings.from_game(dir)).perform
    assert_includes source, "module SpecGame::Mac"
    assert_includes source, "keyboard_binding_overrides: AmberGameKit::Mac::KeyboardBindings.new)"
  end

  it "writes config/bindings.json key names through the compile-time key code lookup" do
    dir = game_with(mac_app_json)
    write_json(File.join(dir, "config", "bindings.json"), "actions" => { "honk" => { "keys" => %w[KeyH Space] }, "steer" => { "negative" => ["KeyQ"], "positive" => ["KeyE"] } })
    source = AmberGameKit::Tooling::MacAppSettingsSource.new(AmberGameKit::Tooling::MacAppConfig.new(dir).perform,
                                                            AmberGameKit::Tooling::SharedBindings.from_game(dir)).perform
    assert_includes source, %("honk" => AmberGameKit::Mac::KeyBinding.new(keys: [AmberGameKit::Mac::MacKeyCode.key_code_for("KeyH"), AmberGameKit::Mac::MacKeyCode.key_code_for("Space")] of UInt16))
    assert_includes source, %(negative: [AmberGameKit::Mac::MacKeyCode.key_code_for("KeyQ")] of UInt16)
  end

  it "refuses a bindings file with an unknown direction, a non-list or a name that is not a plain word" do
    [{ "steer" => { "sideways" => ["KeyA"] } }, { "steer" => { "negative" => "KeyA" } }, { "steer" => { "negative" => ["Key A\""] } }].each do |actions|
      assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::SharedBindings.new("actions" => actions).perform }
    end
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::SharedBindings.new("steer" => {}).perform }
  end

  it "counts an untracked file as an uncommitted change" do
    Dir.mktmpdir do |dir|
      system("git", "-C", dir, "init", "-q")
      write_file(File.join(dir, "src", "extra.cr"), "# untracked\n")
      assert_includes AmberGameKit::Tooling::BuildMacApp.uncommitted_changes(dir), "?? src/"
    end
  end

  # A committed kit checkout at dir/kit whose shim prints shim_text.
  def committed_kit(dir, shim_text)
    kit = File.join(dir, "kit")
    write_file(File.join(kit, "mac", "native", "game_shell.m"), shim_text)
    write_file(File.join(kit, "src", "amber_game_kit", "mac", "lib_game_shell.cr"), "lib LibGameShell\nend\n")
    system("git", "-C", kit, "init", "-q")
    system("git", "-C", kit, "add", ".")
    system("git", "-C", kit, "-c", "user.name=spec", "-c", "user.email=spec@example.invalid", "commit", "-q", "-m", "kit")
    kit
  end

  # A game at dir/game whose lib/amber_game_kit is a copy of kit (as minecart installs it), pinned to commit.
  def game_pinned_to(dir, kit, commit)
    game = File.join(dir, "game")
    FileUtils.mkdir_p(File.join(game, "lib"))
    FileUtils.cp_r(kit, File.join(game, "lib", "amber_game_kit"))
    FileUtils.rm_rf(File.join(game, "lib", "amber_game_kit", ".git"))
    write_file(File.join(game, "shard.lock"), "version: 2.0\nshards:\n  amber_game_kit:\n    git: https://example.invalid/kit.git\n    version: 0.1.0+git.commit.#{commit}\n")
    game
  end

  it "refuses a build whose game compiles a kit other than the tool's own, and records the kit it built" do
    Dir.mktmpdir do |dir|
      kit = committed_kit(dir, "// shim v2\n")
      head = AmberGameKit::Tooling.git_head(kit)
      game = game_pinned_to(dir, kit, head)
      assert_equal({ "kit_commit" => head, "kit_commit_pinned" => head },
                   AmberGameKit::Tooling::CheckGameCompilesToolKit.new(game_root: game, kit_root: kit).perform)

      File.write(File.join(game, "lib", "amber_game_kit", "mac", "native", "game_shell.m"), "// shim v1\n")
      refusal = assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::CheckGameCompilesToolKit.new(game_root: game, kit_root: kit).perform }
      assert_includes refusal.message, "mac/native/game_shell.m"

      other = game_pinned_to(File.join(dir, "older"), kit, "0" * 40)
      refusal = assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::CheckGameCompilesToolKit.new(game_root: other, kit_root: kit).perform }
      assert_includes refusal.message, "pinned #{"0" * 40}"

      from_lib = File.join(game, "lib", "amber_game_kit")
      assert_equal({ "kit_commit" => head, "kit_commit_pinned" => head },
                   AmberGameKit::Tooling::CheckGameCompilesToolKit.new(game_root: game, kit_root: from_lib).perform)
    end
  end

  it "refuses a kit checkout with uncommitted changes" do
    Dir.mktmpdir do |dir|
      kit = committed_kit(dir, "// shim\n")
      game = game_pinned_to(dir, kit, AmberGameKit::Tooling.git_head(kit))
      File.write(File.join(kit, "mac", "native", "game_shell.m"), "// edited\n")
      refusal = assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::CheckGameCompilesToolKit.new(game_root: game, kit_root: kit).perform }
      assert_includes refusal.message, "uncommitted changes"
    end
  end

  it "builds only with --unsigned, and never signs a diagnostic build" do
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::BuildMacApp.new(%w[sign --unsigned]) }
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::BuildMacApp.new(%w[all --address-sanitizer]) }
    AmberGameKit::Tooling::BuildMacApp.new(%w[--unsigned --release-unplugged-controllers-at-once --address-sanitizer])
  end

  def relay_timing
    { "snapshot_every_ms" => 66, "input_every_ms" => 100, "input_keep_alive_ms" => 1000, "wait_for_host_ms" => 60_000,
      "party_copy_every_ms" => 30_000 }
  end

  def relay_game(deploy, timing: relay_timing)
    dir = game_with(timing ? mac_app_json.merge("relay_timing" => timing) : mac_app_json)
    write_json(File.join(dir, "config", "deploy.json"), deploy)
    write_file(File.join(dir, "relay", "config", "environments", "production.yml"), "params:\n  max_websocket_message_bytes: 61440\n")
    dir
  end

  def rally_deploy
    { "game" => "pocket_rally", "host" => "deploy@203.0.113.9", "base_path" => "/pocket_rally/", "public_url" => "https://agentc.consulting/rally/",
      "tls_port" => nil }
  end

  def relay_settings_for(dir)
    AmberGameKit::Tooling::MacRelaySettings.from_game(dir, AmberGameKit::Tooling::MacAppConfig.new(dir).perform)
  end

  it "takes the relay's host and base path from public_url only, so the page route is exactly the page's" do
    settings = relay_settings_for(relay_game(rally_deploy))
    assert_equal ["wss://agentc.consulting/rally/ws"], settings.list_of_routes
    assert_equal "pocket_rally", settings.game_identifier
    assert_equal 61_440, settings.max_message_bytes
    assert_equal ["wss://agentc.consulting:8443/rally/ws", "wss://agentc.consulting/rally/ws"],
                 relay_settings_for(relay_game(rally_deploy.merge("tls_port" => 8443))).list_of_routes
  end

  it "writes RELAY_SETTINGS and RELAY_TIMING, and nil ones for a game with no public_url" do
    dir = relay_game(rally_deploy)
    config = AmberGameKit::Tooling::MacAppConfig.new(dir).perform
    source = AmberGameKit::Tooling::MacAppSettingsSource.new(config, AmberGameKit::Tooling::SharedBindings.from_game(dir), relay_settings_for(dir)).perform
    assert_includes source, %(RELAY_SETTINGS = AmberGameKit::Mac::RelaySettings.new(public_url: "https://agentc.consulting/rally/", host: "agentc.consulting", base_path: "/rally/", tls_port: nil, game_identifier: "pocket_rally", max_message_bytes: 61440))
    assert_includes source, "RELAY_TIMING   = AmberGameKit::Mac::RelayTiming.new(snapshot_every_ms: 66, input_every_ms: 100, input_keep_alive_ms: 1000, wait_for_host_ms: 60000, party_copy_every_ms: 30000)"
    assert_nil relay_settings_for(relay_game(rally_deploy.merge("public_url" => nil), timing: nil))
    plain = AmberGameKit::Tooling::MacAppSettingsSource.new(config, AmberGameKit::Tooling::SharedBindings.from_game(dir)).perform
    assert_includes plain, "RELAY_SETTINGS = nil.as(AmberGameKit::Mac::RelaySettings?)"
  end

  it "refuses relay settings without timing, with a bad timing value, or with a public_url that is not https://host/path/" do
    assert_raises(AmberGameKit::Tooling::Refusal) { relay_settings_for(relay_game(rally_deploy, timing: nil)) }
    assert_raises(AmberGameKit::Tooling::Refusal) { relay_settings_for(relay_game(rally_deploy, timing: relay_timing.merge("input_every_ms" => "100"))) }
    assert_raises(AmberGameKit::Tooling::Refusal) { relay_settings_for(relay_game(rally_deploy, timing: relay_timing.merge("snapshot_ms" => 66))) }
    too_long = "https://agentc.consulting/#{"a" * 177}/"
    assert_equal 214, too_long.bytesize + 10
    relay_settings_for(relay_game(rally_deploy.merge("public_url" => too_long.sub("a/", "/"))))
    ["http://agentc.consulting/rally/", "https://agentc.consulting/rally", "https://agentc.consulting:444/rally/", too_long].each do |url|
      assert_raises(AmberGameKit::Tooling::Refusal) { relay_settings_for(relay_game(rally_deploy.merge("public_url" => url))) }
    end
  end

  it "compiles every shim source: the window, the relay sockets and their slot table" do
    tool = AmberGameKit::Tooling::BuildMacApp.new(%w[--unsigned])
    assert_equal %w[game_shell.m game_shell_relay.m game_shell_relay_table.c], tool.list_of_shim_sources.map { |path| File.basename(path) }
  end

  it "finds the native shim inside the kit it belongs to" do
    tool = AmberGameKit::Tooling::BuildMacApp.new(%w[--unsigned])
    assert_equal File.join(kit_root, "mac", "native", "game_shell.m"), tool.shim_source
  end
end

describe "build_mac_app compiler keg" do
  include ToolingSpecHelper

  before { @dir = Dir.mktmpdir }
  after { FileUtils.rm_rf(@dir) }

  def wrapper_text
    "#!/bin/sh\necho 'Crystal 1.22.3 (2026-11-13)'\n"
  end

  # The lock's crystal_alpha entry, with poured_keg_sha256 for the arm64_tahoe
  # bottle set to what keg("1.22.3-incremental-11") holds.
  def pin(poured_keg_sha256 = { "arm64_tahoe" => pinned_files })
    { "formula" => "crimson-knight/agent-crystal/agent-crystal", "version" => "1.22.3-incremental-11", "pkg_version" => "1.22.3-incremental-11",
      "poured_keg_sha256" => poured_keg_sha256 }
  end

  def pinned_files
    stdlib = Dir.mktmpdir
    begin
      write_file(File.join(stdlib, "prelude.cr"), "# prelude\n")
      write_file(File.join(stdlib, "compiler", "crystal.cr"), "# compiler\n")
      stdlib_tree = AmberGameKit::Tooling.tree_sha256(stdlib)
    ensure
      FileUtils.rm_rf(stdlib)
    end
    { "homebrew_prefix" => "/opt/homebrew", "compiler_binary" => Digest::SHA256.hexdigest("compiler 1.22.3-incremental-11\n"),
      "wrapper" => Digest::SHA256.hexdigest(wrapper_text), "stdlib_tree" => stdlib_tree }
  end

  # A keg like Homebrew's: bin/crystal-alpha (a wrapper) runs libexec/agent-crystal-bin
  # with share/agent-crystal/src as its standard library.
  def keg(version)
    keg_path = File.join(@dir, "Cellar", "agent-crystal", version)
    FileUtils.mkdir_p([File.join(keg_path, "bin"), File.join(keg_path, "libexec")])
    write_file(File.join(keg_path, "libexec", "agent-crystal-bin"), "compiler #{version}\n")
    write_file(File.join(keg_path, "share", "agent-crystal", "src", "prelude.cr"), "# prelude\n")
    write_file(File.join(keg_path, "share", "agent-crystal", "src", "compiler", "crystal.cr"), "# compiler\n")
    wrapper = write_file(File.join(keg_path, "bin", "crystal-alpha"), wrapper_text)
    File.chmod(0o755, wrapper)
    keg_path
  end

  # The bin folder Homebrew links into: bin/crystal-alpha points at the keg's wrapper.
  def linked_bin(keg_path)
    bin = File.join(@dir, "bin")
    FileUtils.mkdir_p(bin)
    File.symlink(File.join(keg_path, "bin", "crystal-alpha"), File.join(bin, "crystal-alpha"))
    bin
  end

  def resolve(keg_path, lock_pin: pin, bottle_tag: "arm64_tahoe")
    AmberGameKit::Tooling::ResolveCompilerKeg.new(pin: lock_pin, path_env: "#{linked_bin(keg_path)}:/usr/bin", bottle_tag: bottle_tag).perform
  end

  def refusal_message(&block)
    assert_raises(AmberGameKit::Tooling::Refusal, &block).message
  end

  it "records the keg, its version, the bottle tag and the sha256 of the compiler binary, wrapper and stdlib when all match the lock" do
    keg_path = keg("1.22.3-incremental-11")
    compiler_keg = resolve(keg_path)
    assert_equal File.realpath(keg_path), compiler_keg["path"]
    assert_equal "1.22.3-incremental-11", compiler_keg["version"]
    assert_equal "arm64_tahoe", compiler_keg["bottle_tag"]
    assert_equal pinned_files["compiler_binary"], compiler_keg["binary_sha256"]
    assert_equal pinned_files["wrapper"], compiler_keg["wrapper_sha256"]
    assert_equal pinned_files["stdlib_tree"], compiler_keg["stdlib_tree_sha256"]
    assert compiler_keg["binary"].end_with?("libexec/agent-crystal-bin")
    assert compiler_keg["stdlib"].end_with?("share/agent-crystal/src")
  end

  it "uses the newest older macOS pin on a newer macOS, as Homebrew pours the older bottle there" do
    assert_equal "arm64_tahoe", resolve(keg("1.22.3-incremental-11"), bottle_tag: "arm64_golden_gate")["bottle_tag"]
  end

  it "refuses a compiler binary one byte off the lock, naming the part and both sha256" do
    keg_path = keg("1.22.3-incremental-11")
    File.write(File.join(keg_path, "libexec", "agent-crystal-bin"), "compiler 1.22.3-incremental-11\n\n")
    actual = Digest::SHA256.hexdigest("compiler 1.22.3-incremental-11\n\n")
    message = refusal_message { resolve(keg_path) }
    assert_includes message, "is not the arm64_tahoe bottle poured under /opt/homebrew that toolchain.lock.json pins"
    assert_includes message, "compiler_binary sha256 #{actual}, lock says #{pinned_files["compiler_binary"].inspect}"
    refute_includes message, "wrapper sha256"
  end

  it "refuses a wrapper that differs from the lock, as one poured under another prefix does" do
    keg_path = keg("1.22.3-incremental-11")
    File.write(File.join(keg_path, "bin", "crystal-alpha"), wrapper_text.sub("echo", "exec echo"))
    assert_includes refusal_message { resolve(keg_path) }, "wrapper sha256 #{Digest::SHA256.hexdigest(wrapper_text.sub("echo", "exec echo"))}"
  end

  it "refuses a standard library with one file edited, one file added, or none at all" do
    keg_path = keg("1.22.3-incremental-11")
    stdlib = File.join(keg_path, "share", "agent-crystal", "src")
    File.write(File.join(stdlib, "prelude.cr"), "# prelude edited\n")
    assert_includes refusal_message { resolve(keg_path) }, "stdlib_tree sha256 "
    File.write(File.join(stdlib, "prelude.cr"), "# prelude\n")
    write_file(File.join(stdlib, "extra.cr"), "")
    FileUtils.rm_f(File.join(@dir, "bin", "crystal-alpha"))
    assert_includes refusal_message { resolve(keg_path) }, "stdlib_tree sha256 "
    FileUtils.rm_rf(stdlib)
    FileUtils.rm_f(File.join(@dir, "bin", "crystal-alpha"))
    assert_includes refusal_message { resolve(keg_path) }, "stdlib_tree sha256 missing, lock says"
  end

  it "refuses a lock with no poured_keg_sha256 for this Mac's bottle, and a lock with none at all" do
    keg_path = keg("1.22.3-incremental-11")
    assert_equal "toolchain.lock.json has no crystal_alpha.poured_keg_sha256 for arm64_sequoia, so the compiler cannot be checked",
                 refusal_message { resolve(keg_path, bottle_tag: "arm64_sequoia") }
    FileUtils.rm_f(File.join(@dir, "bin", "crystal-alpha"))
    lock_pin = pin.reject { |key, _value| key == "poured_keg_sha256" }
    assert_equal "toolchain.lock.json has no crystal_alpha.poured_keg_sha256 for arm64_tahoe, so the compiler cannot be checked",
                 refusal_message { resolve(keg_path, lock_pin: lock_pin) }
  end

  it "refuses another keg of the same release, whose version line is the same" do
    keg("1.22.3-incremental-11")
    other_revision = keg("1.22.3-incremental-11_1")
    message = refusal_message do
      AmberGameKit::Tooling::ResolveCompilerKeg.new(pin: pin, path_env: "#{File.join(other_revision, "bin")}:/usr/bin", bottle_tag: "arm64_tahoe").perform
    end
    assert_match(/keg 1.22.3-incremental-11_1; toolchain.lock.json wants 1.22.3-incremental-11/, message)
  end

  it "refuses a crystal-alpha outside a Homebrew keg, and none on PATH" do
    loose = File.join(@dir, "loose")
    FileUtils.mkdir_p(loose)
    File.chmod(0o755, write_file(File.join(loose, "crystal-alpha"), "#!/bin/sh\n"))
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::ResolveCompilerKeg.new(pin: pin, path_env: loose, bottle_tag: "arm64_tahoe").perform }
    assert_raises(AmberGameKit::Tooling::Refusal) { AmberGameKit::Tooling::ResolveCompilerKeg.new(pin: pin, path_env: @dir, bottle_tag: "arm64_tahoe").perform }
  end

  it "pins every Mac bottle tag the lock publishes for crystal-alpha, with all four fields" do
    crystal_alpha = AmberGameKit::Tooling.toolchain_lock(kit_root).fetch("crystal_alpha")
    list_of_mac_tags = crystal_alpha.fetch("bottle_sha256").keys.reject { |tag| tag.end_with?("_linux") }
    assert_equal list_of_mac_tags.sort, crystal_alpha.fetch("poured_keg_sha256").keys.sort
    crystal_alpha.fetch("poured_keg_sha256").each_value do |entry|
      assert_equal %w[compiler_binary homebrew_prefix stdlib_tree wrapper], entry.keys.sort
      %w[compiler_binary wrapper stdlib_tree].each { |part| assert_match(/\A[0-9a-f]{64}\z/, entry.fetch(part)) }
    end
  end
end
