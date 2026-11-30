#!/usr/bin/ruby
# Reads run_capacity.rb's <label>-<mode>.jsonl files and prints a Markdown
# table: games at the CPU target (relay plus Caddy, as a share of one core),
# interpolated between the two ramp steps around it, with the relay's
# messages a second each way, the latencies, the memory and the relay
# messages a second per game there. When the ramp stopped before reaching the
# target (a latency limit, the generator, or the last step), the last two steps
# are extrapolated on CPU: the game count is then marked "extrapolated" and
# every other value is marked as the last measured step's ("at N"), since
# nothing past the last step was measured. The p2p column shows the mode and
# the relay-only shares, each with what it counts (games or screens).
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/relay_load/summarize_capacity.rb OUT_DIR LABEL[,LABEL...] [TARGET_PERCENT]
require "json"

out_dir, label_text, target_text = ARGV
abort "usage: summarize_capacity.rb OUT_DIR LABEL[,LABEL...] [TARGET_PERCENT]" unless label_text
target = (target_text || "80").to_f

def combined_cpu(step)
  step["combined_cpu_percent"] || (step["relay_cpu_percent"].to_f + step["caddy_cpu_percent"].to_f)
end

def blend(low, high, fraction, key)
  low[key].to_f + (high[key].to_f - low[key].to_f) * fraction
end

# The relay messages a second per game for each plan the step ran.
def rates_by_plan(step)
  step.keys.grep(/\Arelay_messages_per_game_s_/).map do |key|
    "#{key.sub("relay_messages_per_game_s_", "")} #{step[key]}"
  end.join(", ")
end

# The p2p mode and its relay-only shares, each with its unit.
def p2p_text(header)
  mode = header["p2p"] || "off"
  return mode if mode == "off"
  parts = [mode, "turn #{header["turn"] || "on"}"]
  game_share = header["relay_only_game_share"] || header["relay_only_share"]
  parts << "#{(game_share.to_f * 100).round}% of games relay-only" if game_share.to_f > 0
  screen_share = header["relay_only_screen_share"].to_f
  parts << "#{(screen_share * 100).round}% of #{header["relay_only_screen_share_counts"] || "screens"} relay-only" if screen_share > 0
  parts.join(", ")
end

puts "| Run | p2p | Games at #{target.round}% of one core | Relay in / out msg/s there | Signal p95 / handshake p95 (ms) | World p95 to relay-fed screens (ms) | Position p95 (ms) | RSS relay + Caddy (MiB) | Generator CPU | Relay msg/s per game | How found | Ramp ended |"
puts "|---|---|---|---|---|---|---|---|---|---|---|---|"
label_text.split(",").each do |label|
  %w[direct caddy beryl].each do |mode|
    path = File.join(out_dir, "#{label}-#{mode}.jsonl")
    next unless File.exist?(path)
    list_of_lines = File.readlines(path).map { |line| JSON.parse(line) }
    header = list_of_lines.first
    list_of_steps = list_of_lines.select { |line| line.key?("games") }
    verdict = list_of_lines.find { |line| line["verdict"] }
    ended = verdict ? "#{verdict["reason"] || "strained"} at #{verdict["strained_at"]}" : "last step #{list_of_steps.last && list_of_steps.last["games"]}"
    if list_of_steps.size < 2
      puts "| #{label}-#{mode} | #{header["p2p"]} | n/a | | | | | | | | fewer than two steps | #{ended} |"
      next
    end
    upper_index = list_of_steps.index { |step| combined_cpu(step) >= target }
    is_extrapolated = false
    if upper_index && upper_index > 0
      low = list_of_steps[upper_index - 1]
      high = list_of_steps[upper_index]
      how = "interpolated #{low["games"]}-#{high["games"]}"
    elsif upper_index == 0
      low, high = list_of_steps[0], list_of_steps[1]
      how = "first step already past target"
    else
      low, high = list_of_steps[-2], list_of_steps[-1]
      how = "extrapolated from #{low["games"]}-#{high["games"]} (#{combined_cpu(high)}% at #{high["games"]})"
      is_extrapolated = true
    end
    # Every value past the last step is the last step's, and says so.
    mark = lambda { |text| is_extrapolated ? "#{text} (at #{high["games"]})" : text }
    span = combined_cpu(high) - combined_cpu(low)
    fraction = span.zero? ? 0.0 : (target - combined_cpu(low)) / span
    # Past the last step only the game count is projected; the rest is measured.
    measured = is_extrapolated ? 1.0 : fraction
    games = blend(low, high, fraction, "games")
    value = lambda { |key| blend(low, high, measured, key) }
    games_text = is_extrapolated ? format("%.0f (extrapolated)", games) : format("%.0f", games)
    puts format("| %s-%s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |",
                label, mode, p2p_text(header), games_text,
                mark.call(format("%.0f / %.0f", value.call("relay_in_messages_per_s"), value.call("relay_out_messages_per_s"))),
                mark.call(format("%.1f / %.1f", value.call("signal_p95_ms"), value.call("handshake_p95_ms"))),
                mark.call(format("%.1f", value.call("world_p95_ms"))), mark.call(format("%.1f", value.call("position_p95_ms"))),
                mark.call(format("%.0f + %s", value.call("relay_rss_mib"), mode == "caddy" ? format("%.0f", value.call("caddy_rss_mib")) : "0")),
                mark.call(format("%.0f%%", value.call("generator_cpu_percent"))),
                mark.call(rates_by_plan(is_extrapolated ? high : (fraction < 0.5 ? low : high))), how, ended)
  end
end
