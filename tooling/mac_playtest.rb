# The Mac playtest (reports/week-relay-2026-11-28/GK8/mac-design.md section 10).
# Runs on a Mac mini through cluster-pool, never on a laptop someone is using:
# it opens the app's window.
#
#   cluster-pool dispatch --on m4-mini-02 --label "mac playtest" --cores 4 --ram 4 --storage 2 --time 15m \
#     --result build/mac_playtest -- /usr/bin/ruby mac/shell/tooling/run_mac_playtest.rb "build/mac/Pocket Rally.app"
#
# Writes build/mac_playtest/: playtest.json, save_check.json, the movie and
# its stills, and verdict.json; exits 1 when any stage or budget misses.
require "json"
require "fileutils"
require "open3"

class RunMacPlaytest
  OUT_FOLDER = "build/mac_playtest"
  FRAME_RATE = 60.0
  # Budgets from GK1 design 7 that apply on a Mac.
  FRAME_WORK_P95_MS = 16.7
  INPUT_TO_VISIBLE_P95_MS = 100.0
  RECORDER_DROP_SHARE = 0.01
  RENDERED_FRAME_SHARE = 0.90
  MEMORY_GROWTH_SHARE = 0.10
  # The memory check needs a long stretch after its 10 s sample, and the design's three stills.
  SHORTEST_RUN_SECONDS = 60.0
  STILL_COUNT = 3
  STAGE_COUNT = 5

  def initialize(app_path)
    @app_path = File.expand_path(app_path)
    @settings = JSON.parse(File.read("config/mac_app.json"))
    @out = File.expand_path(OUT_FOLDER)
    @list_of_misses = []
  end

  def perform
    preflight
    FileUtils.rm_rf(@out)
    FileUtils.mkdir_p(@out)
    @save_root = File.join(@out, "save_root")
    movie = File.join(@out, "pocket_rally_mac.mp4")
    started = Time.now
    launch("--playtest", "--record", movie, "--report", File.join(@out, "playtest.json"), "--save-root", @save_root)
    wall_seconds = Time.now - started
    launch("--check-save", "--report", File.join(@out, "save_check.json"), "--save-root", @save_root)
    judge(wall_seconds, movie)
    File.write(File.join(@out, "verdict.json"), JSON.pretty_generate("passed" => @list_of_misses.empty?, "misses" => @list_of_misses, "app" => @app_path) + "\n")
    puts(@list_of_misses.empty? ? "Mac playtest passed" : "Mac playtest missed:\n  #{@list_of_misses.join("\n  ")}")
    exit(@list_of_misses.empty? ? 0 : 1)
  end

  private

  def stop(message)
    warn "mac_playtest: #{message}"
    exit 1
  end

  def preflight
    console_user = `stat -f %Su /dev/console`.strip
    stop("the console belongs to #{console_user}, not #{ENV["USER"]}: the window would open nowhere") unless console_user == ENV["USER"]
    stop("no display is online") unless `system_profiler SPDisplaysDataType 2>/dev/null`.include?("Online: Yes")
    stop("#{@app_path} is missing") unless File.directory?(@app_path)
  end

  # caffeinate wakes the display and keeps it and the Mac awake while the app runs; open -W waits for the app to quit.
  # The app's own log lines go to <out>/app_<run>.log.
  def launch(*list_of_arguments)
    log = File.join(@out, "app_#{list_of_arguments.first.delete("-")}.log")
    output, status = Open3.capture2e("caffeinate", "-d", "-i", "-u", "open", "-W", "-n", "--stdout", log, "--stderr", log, *list_of_app_environment,
                                     @app_path, "--args", *list_of_arguments)
    stop("the app did not run (#{list_of_arguments.first}):\n#{output}") unless status.success?
  end

  # Extra environment for the app, for a diagnostic run: MAC_PLAYTEST_APP_ENV="NSZombieEnabled=YES".
  def list_of_app_environment
    ENV.fetch("MAC_PLAYTEST_APP_ENV", "").split.flat_map { |pair| ["--env", pair] }
  end

  def miss(text)
    @list_of_misses << text
  end

  def judge(wall_seconds, movie)
    report_path = File.join(@out, "playtest.json")
    stop("the app wrote no report") unless File.exist?(report_path)
    report = JSON.parse(File.read(report_path))
    frames = report.fetch("frames")
    report["list_of_stage_results"].each { |stage| miss("stage #{stage["stage"]}: #{stage["detail"]}") unless stage["passed"] }
    miss("only #{report["list_of_stage_results"].size} of #{STAGE_COUNT} stages ran") if report["list_of_stage_results"].size < STAGE_COUNT
    miss("the run lasted #{report["wall_clock_seconds"].round(1)} s; at least #{SHORTEST_RUN_SECONDS} wanted") if report["wall_clock_seconds"] < SHORTEST_RUN_SECONDS
    miss("#{frames["stills_written"]} stills written; #{STILL_COUNT} wanted") if frames["stills_written"] < STILL_COUNT
    wanted_frames = (report.fetch("wall_clock_seconds") * FRAME_RATE * RENDERED_FRAME_SHARE).floor
    miss("rendered #{frames["rendered"]} frames in #{report["wall_clock_seconds"].round(1)} s; at least #{wanted_frames} wanted (App Nap or a stalled timer?)") if frames["rendered"] < wanted_frames
    drop_share = frames["dropped_by_recorder"].to_f / [frames["rendered"], 1].max
    miss("the recorder dropped #{(drop_share * 100).round(2)}% of frames (budget #{RECORDER_DROP_SHARE * 100}%)") if drop_share > RECORDER_DROP_SHARE
    work_p95 = report.dig("frame_work_ms", "p95")
    miss("frame work p95 #{work_p95.round(2)} ms (budget #{FRAME_WORK_P95_MS})") if work_p95 > FRAME_WORK_P95_MS
    response = report.fetch("input_to_rendered_ms")
    miss("no input-to-rendered samples") if response["count"].zero?
    miss("input to rendered p95 #{response["p95"].round(1)} ms (budget #{INPUT_TO_VISIBLE_P95_MS})") if response["p95"] > INPUT_TO_VISIBLE_P95_MS
# Steady memory: what the game holds live after a full collection at the
# end is within the budget of the 20 s sample (the first after warm-up).
list_of_samples = report.fetch("list_of_memory_samples")
warm = list_of_samples.find { |sample| sample["at_ms"] >= 20_000 }
last = list_of_samples.last
if warm.nil? || last.equal?(warm)
  miss("too few memory samples (#{list_of_samples.size}) to judge steady memory")
else
  growth = last["live_heap_bytes"].to_f / warm["live_heap_bytes"] - 1.0
  miss("live heap grew #{(growth * 100).round(1)}% from #{warm["at_ms"] / 1000} s to #{last["at_ms"] / 1000} s (budget #{MEMORY_GROWTH_SHARE * 100}%)") if growth > MEMORY_GROWTH_SHARE
end
    miss("the movie is missing or empty") unless File.size?(movie).to_i > 100_000
    check = File.exist?(File.join(@out, "save_check.json")) ? JSON.parse(File.read(File.join(@out, "save_check.json"))) : {}
    best = report.dig("keyboard_car", "best_lap_ms").to_f
    miss("the relaunch loaded best lap #{check["loaded_best_lap_ms"].inspect}; run 1 drove #{best}") unless best > 0 && check["loaded_best_lap_ms"] == best
  end
end

RunMacPlaytest.new(ARGV.fetch(0) { abort "usage: run_mac_playtest.rb PATH.app" }).perform
