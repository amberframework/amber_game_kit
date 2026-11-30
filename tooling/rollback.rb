#!/usr/bin/ruby
# Undoes a deploy on the game's host, driven by config/deploy.json.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/rollback.rb [--dry-run] release
#       Points <srv>/current back at <srv>/previous (the rollback target
#       deploy.rb wrote before it switched), reinstalls the unit that release
#       ran with and restarts. The TLS ufw rules and the TURN drop-in stay.
#   /usr/bin/ruby lib/amber_game_kit/tooling/rollback.rb [--dry-run] tls-off
#       Keeps the release and turns the TLS listener off
#       (AMBER_TLS_LISTENER_PORT=0 in <srv>/app.env); browsers use Caddy's 443 route.
#   /usr/bin/ruby lib/amber_game_kit/tooling/rollback.rb [--dry-run] tls-on
#       Removes that line again, turning the TLS listener back on.
#   /usr/bin/ruby lib/amber_game_kit/tooling/rollback.rb [--dry-run] ufw-close
#       Deletes every ufw rule for the TLS port.
#
# Each mode ends with the relay's plain health check.
require_relative "kit_tooling"
require "shellwords"

module AmberGameKit
  module Tooling
    def self.rollback_scripts(config)
      srv = config.fetch("srv_dir")
      unit = config.fetch("unit")
      service = unit.sub(/\.service\z/, "")
      port = config.fetch("plain_port")
      tls_port = config["tls_port"]
      base = config.fetch("base_path")
      health = "for i in $(seq 1 20); do curl -fsS http://127.0.0.1:#{port}#{base}health && break; sleep 0.5; done\necho"
      scripts = {
        "release" => <<~SH,
          set -euo pipefail
          PREVIOUS=$(readlink -f #{srv}/previous || true)
          [ -n "$PREVIOUS" ] && [ -d "$PREVIOUS" ] || { echo "no previous release recorded at #{srv}/previous"; exit 1; }
          [ -f "$PREVIOUS/deploy/#{unit}" ] || { echo "$PREVIOUS has no deploy/#{unit}"; exit 1; }
          CURRENT=$(readlink -f #{srv}/current)
          echo "rolling back from $CURRENT to $PREVIOUS"
          ln -sfn "$PREVIOUS" #{srv}/current
          ln -sfn "$CURRENT" #{srv}/previous
          install -m 644 "$PREVIOUS/deploy/#{unit}" /etc/systemd/system/#{unit}
          systemctl daemon-reload
          systemctl restart #{service}
          #{health}
        SH
      }
      return scripts unless tls_port
      scripts.merge(
        "tls-off" => <<~SH,
          set -euo pipefail
          grep -q '^AMBER_TLS_LISTENER_PORT=' #{srv}/app.env && sed -i 's/^AMBER_TLS_LISTENER_PORT=.*/AMBER_TLS_LISTENER_PORT=0/' #{srv}/app.env || echo 'AMBER_TLS_LISTENER_PORT=0' >> #{srv}/app.env
          systemctl restart #{service}
          #{health}
          ss -ltnH "sport = :#{tls_port}" | grep -q . && echo "something still listens on #{tls_port}" || echo "#{tls_port} closed"
        SH
        "tls-on" => <<~SH,
          set -euo pipefail
          sed -i '/^AMBER_TLS_LISTENER_PORT=/d' #{srv}/app.env
          systemctl restart #{service}
          #{health}
          for i in $(seq 1 20); do curl -fsSk --tlsv1.3 https://127.0.0.1:#{tls_port}#{base}health && break; sleep 0.5; done
          echo
        SH
        "ufw-close" => <<~SH
          set -euo pipefail
          RULE_SOURCES=$(ufw show added | grep "port #{tls_port}" | grep -o 'from [^ ]*' | cut -d' ' -f2 || true)
          for range in $RULE_SOURCES; do ufw delete allow proto tcp from "$range" to any port #{tls_port} >/dev/null; echo "removed $range"; done
        SH
      )
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    is_dry_run = AmberGameKit::Tooling.take_flag?(arguments, "--dry-run")
    config = AmberGameKit::Tooling.read_json(File.join(game_root, "config", "deploy.json"))
    mode = arguments.first || "release"
    scripts = AmberGameKit::Tooling.rollback_scripts(config)
    remote = scripts[mode] or raise AmberGameKit::Tooling::Refusal, "mode must be one of #{scripts.keys.join(", ")}"
    if is_dry_run
      puts "---- remote script for #{mode} (not sent) ----", remote
      exit 0
    end
    system("ssh", "-i", File.expand_path(config.fetch("ssh_key")), "-o", "BatchMode=yes", config.fetch("host"), "bash", "-c", remote.shellescape) or
      raise AmberGameKit::Tooling::Refusal, "rollback #{mode} failed"
  end
end
