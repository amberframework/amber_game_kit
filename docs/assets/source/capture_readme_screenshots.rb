#!/usr/bin/ruby
# Captures the README screenshots of the sample game in headless Chrome at the
# reference phone size (390 x 844 CSS px, device scale 3).
#
# Build the sample game first (the same steps as CI), then from the kit root:
#
#   /usr/bin/ruby docs/assets/source/capture_readme_screenshots.rb build/screenshots
#
# It serves the game with config/tooling.json's serve_command, opens a host
# phone, has a guest phone join through the invite link, walks both, lights
# the lamp, and writes host.png, guest.png and invite.png into the folder given.
require_relative "../../../tooling/playtest"
require "fileutils"

module AmberGameKit
  module Docs
    class CaptureReadmeScreenshots
      def initialize(game_root:, output_dir:)
        @game_root = game_root
        @output_dir = output_dir
        @config = AmberGameKit::Tooling.game_tooling_config(game_root)
      end

      def perform
        FileUtils.mkdir_p(@output_dir)
        FileUtils.mkdir_p(File.join(@game_root, "build"))
        serve = AmberGameKit::Tooling::ServeGameWhileRunning.new(game_root: @game_root, serve_command: @config["serve_command"], url: @config["url"])
        serve.perform { capture_host_guest_and_invite }
      end

      private

      def capture_host_guest_and_invite
        host = ChromePipe.new(label: "host")
        guest = nil
        host.navigate(@config["url"])
        host.wait_for("window.sampleGame && sampleGame.isReady && sampleGame.role === 'host' && sampleGame.code.length === 4 && sampleGame.isLinkOpen", timeout: 30)
        code = host.eval("sampleGame.code")
        host.hold_key("ArrowRight", "ArrowRight", 0.7)
        host.hold_key("ArrowDown", "ArrowDown", 0.5)
        host.press_key("Space", " ") unless host.eval("sampleGame.isLampLit")

        guest = ChromePipe.new(label: "guest")
        guest.navigate(host.eval("new URL('?join=' + sampleGame.code, document.baseURI).href"))
        guest.wait_for("sampleGame.isReady && sampleGame.isLinkOpen && sampleGame.role === 'guest' && sampleGame.code === #{code.to_json}", timeout: 20)
        host.wait_for("sampleGame.walkerCount === 2", timeout: 10)
        guest.hold_key("ArrowLeft", "ArrowLeft", 0.6)
        guest.hold_key("ArrowDown", "ArrowDown", 0.9)
        sleep 1.5
        guest.wait_for("sampleGame.walkerCount === 2", timeout: 10)

        host.screenshot(File.join(@output_dir, "host.png"))
        guest.screenshot(File.join(@output_dir, "guest.png"))

        host.tap_element("#invite-button")
        host.wait_for("!document.getElementById('invite-panel').hidden && document.getElementById('invite-code').textContent === #{code.to_json}", timeout: 5)
        sleep 0.5
        host.screenshot(File.join(@output_dir, "invite.png"))
        puts "room #{code}: host, guest and invite captured into #{@output_dir}"
        puts "invite link: #{host.eval("document.getElementById('invite-link').textContent")}"
        puts "lamp lit: #{host.eval("sampleGame.isLampLit")}, walkers: #{host.eval("sampleGame.walkerCount")}"
      ensure
        guest.close if guest
        host.close if host
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  kit_root = File.expand_path("../../..", __dir__)
  output_dir = File.expand_path(ARGV[0] || "build/screenshots", kit_root)
  AmberGameKit::Docs::CaptureReadmeScreenshots.new(game_root: File.join(kit_root, "sample_game"), output_dir: output_dir).perform
end
