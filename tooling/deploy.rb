#!/usr/bin/ruby
# Ships a game's relay and page files to its host, driven by config/deploy.json.
# The relay serves them on a plain listener behind Caddy and, when tls_port is
# set, on its own TLS 1.3 listener that Cloudflare reaches straight (open in
# ufw only to Cloudflare's ranges). Lifted from Quest's deploy, with Saga's
# Caddy-block management and TLS-version probe.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/deploy.rb --preflight   read-only checks on the host
#   /usr/bin/ruby lib/amber_game_kit/tooling/deploy.rb --dry-run     local refusals, tarball, prints the remote script, sends nothing
#   /usr/bin/ruby lib/amber_game_kit/tooling/deploy.rb               deploys; rolls back on its own when a health check fails
#   ... [--allow-chrome-override]                                    accepts a merge-gate receipt measured with AMBER_GAME_KIT_CHROME
#
# Before anything is packed, the deploy refuses:
# - a missing or empty wasm (a refused build leaves none);
# - a web/kit whose tree sha256 differs from its KIT_VERSION, or from the
#   locked kit's own web/kit, or whose KIT_VERSION names another kit commit;
# - root and relay/ shard.lock files that pin different kit commits;
# - a commit with no passing merge-gate receipt (build/merge_gate/<commit>.json);
# - a receipt the merge gate passed under a Chrome override (a non-null
#   chrome_override: it measured with AMBER_GAME_KIT_CHROME instead of the
#   pinned Chrome for Testing), unless deploy is given --allow-chrome-override;
# - a missing relay binary (except --dry-run).
# On the host it writes the rollback target (<srv>/previous) before it
# switches <srv>/current, and after the switch it verifies the sha256 of the
# live wasm the public URL serves.
#
# config/deploy.json keys: game, host, ssh_key, plain_port, tls_port (or null),
# unit, srv_dir, service_user, base_path ("/my_game/"), public_url, wasm,
# binary, site_file, caddy_block (a file such as deploy/my_game.caddy, or
# null), origin_ip, origin_name, origin_key, origin_cert, origin_ca_root,
# origin_ca_root_sha256, cloudflare_list, ufw_comment, fail2ban_jail,
# access_log, logrotate, turn_dropin (true when deploy/<unit>.d/agentc-turn.conf ships).
require_relative "kit_tooling"
require_relative "build_web"
require "fileutils"
require "ipaddr"
require "shellwords"

module AmberGameKit
  module Tooling
    # The local refusals, in the order they are checked. perform raises the
    # first group of problems as one Refusal.
    class RefuseUnsafeRelease
      def initialize(game_root:, config:, kit_root:, commit:, is_dry_run: false, is_chrome_override_allowed: false)
        @game_root = game_root
        @config = config
        @kit_root = kit_root
        @commit = commit
        @is_dry_run = is_dry_run
        @is_chrome_override_allowed = is_chrome_override_allowed
      end

      def perform
        list_of_problems = []
        if Tooling.git_dirty?(@game_root)
          list_of_problems << "#{@game_root} has uncommitted changes; commit first so the release is the commit its merge-gate receipt names"
        end
        wasm = File.join(@game_root, @config.fetch("wasm"))
        list_of_problems << "missing or empty #{wasm} (run build_wasm.rb)" unless File.size?(wasm)
        binary = File.join(@game_root, @config.fetch("binary"))
        list_of_problems << "missing #{binary} (run build_linux_relay.rb)" unless @is_dry_run || File.exist?(binary)
        list_of_problems.concat(web_kit_problems)
        root_kit = Tooling.locked_kit_commit(File.join(@game_root, "shard.lock"))
        relay_kit = Tooling.locked_kit_commit(File.join(@game_root, "relay", "shard.lock"))
        if root_kit != relay_kit
          list_of_problems << "shard.lock pins kit #{root_kit.inspect} and relay/shard.lock pins #{relay_kit.inspect}; they must be the same commit"
        end
        list_of_problems.concat(receipt_problems)
        raise Refusal, "deploy refused:\n  " + list_of_problems.join("\n  ") if list_of_problems.any?
        self
      end

      private

      def web_kit_problems
        web_kit = File.join(@game_root, "web", "kit")
        return ["missing #{web_kit} (run build_web.rb)"] unless File.directory?(web_kit)
        version = KitVersion.read(File.join(web_kit, KIT_VERSION_NAME))
        actual = Tooling.web_kit_tree_sha256(web_kit)
        list = []
        list << "web/kit tree sha256 #{actual} differs from KIT_VERSION's #{version.tree_sha256} (run build_web.rb)" unless actual == version.tree_sha256
        locked_kit_web = File.join(@kit_root, "web", "kit")
        if File.directory?(locked_kit_web) && File.expand_path(locked_kit_web) != File.expand_path(web_kit)
          locked = Tooling.web_kit_tree_sha256(locked_kit_web)
          list << "web/kit tree sha256 #{actual} differs from the locked kit's #{locked} (run build_web.rb)" unless actual == locked
        end
        locked_commit = Tooling.kit_commit_for(@game_root, @kit_root)
        list << "KIT_VERSION names kit #{version.kit_commit}, the game locks #{locked_commit}" unless version.kit_commit == locked_commit
        list
      rescue Refusal => refusal
        [refusal.message]
      end

      def receipt_problems
        return ["no git commit to deploy"] if @commit.to_s.empty?
        path = File.join(@game_root, "build", "merge_gate", "#{@commit}.json")
        return ["no merge-gate receipt for #{@commit} (run merge_gate.rb)"] unless File.exist?(path)
        receipt = JSON.parse(File.read(path)) rescue {}
        return ["the merge-gate receipt #{path} names commit #{receipt["commit"].inspect}"] unless receipt["commit"] == @commit
        return ["the merge gate did not pass for #{@commit} (#{path})"] unless receipt["passed"] == true
        chrome_override = receipt["chrome_override"]
        return [] if chrome_override.nil? || @is_chrome_override_allowed
        ["the merge gate passed #{@commit} measured with AMBER_GAME_KIT_CHROME=#{chrome_override}, not the pinned Chrome for Testing; " \
         "deploy it only with --allow-chrome-override (#{path})"]
      end
    end

    # The Caddy route block between marker comments, replaced whenever the
    # game's caddy_block file differs (Saga's approach), validated and
    # restored on failure.
    def self.caddy_block_script(config, release_dir)
      return "" unless config["caddy_block"]
      game = config.fetch("game")
      site = config.fetch("site_file")
      block = "#{release_dir}/deploy/#{File.basename(config["caddy_block"])}"
      <<~SH
        SITE=#{site}
        route_change=""
        if grep -q '# BEGIN amber-game-kit #{game}' "$SITE"; then
          awk '/# BEGIN amber-game-kit #{game}/{p=1} p{print} /# END amber-game-kit #{game}/{p=0}' "$SITE" | cmp -s - #{block} || route_change=replace
        elif grep -q 'reverse_proxy #{config.fetch("base_path")}' "$SITE"; then
          echo "$SITE has a #{game} route without its marker comments; replace it with #{config["caddy_block"]} by hand" >&2
          exit 1
        else
          route_change=insert
        fi
        if [ -n "$route_change" ]; then
          backup="$SITE.bak-$(date -u +%Y%m%dT%H%M%SZ)"
          cp -p "$SITE" "$backup"
          if [ "$route_change" = replace ]; then
            awk -v block=#{block} 'BEGIN { while ((getline line < block) > 0) text = text line "\\n" } /# BEGIN amber-game-kit #{game}/ { printf "%s", text; skipping = 1; next } /# END amber-game-kit #{game}/ { skipping = 0; next } !skipping' "$SITE" > "$SITE.new"
            chown --reference="$SITE" "$SITE.new"; chmod --reference="$SITE" "$SITE.new"; mv -f "$SITE.new" "$SITE"
          else
            cat #{block} >> "$SITE"
          fi
          if ! caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1; then
            cp -p "$backup" "$SITE"; echo "caddy rejected the #{game} route; the site file was restored" >&2; exit 1
          fi
          if ! systemctl reload caddy; then
            cp -p "$backup" "$SITE"; systemctl reload caddy || true; echo "caddy did not reload with the #{game} route; restored" >&2; exit 1
          fi
          echo "#{game} route: $route_change (backup $backup)"
        fi
      SH
    end

    # The script the host runs: unpack, rollback target, firewall, switch,
    # health with automatic rollback, Caddy route, release pruning.
    def self.remote_deploy_script(config, release, tar_sha, list_of_ranges)
      srv = config.fetch("srv_dir")
      unit = config.fetch("unit")
      service = unit.sub(/\.service\z/, "")
      user = config.fetch("service_user")
      port = config.fetch("plain_port")
      tls_port = config["tls_port"]
      base = config.fetch("base_path")
      release_dir = "#{srv}/releases/#{release}"
      ca_name = config["origin_ca_root"] && File.basename(config["origin_ca_root"])
      tls_section = ""
      if tls_port
        ufw_allow = list_of_ranges.map { |range| "ufw allow proto tcp from #{range} to any port #{tls_port} comment #{config.fetch("ufw_comment").shellescape} >/dev/null" }.join("\n")
        tls_section = <<~SH
          test -s #{config.fetch("origin_key")} && test -s #{config.fetch("origin_cert")} || { echo "origin key or certificate missing"; exit 1; }
          echo "#{config.fetch("origin_ca_root_sha256")}  #{release_dir}/deploy/#{ca_name}" | sha256sum -c - >/dev/null
          install -d -o #{user} -g #{user} -m 0750 #{File.dirname(config.fetch("access_log"))}
          [ -f #{config["access_log"]} ] || install -o #{user} -g #{user} -m 0640 /dev/null #{config["access_log"]}
          install -m 644 #{release_dir}/deploy/fail2ban/#{config.fetch("fail2ban_jail")} /etc/fail2ban/jail.d/#{config["fail2ban_jail"]}
          if ! fail2ban-client -t >/dev/null 2>&1; then
            rm -f /etc/fail2ban/jail.d/#{config["fail2ban_jail"]}
            echo "fail2ban rejected #{config["fail2ban_jail"]}; removed it and stopped before ufw and the relay changed"; exit 1
          fi
          fail2ban-client reload >/dev/null
          #{ufw_allow}
          RULE_SOURCES=$(ufw show added | grep "port #{tls_port}" | grep -o 'from [^ ]*' | cut -d' ' -f2 || true)
          for range in $RULE_SOURCES; do
            if ! grep -qxF "$range" #{release_dir}/deploy/cloudflare_ips.txt; then
              ufw delete allow proto tcp from "$range" to any port #{tls_port} >/dev/null
              echo "ufw: removed #{tls_port} rule for $range (no longer a Cloudflare range)"
            fi
          done
        SH
      end
      tls_health = if tls_port
                     <<~SH
                       tls_health() {
                         curl -fsS --tlsv1.3 --cacert #{release_dir}/deploy/#{ca_name} \\
                           --resolve #{config.fetch("origin_name")}:#{tls_port}:127.0.0.1 https://#{config["origin_name"]}:#{tls_port}#{base}health
                       }
                     SH
                   else
                     "tls_health() { return 0; }\n"
                   end
      <<~SH
        set -euo pipefail
        echo "#{tar_sha}  /tmp/#{config.fetch("game")}-release.tar.gz" | sha256sum -c -
        #{config["turn_dropin"] ? "test -f /etc/agentc-turn/secret.env || { echo \"/etc/agentc-turn/secret.env is missing (deploy agentc_turn first)\" >&2; exit 1; }" : ""}
        id #{user} >/dev/null 2>&1 || useradd --system --home #{srv} --shell /usr/sbin/nologin #{user}
        mkdir -p #{release_dir}
        tar -C #{release_dir} -xzf /tmp/#{config["game"]}-release.tar.gz
        chown -R root:#{user} #{release_dir}
        chmod -R g+rX #{release_dir}
        test -s #{release_dir}/public#{base}#{config.fetch("wasm").sub(%r{\Aweb/}, "")} || { echo "the release has no wasm; stopping before any switch" >&2; exit 1; }
        if [ ! -f #{srv}/app.env ]; then
          umask 077
          printf 'AMBER_ENV=production\\nAMBER_SERVER_HOST=127.0.0.1\\nAMBER_SERVER_PORT=#{port}\\nAMBER_SERVER_SECRET_KEY_BASE=%s\\nAMBER_LOGGING_COLORIZE=false\\n' "$(openssl rand -hex 32)" > #{srv}/app.env
          chown root:#{user} #{srv}/app.env
          chmod 640 #{srv}/app.env
        fi

        # The rollback target goes in first: the release running now (with a
        # copy of the unit it ran with when its release predates packed units).
        PREVIOUS=$(readlink -f #{srv}/current || true)
        if [ -n "$PREVIOUS" ] && [ -d "$PREVIOUS" ] && [ "$PREVIOUS" != "#{release_dir}" ]; then
          if [ ! -f "$PREVIOUS/deploy/#{unit}" ]; then
            mkdir -p "$PREVIOUS/deploy"
            cp /etc/systemd/system/#{unit} "$PREVIOUS/deploy/#{unit}"
          fi
          ln -sfn "$PREVIOUS" #{srv}/previous
          echo "rollback target: $PREVIOUS"
        fi
        #{config["logrotate"] ? "install -m 644 #{release_dir}/deploy/#{File.basename(config["logrotate"])} /etc/logrotate.d/#{service}" : ""}
        #{tls_section}
        ln -sfn #{release_dir} #{srv}/current
        install -m 644 #{release_dir}/deploy/#{unit} /etc/systemd/system/#{unit}
        #{config["turn_dropin"] ? "install -d -m 755 /etc/systemd/system/#{unit}.d\n        install -m 644 #{release_dir}/deploy/#{unit}.d/agentc-turn.conf /etc/systemd/system/#{unit}.d/agentc-turn.conf" : ""}
        systemctl daemon-reload
        systemctl enable #{service} >/dev/null 2>&1
        systemctl restart #{service}

        #{tls_health}
        healthy() {
          local plain=1 tls=1
          for i in $(seq 1 20); do
            curl -fsS http://127.0.0.1:#{port}#{base}health >/dev/null 2>&1 && plain=0
            if grep -q '^AMBER_TLS_LISTENER_PORT=0$' #{srv}/app.env; then tls=0; else tls_health >/dev/null 2>&1 && tls=0; fi
            [ $plain -eq 0 ] && [ $tls -eq 0 ] && return 0
            sleep 0.5
          done
          echo "health: plain #{port} $([ $plain -eq 0 ] && echo ok || echo FAILED), tls $([ $tls -eq 0 ] && echo ok || echo FAILED)"
          return 1
        }
        if ! healthy; then
          journalctl -u #{service} -n 30 --no-pager || true
          if [ -n "$PREVIOUS" ] && [ -d "$PREVIOUS" ]; then
            echo "rolling back to $PREVIOUS"
            ln -sfn "$PREVIOUS" #{srv}/current
            install -m 644 "$PREVIOUS/deploy/#{unit}" /etc/systemd/system/#{unit}
            systemctl daemon-reload
            systemctl restart #{service}
            for i in $(seq 1 20); do curl -fsS http://127.0.0.1:#{port}#{base}health && break; sleep 0.5; done
            rm -f #{srv}/previous
            echo "rolled back; #{srv}/previous cleared ($PREVIOUS is current)"
          fi
          exit 1
        fi
        curl -fsS http://127.0.0.1:#{port}#{base}health; echo
        #{caddy_block_script(config, release_dir)}
        KEEP=$(readlink -f #{srv}/previous || true)
        ls -1dt #{srv}/releases/* | tail -n +6 | while read -r old; do [ "$old" = "$KEEP" ] || rm -rf "$old"; done
        rm -f /tmp/#{config["game"]}-release.tar.gz
      SH
    end

    # The origin speaks TLS 1.3 only: a TLS 1.2 handshake straight to it fails
    # and a TLS 1.3 one succeeds (Saga's probe).
    def self.origin_handshake_succeeds?(origin_ip, origin_name, version_flag)
      output, status = Open3.capture2e("openssl", "s_client", "-connect", "#{origin_ip}:443", "-servername", origin_name, version_flag, stdin_data: "")
      status.success? && output.include?("BEGIN CERTIFICATE")
    end
  end
end

if $PROGRAM_NAME == __FILE__
  AmberGameKit::Tooling.run_command_line do
    arguments = ARGV.dup
    game_root = AmberGameKit::Tooling.take_game_root(arguments)
    config = AmberGameKit::Tooling.read_json(File.join(game_root, "config", "deploy.json"))
    ssh = ["ssh", "-i", File.expand_path(config.fetch("ssh_key")), "-o", "BatchMode=yes", config.fetch("host")]
    if arguments.include?("--preflight")
      checks = ["set -uo pipefail", "failed=0",
                "systemctl is-enabled #{config["unit"]} >/dev/null 2>&1 && echo \"PASS  #{config["unit"]} enabled\" || echo \"NOTE  #{config["unit"]} will be installed\"",
                "readlink -f #{config["srv_dir"]}/current && echo 'PASS  current release present' || echo 'NOTE  first release'",
                "ufw status | grep -q '^Status: active' && echo 'PASS  ufw active' || { echo 'FAIL  ufw is not active'; failed=1; }",
                config["tls_port"] ? "[ -s #{config["origin_key"]} ] && echo 'PASS  origin key present' || { echo 'FAIL  origin key missing'; failed=1; }" : "true",
                "exit $failed"].join("\n")
      exec(*ssh, "bash", "-c", checks.shellescape)
    end
    is_dry_run = AmberGameKit::Tooling.take_flag?(arguments, "--dry-run")
    is_chrome_override_allowed = AmberGameKit::Tooling.take_flag?(arguments, "--allow-chrome-override")
    system("/usr/bin/ruby", File.join(__dir__, "verify_toolchain.rb"), "--game-root", game_root, "--linux-relay") or raise AmberGameKit::Tooling::Refusal, "toolchain check failed"
    commit = AmberGameKit::Tooling.git_head(game_root)
    AmberGameKit::Tooling::RefuseUnsafeRelease.new(game_root: game_root, config: config, kit_root: AmberGameKit::Tooling::KIT_ROOT,
                                                   commit: commit, is_dry_run: is_dry_run,
                                                   is_chrome_override_allowed: is_chrome_override_allowed).perform
    list_of_ranges = []
    if config["tls_port"]
      list_of_ranges = File.readlines(File.join(game_root, config.fetch("cloudflare_list"))).map(&:strip).reject { |line| line.empty? || line.start_with?("#") }
      list_of_ranges.each { |range| IPAddr.new(range) }
      raise AmberGameKit::Tooling::Refusal, "#{config["cloudflare_list"]} has no ranges" if list_of_ranges.empty?
      ca_root = File.join(game_root, config.fetch("origin_ca_root"))
      raise AmberGameKit::Tooling::Refusal, "#{ca_root} does not match its pinned sha256" unless Digest::SHA256.file(ca_root).hexdigest == config.fetch("origin_ca_root_sha256")
    end
    release = "#{Time.now.utc.strftime("%Y%m%d%H%M%S")}-#{commit[0, 7]}"
    stage = File.join(game_root, "build", "release")
    FileUtils.rm_rf(stage)
    FileUtils.mkdir_p([File.join(stage, "public"), File.join(stage, "deploy")])
    binary = File.join(game_root, config["binary"])
    FileUtils.cp(binary, File.join(stage, "relay")) if File.exist?(binary)
    FileUtils.cp_r(File.join(game_root, "relay", "config"), stage) if File.directory?(File.join(game_root, "relay", "config"))
    FileUtils.cp_r(File.join(game_root, "web") + "/.", File.join(stage, "public", config["base_path"].delete("/")))
    robots = File.join(game_root, "relay", "public", "robots.txt")
    FileUtils.cp(robots, File.join(stage, "public")) if File.exist?(robots)
    FileUtils.cp(File.join(game_root, "deploy", config["unit"]), File.join(stage, "deploy", config["unit"]))
    [config["caddy_block"], config["logrotate"], config["cloudflare_list"] && config["tls_port"] ? config["cloudflare_list"] : nil,
     config["tls_port"] ? config["origin_ca_root"] : nil].compact.each do |relative|
      target = relative == config["cloudflare_list"] ? "cloudflare_ips.txt" : File.basename(relative)
      FileUtils.cp(File.join(game_root, relative), File.join(stage, "deploy", target))
    end
    FileUtils.cp_r(File.join(game_root, "deploy", "fail2ban"), File.join(stage, "deploy")) if config["tls_port"]
    FileUtils.cp_r(File.join(game_root, "deploy", "#{config["unit"]}.d"), File.join(stage, "deploy")) if config["turn_dropin"]
    tarball = File.join(game_root, "build", "#{config["game"]}-#{release}.tar.gz")
    system("tar", "-C", stage, "-czf", tarball, ".") or raise AmberGameKit::Tooling::Refusal, "tar failed"
    tar_sha = Digest::SHA256.file(tarball).hexdigest
    puts "release #{release}  tarball sha256 #{tar_sha}"
    remote = AmberGameKit::Tooling.remote_deploy_script(config, release, tar_sha, list_of_ranges)
    if is_dry_run
      puts "---- remote script (not sent) ----", remote
      exit 0
    end
    system("scp", "-i", File.expand_path(config["ssh_key"]), "-o", "BatchMode=yes", tarball, "#{config["host"]}:/tmp/#{config["game"]}-release.tar.gz") or
      raise AmberGameKit::Tooling::Refusal, "upload failed"
    system(*ssh, "bash", "-c", remote.shellescape) or raise AmberGameKit::Tooling::Refusal, "remote deploy failed (rolled back to the previous release when there was one)"
    if config["origin_ip"]
      raise AmberGameKit::Tooling::Refusal, "the origin accepted a TLS 1.2 handshake" if AmberGameKit::Tooling.origin_handshake_succeeds?(config["origin_ip"], config["origin_name"], "-tls1_2")
      raise AmberGameKit::Tooling::Refusal, "the origin refused a TLS 1.3 handshake" unless AmberGameKit::Tooling.origin_handshake_succeeds?(config["origin_ip"], config["origin_name"], "-tls1_3")
      puts "origin TLS: 1.2 refused, 1.3 accepted"
    end
    wasm_url = config.fetch("public_url").chomp("/") + "/" + config["wasm"].sub(%r{\Aweb/}, "")
    live, status = Open3.capture2("curl", "-fsS", "--max-time", "30", "--tlsv1.3", "-A", AmberGameKit::Tooling::PUBLIC_USER_AGENT, wasm_url, binmode: true)
    local_sha = Digest::SHA256.file(File.join(game_root, config["wasm"])).hexdigest
    unless status.success? && Digest::SHA256.hexdigest(live) == local_sha
      raise AmberGameKit::Tooling::Refusal, "the live wasm at #{wasm_url} does not match #{config["wasm"]} (#{local_sha}); run rollback.rb release if players are affected"
    end
    puts "live wasm sha256 #{local_sha} verified at #{wasm_url}"
    puts "deployed #{release}: #{config["public_url"]}"
  end
end
