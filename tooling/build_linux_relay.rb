#!/usr/bin/ruby
# Cross-compiles a game's relay (relay/src/relay.cr) for the AgentC host
# (x86_64 Linux, static musl) and links it with lld against the verified
# Alpine libraries in build/sysroot (fetch_linux_sysroot.rb fetches and checks
# them). Writes build/relay-linux-amd64.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/build_linux_relay.rb [--game-root DIR] [--entry relay/src/relay.cr]
require_relative "kit_tooling"
require "fileutils"

AmberGameKit::Tooling.run_command_line do
  arguments = ARGV.dup
  game_root = AmberGameKit::Tooling.take_game_root(arguments)
  entry = File.expand_path(AmberGameKit::Tooling.take_option(arguments, "--entry", "relay/src/relay.cr"), game_root)
  raise AmberGameKit::Tooling::Refusal, "missing relay entry #{entry}" unless File.exist?(entry)
  system("/usr/bin/ruby", File.join(__dir__, "verify_toolchain.rb"), "--game-root", game_root, "--linux-relay") or raise AmberGameKit::Tooling::Refusal, "toolchain check failed"
  out = File.join(game_root, "build", "relay-linux-amd64")
  FileUtils.mkdir_p(File.dirname(out))
  Dir.chdir(File.join(game_root, "relay")) do
    system("nice", "crystal-alpha", "build", entry, "--cross-compile", "--target", "x86_64-linux-musl",
           "--static", "-Dwithout_mt", "--release", "-o", out) or raise AmberGameKit::Tooling::Refusal, "cross-compile failed"
  end
  # Every time: it keeps a sysroot whose receipt matches the lock and rebuilds any other.
  system("/usr/bin/ruby", File.join(__dir__, "fetch_linux_sysroot.rb"), "--game-root", game_root) or raise AmberGameKit::Tooling::Refusal, "sysroot fetch failed"
  system("/usr/bin/ruby", File.join(__dir__, "link_linux_relay.rb"), "--game-root", game_root) or raise AmberGameKit::Tooling::Refusal, "link failed"
end
