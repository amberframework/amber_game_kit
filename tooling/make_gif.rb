#!/usr/bin/ruby
# Stitches a playtest's phone frames side by side into one GIF.
#   /usr/bin/ruby lib/amber_game_kit/tooling/make_gif.rb EVIDENCE_DIR [--phones 4] [--out name.gif] [--fps 4]
# Frames are EVIDENCE_DIR/frames/p<phone>_<NNN>.png (p0_000.png, p1_000.png, ...).
require_relative "kit_tooling"

AmberGameKit::Tooling.run_command_line do
  arguments = ARGV.dup
  phones = AmberGameKit::Tooling.take_option(arguments, "--phones", "4").to_i
  fps = AmberGameKit::Tooling.take_option(arguments, "--fps", "4")
  out_name = AmberGameKit::Tooling.take_option(arguments, "--out", "playtest.gif")
  evidence = arguments.first or raise AmberGameKit::Tooling::Refusal, "usage: make_gif.rb EVIDENCE_DIR [--phones N] [--out name.gif]"
  frames = File.join(evidence, "frames")
  out = File.join(evidence, out_name)
  count = Dir.glob(File.join(frames, "p0_*.png")).size
  raise AmberGameKit::Tooling::Refusal, "no frames in #{frames}" if count.zero?
  inputs = (0...phones).flat_map { |index| ["-framerate", fps, "-i", File.join(frames, "p#{index}_%03d.png")] }
  scaled = (0...phones).map { |index| "[#{index}:v]scale=240:-1:flags=lanczos[s#{index}]" }.join(";")
  stacked = phones == 1 ? "[s0]copy" : "#{(0...phones).map { |index| "[s#{index}]" }.join}hstack=inputs=#{phones}"
  filter = "#{scaled};#{stacked},split[a][b];[a]palettegen=max_colors=160[p];[b][p]paletteuse=dither=bayer:bayer_scale=3"
  system("nice", "ffmpeg", "-y", "-loglevel", "error", *inputs, "-filter_complex", filter, "-loop", "0", out) or raise AmberGameKit::Tooling::Refusal, "ffmpeg failed"
  puts "#{out} (#{count} frames, #{File.size(out) / 1024} KiB)"
end
