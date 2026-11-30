#!/usr/bin/ruby
# Links build/relay-linux-amd64.o (from crystal-alpha --cross-compile
# --target x86_64-linux-musl --static) into a static Linux binary with lld,
# against the verified Alpine libraries in build/sysroot.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/link_linux_relay.rb [--game-root DIR]
require_relative "kit_tooling"

AmberGameKit::Tooling.run_command_line do
  game_root = AmberGameKit::Tooling.take_game_root(ARGV.dup)
  sys = File.join(game_root, "build", "sysroot", "usr", "lib")
  gcc = File.join(sys, "gcc", "x86_64-alpine-linux-musl", "14.2.0")
  object = File.join(game_root, "build", "relay-linux-amd64.o")
  out = File.join(game_root, "build", "relay-linux-amd64")
  raise AmberGameKit::Tooling::Refusal, "missing #{object} (run build_linux_relay.rb)" unless File.exist?(object)
  command = ["ld.lld", "-static", "--eh-frame-hdr", "-m", "elf_x86_64", "-o", out,
             File.join(sys, "crt1.o"), File.join(sys, "crti.o"), File.join(gcc, "crtbeginT.o"),
             object, "-L#{sys}", "-L#{gcc}", "-lgc", "--start-group", "-lgcc", "-lgcc_eh", "-lc", "--end-group",
             File.join(gcc, "crtend.o"), File.join(sys, "crtn.o")]
  system(*command) or raise AmberGameKit::Tooling::Refusal, "link failed"
  system("file", out)
end
