# Merges the per-process reports of a `run_capacity.rb --generators N` run
# into one report (see run_capacity.rb). A file of its own so
# lib/amber_game_kit/tooling/relay_load/test/run_capacity_test.rb can require it.
require "json"

SUMMED_KEYS = %w[games games_running games_refused relay_out_messages_per_s relay_out_kib_per_s relay_in_messages_per_s
                 relay_in_kib_per_s world_samples position_samples signal_samples handshake_samples screens screens_on_channel
                 generator_cpu_percent games_performed_distinct game_performs rejoins_welcomed rejoins_seat_proven
                 rejoins_turned_away generator_errors].freeze
FIRST_PROCESS_KEYS = %w[relay_cpu_percent relay_rss_mib caddy_cpu_percent caddy_rss_mib combined_cpu_percent].freeze

# One step line from the processes' lines for the same step.
def merge_step(list_of_lines)
  merged = list_of_lines.first.dup
  SUMMED_KEYS.each { |key| merged[key] = list_of_lines.sum { |line| line[key].to_f }.round(1) if merged.key?(key) }
  %w[games games_running games_refused world_samples position_samples signal_samples handshake_samples screens
     screens_on_channel games_performed_distinct game_performs rejoins_welcomed rejoins_seat_proven rejoins_turned_away
     generator_errors].each do |key|
    merged[key] = merged[key].to_i if merged.key?(key)
  end
  list_of_lines.flat_map(&:keys).uniq.each do |key|
    if key.end_with?("_ms")
      merged[key] = list_of_lines.map { |line| line[key].to_f }.max
    elsif key.start_with?("games_running_")
      merged[key] = list_of_lines.sum { |line| line[key].to_i }
    elsif key.start_with?("relay_messages_per_game_s_")
      shape = key.sub("relay_messages_per_game_s_", "")
      running = list_of_lines.sum { |line| line["games_running_#{shape}"].to_i }
      total = list_of_lines.sum { |line| line[key].to_f * line["games_running_#{shape}"].to_i }
      merged[key] = running.zero? ? 0.0 : (total / running).round(2)
    end
  end
  FIRST_PROCESS_KEYS.each { |key| merged[key] = list_of_lines.first[key] if list_of_lines.first.key?(key) }
  merged["generator_cpu_max_percent"] = list_of_lines.map { |line| line["generator_cpu_percent"].to_f }.max
  merged["generator_processes"] = list_of_lines.size
  merged["latency_merge"] = "max of per-process p50/p95"
  merged
end

# Writes the merged report: the header once, every step all processes reached,
# and a verdict when any process strained.
def merge_generator_reports(list_of_reports, report, list_of_steps)
  list_of_parsed = list_of_reports.map do |path|
    File.exist?(path) ? File.readlines(path).map { |line| JSON.parse(line) } : []
  end
  list_of_step_lists = list_of_parsed.map { |lines| lines.select { |line| line.key?("games") } }
  step_count = list_of_step_lists.map(&:size).min.to_i
  list_of_merged = (0...step_count).map { |index| merge_step(list_of_step_lists.map { |steps| steps[index] }) }
  File.open(report, "w") do |file|
    header = list_of_parsed.first&.first
    file.puts(header.merge("generator_processes" => list_of_reports.size).to_json) if header
    list_of_merged.each { |line| file.puts(line.to_json) }
    # Each verdict with the process that wrote it: a process checks only its
    # own share of the step, so its reason counts that share, not the step.
    list_of_verdicts = list_of_parsed.each_with_index.map { |lines, index| [index, lines.find { |line| line["verdict"] }] }.select(&:last)
    is_short = list_of_step_lists.any? { |steps| steps.size > step_count }
    # A process writes the step it strained at, then its verdict.
    strained_index =
      if !list_of_verdicts.empty?
        list_of_parsed.select { |lines| lines.any? { |line| line["verdict"] } }.map { |lines| lines.count { |line| line.key?("games") } }.min - 1
      elsif is_short
        step_count
      end
    if strained_index
      self_check = list_of_verdicts.any? { |_, line| line["verdict"] == "generator_self_check_failed" }
      reason = list_of_verdicts.map { |index, line| "g#{index}: #{line["reason"]}" }.join("+")
      file.puts({ verdict: self_check ? "generator_self_check_failed" : "strained", reason: reason.empty? ? "a generator stopped early" : reason,
                  games_supported: strained_index.positive? ? list_of_steps[strained_index - 1] : 0,
                  strained_at: list_of_steps[strained_index] }.to_json)
    end
  end
end
