#!/usr/bin/ruby
# Ships a game's relay and page files to its host, driven by config/deploy.json.
# The relay serves them on a plain listener behind Caddy and, when tls_port is
# set, on its own TLS 1.3 listener that Cloudflare reaches straight (open in
# ufw only to Cloudflare's ranges). Lifted from Quest's deploy, with Saga's
# Caddy-block management and TLS-version probe.
#
#   /usr/bin/ruby lib/amber_game_kit/tooling/deploy.rb --preflight   read-only checks on the host
#   /usr/bin/ruby lib/amber_game_kit/tooling/deploy.rb --dry-run     refusals, tarball, prints the remote script, uploads nothing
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
# - a missing relay binary (except --dry-run);
# - when caddy_block is set, a live site file (read over ssh, as --preflight
#   and --dry-run also do) whose routes for the game's base_path are not all
#   inside exactly one `# BEGIN/END amber-game-kit <game>` block holding a
#   reverse_proxy line for the base path, or one that maps the public path
#   (from public_url, when it differs) onto the base path:
#   `handle_path <public>/* { rewrite * <base_path>{path} reverse_proxy ... }`
#   (a site file with no block and no route is a first deploy, and the block
#   is added). The host script checks the same again
#   before it switches <srv>/current.
# When tls_port is set, the packed production.yml also lists public_url's
# origin under websockets.allowed_origins (allow_page_origin_on_relay.rb), so
# the page's browsers may open their socket on the TLS port.
# On the host it writes the rollback target (<srv>/previous) before it
# switches <srv>/current, and after the switch it fetches the live wasm from
# the public URL over TLS 1.3 (Ruby's Net::HTTP, so it works from a Mac) and
# verifies its sha256.
#
# config/deploy.json keys: game, host, ssh_key, plain_port, tls_port (or null),
# unit, srv_dir, service_user, base_path ("/my_game/"), public_url, wasm,
# binary, site_file, caddy_block (a file such as deploy/my_game.caddy, or
# null), origin_ip, origin_name, origin_key, origin_cert, origin_ca_root,
# origin_ca_root_sha256, cloudflare_list, ufw_comment, fail2ban_jail,
# access_log, logrotate, turn_dropin (true when deploy/<unit>.d/agentc-turn.conf ships).
require_relative "kit_tooling"
require_relative "build_web"
require_relative "allow_page_origin_on_relay"
require "fileutils"
require "ipaddr"
require "net/http"
require "openssl"
require "shellwords"
require "tmpdir"
require "uri"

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
        list_of_problems.concat(caddy_block_problems)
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

      # The game's caddy_block file, as the host script will install it, must
      # itself pass the route check every later deploy runs on the site file.
      def caddy_block_problems
        return [] unless @config["caddy_block"]
        path = File.join(@game_root, @config["caddy_block"])
        return ["missing #{path}"] unless File.exist?(path)
        finding = FindCaddyRouteBlockProblems.new(File.read(path), game: @config.fetch("game"), base_path: @config.fetch("base_path"),
                                                                   public_path: Tooling.public_path_mapped_onto_base_path(@config))
        return ["#{path} holds no amber-game-kit #{@config["game"]} block with a route"] if finding.first_deploy?
        finding.perform.map { |problem| "#{path}: #{problem}" }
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

    # Runs one shell command on the deploy host; answers [output, succeeded?].
    class RunCommandOnDeployHost
      def initialize(config)
        @list_of_ssh_words = ["ssh", "-i", File.expand_path(config.fetch("ssh_key")), "-o", "BatchMode=yes",
                              "-o", "ConnectTimeout=15", config.fetch("host")]
      end

      def run(remote_command)
        output, status = Open3.capture2e(*@list_of_ssh_words, remote_command)
        [output, status.success?]
      end
    end

    # A line of a Caddy site file that routes the game's path (kit issue #11
    # item 1; GK3 review 180b3ca NIT 5): a reverse_proxy, redir, handle,
    # handle_path, route, uri or rewrite on the path, a named matcher on it
    # (`@game path /game/*`), or a `path` line inside a matcher block. One
    # extended regular expression, with %<prefix>s the base path without its
    # last slash, read both here (Ruby) and by awk in the host script.
    CADDY_ROUTE_LINE_PATTERN = "^(reverse_proxy|redir|handle_path|handle|route|uri|rewrite|@[A-Za-z0-9_-]+[ \t]+path|path)[ \t]+%<prefix>s(/|[ \t]|$)".freeze
    BASE_PATH_PATTERN = %r{\A/[A-Za-z0-9_-]+/\z}.freeze

    def self.caddy_marker(game, side)
      "# #{side} amber-game-kit #{game}"
    end

    # The route pattern for *base_path* (and *public_path*, when players reach
    # the game at another path), refusing a path the pattern cannot carry as
    # it is.
    def self.caddy_route_line_pattern(base_path, public_path = nil)
      list_of_paths = [base_path, public_path].compact.uniq
      list_of_paths.each do |path|
        raise Refusal, "base_path #{path.inspect} must look like /my_game/" unless path =~ BASE_PATH_PATTERN
      end
      prefix = list_of_paths.map { |path| path.chomp("/") }.join("|")
      format(CADDY_ROUTE_LINE_PATTERN, prefix: list_of_paths.size > 1 ? "(#{prefix})" : prefix)
    end

    # The path of public_url when it differs from base_path (Pocket Rally:
    # players use /rally/, the relay serves /pocket_rally/), else nil.
    def self.public_path_mapped_onto_base_path(config)
      public_url = config["public_url"].to_s
      return nil if public_url.empty?
      path = parse_public_url(public_url).path.to_s
      path = "#{path}/" unless path.end_with?("/")
      return nil if path == "/" || path == config.fetch("base_path")
      raise Refusal, "public_url #{public_url} has a path #{path.inspect} the route check cannot carry; it must look like /my_game/" unless path =~ BASE_PATH_PATTERN
      path
    end

    def self.parse_public_url(public_url)
      URI.parse(public_url)
    rescue URI::InvalidURIError
      raise Refusal, "#{public_url.inspect} is not a page address such as https://games.example.com/my_game/"
    end

    # A `handle_path <public>/* {` line, and the `rewrite * <base_path>{path}`
    # line inside it that maps the public path onto the base path.
    def self.caddy_public_handle_pattern(public_path)
      "^handle_path[ \t]+#{public_path.chomp("/")}/[*][ \t]*[{]$"
    end

    def self.caddy_public_rewrite_pattern(base_path)
      "^rewrite[ \t]+[*][ \t]+#{base_path.chomp("/")}[{]path[}]$"
    end

    # The site file's routes for the game, as text: answers the problems
    # found, none when every route line of the game's paths sits in exactly
    # one `# BEGIN/END amber-game-kit <game>` block that holds a reverse_proxy
    # for the base path, or a `handle_path <public>/*` block that rewrites
    # onto the base path (`rewrite * <base_path>{path}`) and holds a reverse_proxy.
    # A site file with no block and no route of the game is the first deploy
    # (the host script adds the block); first_deploy? answers it.
    class FindCaddyRouteBlockProblems
      def initialize(site_text, game:, base_path:, public_path: nil)
        @list_of_lines = site_text.lines.map(&:strip)
        @begin_marker = Tooling.caddy_marker(game, "BEGIN")
        @end_marker = Tooling.caddy_marker(game, "END")
        @route_pattern = Regexp.new(Tooling.caddy_route_line_pattern(base_path, public_path))
        @base_route_pattern = Regexp.new(Tooling.caddy_route_line_pattern(base_path))
        @public_handle_pattern = public_path && Regexp.new(Tooling.caddy_public_handle_pattern(public_path))
        @public_rewrite_pattern = Regexp.new(Tooling.caddy_public_rewrite_pattern(base_path))
        @base_path = base_path
      end

      def first_deploy?
        indexes_of(@begin_marker).empty? && indexes_of(@end_marker).empty? && list_of_route_indexes.empty?
      end

      def perform
        return [] if first_deploy?
        list_of_begin_indexes = indexes_of(@begin_marker)
        list_of_end_indexes = indexes_of(@end_marker)
        unless list_of_begin_indexes.size == 1 && list_of_end_indexes.size == 1
          list_of_problems = ["it holds #{list_of_begin_indexes.size} `#{@begin_marker}` and #{list_of_end_indexes.size} `#{@end_marker}` lines; it must hold exactly one of each"]
          if list_of_begin_indexes.empty? && list_of_route_indexes.any?
            list_of_problems << "#{list_of_route_indexes.size} #{@base_path} route line(s) without their marker block"
          end
          return list_of_problems
        end
        first = list_of_begin_indexes.first
        last = list_of_end_indexes.first
        return ["`#{@end_marker}` comes before `#{@begin_marker}`"] unless first < last
        list_of_inside, list_of_outside = list_of_route_indexes.partition { |index| index > first && index < last }
        list_of_outside = (list_of_outside + list_of_matcher_use_indexes_outside(first, last)).uniq.sort
        list_of_problems = list_of_outside.map { |index| "line #{index + 1} routes #{@base_path} outside the marker block: #{@list_of_lines[index]}" }
        has_proxy = proxy_for_the_path_inside?(first, last) || public_path_mapped_inside?(first, last)
        unless list_of_inside.any? && has_proxy
          list_of_problems << "the marker block holds no #{@base_path} route with a reverse_proxy"
        end
        list_of_problems
      end

      private

      # A `handle_path <public>/* {` block whose own lines rewrite onto the
      # base path and hold a reverse_proxy.
      def public_path_mapped_inside?(first, last)
        public_handle_pattern = @public_handle_pattern
        return false unless public_handle_pattern
        depth = 0
        mapped_depth = 0
        has_rewrite = false
        has_proxy = false
        ((first + 1)...last).any? do |index|
          line = @list_of_lines[index]
          next false if line.start_with?("#")
          is_mapped = false
          if line.start_with?("}")
            is_mapped = has_rewrite && has_proxy if mapped_depth == depth && mapped_depth > 0
            mapped_depth = 0 if mapped_depth == depth
            depth -= 1
          end
          if mapped_depth > 0
            has_rewrite ||= line =~ @public_rewrite_pattern
            has_proxy ||= line.start_with?("reverse_proxy")
          end
          if line.end_with?("{")
            depth += 1
            if mapped_depth.zero? && line =~ public_handle_pattern
              mapped_depth = depth
              has_rewrite = false
              has_proxy = false
            end
          end
          is_mapped
        end
      end

      # A reverse_proxy that names the path itself or a named matcher for it
      # (`reverse_proxy @game ...`), or sits inside a { } block that a route
      # line for the path opened (`handle_path /game/* { reverse_proxy ... }`,
      # `handle @game { ... }`). Comment lines are skipped.
      def proxy_for_the_path_inside?(first, last)
        list_of_matcher_names = matcher_names_for_the_path(first, last)
        depth = 0
        route_block_depth = 0
        ((first + 1)...last).any? do |index|
          line = @list_of_lines[index]
          next false if line.start_with?("#")
          words = line.split(/[ \t]+/)
          is_route = line =~ @base_route_pattern || (LIST_OF_MATCHER_USING_DIRECTIVES.include?(words[0]) && list_of_matcher_names.include?(words[1]))
          if line.start_with?("}")
            route_block_depth = 0 if route_block_depth == depth
            depth -= 1
          end
          is_proxy = line.start_with?("reverse_proxy") && (is_route || route_block_depth > 0)
          if line.end_with?("{")
            depth += 1
            route_block_depth = depth if is_route && route_block_depth.zero?
          end
          is_proxy
        end
      end

      LIST_OF_MATCHER_USING_DIRECTIVES = %w[reverse_proxy handle handle_path route].freeze

      # Lines outside the block that name one of the block's matchers for the
      # path (`handle @game { respond 404 }`, `header @game ...`). The host
      # script replaces the block, matcher definition included, so such a
      # line would leave Caddy a dangling matcher after the switch (review of
      # PR #13, Q2).
      def list_of_matcher_use_indexes_outside(first, last)
        list_of_matcher_names = matcher_names_for_the_path(first, last)
        @list_of_lines.each_index.select do |index|
          next false if index >= first && index <= last
          words = @list_of_lines[index].split(/[ \t]+/)
          words[0].to_s =~ /\A[a-z_]+\z/ && list_of_matcher_names.include?(words[1])
        end
      end

      # The named matchers inside the block that match the path: `@game path
      # /game/*`, or `@game {` with a `path /game/*` line at the matcher
      # block's own depth. A `path` inside a nested block (`not { path ... }`)
      # does not make the matcher one for the path (review of PR #13, Q4).
      def matcher_names_for_the_path(first, last)
        pending_name = nil
        pending_depth = 0
        depth = 0
        ((first + 1)...last).each_with_object([]) do |index, list_of_names|
          line = @list_of_lines[index]
          next if line.start_with?("#")
          if line.start_with?("}")
            pending_name = nil if pending_name && depth == pending_depth
            depth -= 1
          elsif line =~ /\A(@[A-Za-z0-9_-]+)[ \t]+\{\z/
            depth += 1
            if pending_name.nil?
              pending_name = Regexp.last_match(1)
              pending_depth = depth
            end
          else
            if line =~ @base_route_pattern
              name = line[/\A@[A-Za-z0-9_-]+/]
              list_of_names << name if name
              list_of_names << pending_name if pending_name && depth == pending_depth && line.start_with?("path")
            end
            depth += 1 if line.end_with?("{")
          end
        end
      end

      def indexes_of(marker)
        @list_of_lines.each_index.select { |index| @list_of_lines[index] == marker }
      end

      def list_of_route_indexes
        @list_of_route_indexes ||= @list_of_lines.each_index.select { |index| @list_of_lines[index] =~ @route_pattern }
      end
    end

    # Reads the live site file over ssh before anything is packed or sent
    # (--preflight, --dry-run and a deploy), and refuses a route the host
    # script could not manage between the markers. perform answers the line
    # it printed.
    class CheckCaddyRouteBlockOnHost
      def initialize(config:, ssh_runner:, out: $stdout)
        @config = config
        @ssh_runner = ssh_runner
        @out = out
      end

      def perform
        site_file = @config.fetch("site_file")
        site_text, is_read = @ssh_runner.run("cat #{site_file.shellescape}")
        raise Refusal, "could not read #{site_file} on #{@config["host"]}: #{site_text.strip[0, 300]}" unless is_read
        finding = FindCaddyRouteBlockProblems.new(site_text, game: @config.fetch("game"), base_path: @config.fetch("base_path"),
                                                  public_path: Tooling.public_path_mapped_onto_base_path(@config))
        list_of_problems = finding.perform
        if list_of_problems.any?
          raise Refusal, "#{site_file}: " + list_of_problems.join("; ") +
                         " (wrap the live route in the markers by hand, with a backup, before deploying)"
        end
        line = if finding.first_deploy?
                 "NOTE  #{site_file} has no #{@config["game"]} route yet; the deploy adds its marker block"
               else
                 "PASS  #{site_file} holds the #{@config["game"]} route in exactly one marker block"
               end
        @out.puts(line)
        line
      end
    end

    # The host script's own route check, run before the switch: the same rules
    # as FindCaddyRouteBlockProblems, in awk. It stops the deploy while the
    # running release is still current.
    def self.caddy_route_check_script(config)
      return "" unless config["caddy_block"]
      game = config.fetch("game")
      base_path = config.fetch("base_path")
      public_path = public_path_mapped_onto_base_path(config)
      # With no public path, public_handle matches no line (a stripped line never starts with a tab).
      public_handle = public_path ? caddy_public_handle_pattern(public_path) : "^\t$"
      <<~SH
        awk -v begin_marker=#{caddy_marker(game, "BEGIN").shellescape} -v end_marker=#{caddy_marker(game, "END").shellescape} \\
          -v route=#{caddy_route_line_pattern(base_path, public_path).shellescape} -v base_route=#{caddy_route_line_pattern(base_path).shellescape} \\
          -v public_handle=#{public_handle.shellescape} -v public_rewrite=#{caddy_public_rewrite_pattern(base_path).shellescape} '
          function uses_matcher(text,  words) {
            split(text, words, /[ \\t]+/)
            return words[1] ~ /^(reverse_proxy|handle|handle_path|route)$/ && (words[2] in matcher_names)
          }
          function names_matcher(text,  words) {
            split(text, words, /[ \\t]+/)
            return words[1] ~ /^[a-z_]+$/ && (words[2] in matcher_names)
          }
          { line = $0; sub(/\\r$/, "", line); sub(/^[ \\t]+/, "", line); sub(/[ \\t]+$/, "", line) }
          # First pass: the named matchers in the block that match the path,
          # a `path` line counting only at the depth of its own matcher block.
          NR == FNR {
            if (line == begin_marker) in_block = 1
            else if (line == end_marker) in_block = 0
            else if (in_block && line !~ /^#/) {
              if (line ~ /^[}]/) { if (pending != "" && matcher_depth == pending_depth) pending = ""; matcher_depth-- }
              else if (line ~ /^@[A-Za-z0-9_-]+[ \\t]+[{]$/) {
                matcher_depth++
                if (pending == "") { pending = line; sub(/[ \\t].*/, "", pending); pending_depth = matcher_depth }
              }
              else {
                if (line ~ base_route) {
                  if (line ~ /^@/) { name = line; sub(/[ \\t].*/, "", name); matcher_names[name] = 1 }
                  else if (pending != "" && matcher_depth == pending_depth && line ~ /^path[ \\t]/) matcher_names[pending] = 1
                }
                if (line ~ /[{]$/) matcher_depth++
              }
            }
            next
          }
          line == begin_marker { begins++; inside = 1; next }
          line == end_marker { ends++; if (!inside) misplaced++; inside = 0; next }
          line ~ /^#/ { next }
          # A line outside the block that names a matcher of the block for the path.
          !inside && names_matcher(line) { outside++ }
          { for_path = (line ~ base_route || (inside && uses_matcher(line))) }
          inside && line ~ /^[}]/ {
            if (mapped_depth > 0 && mapped_depth == depth) { if (mapped_rewrite && mapped_proxy) mapped++; mapped_depth = 0 }
            if (route_depth == depth) route_depth = 0; depth--
          }
          inside && mapped_depth > 0 && line ~ public_rewrite { mapped_rewrite = 1 }
          inside && mapped_depth > 0 && line ~ /^reverse_proxy/ { mapped_proxy = 1 }
          inside && line ~ /^reverse_proxy/ && (for_path || route_depth > 0) { proxies++ }
          line ~ route { routes++; if (!inside || begins != 1) outside++; else inside_routes++ }
          inside && line ~ /[{]$/ {
            depth++; if (for_path && route_depth == 0) route_depth = depth
            if (mapped_depth == 0 && line ~ public_handle) { mapped_depth = depth; mapped_rewrite = 0; mapped_proxy = 0 }
          }
          END {
            if (begins == 0 && ends == 0 && routes == 0) exit 0
            if (begins != 1 || ends != 1 || misplaced > 0 || outside > 0 || inside_routes == 0 || (proxies == 0 && mapped == 0)) exit 1
          }' #{config.fetch("site_file").shellescape} #{config.fetch("site_file").shellescape} || {
          echo "#{config["site_file"]} does not hold the #{game} route in exactly one amber-game-kit #{game} marker block; stopping before any switch" >&2
          exit 1
        }
      SH
    end

    # The release's wasm as the public URL serves it, fetched over TLS 1.3
    # with Ruby's Net::HTTP (macOS /usr/bin/curl has no --tlsv1.3; kit issue
    # #11 item 2), must match the wasm that was packed. ca_file is for specs.
    class VerifyLiveWasmMatchesRelease
      # OpenSSL::SSL::TLS1_3_VERSION, which /usr/bin/ruby 2.6's openssl gem
      # does not define although its LibreSSL speaks TLS 1.3.
      TLS1_3_VERSION_NUMBER = 0x0304
      TIMEOUT_SECONDS = 30

      def initialize(url:, expected_sha256:, ca_file: nil)
        @url = url
        @expected_sha256 = expected_sha256
        @ca_file = ca_file
      end

      def perform
        live_sha256 = Digest::SHA256.hexdigest(fetch_body)
        unless live_sha256 == @expected_sha256
          raise Refusal, "the live wasm at #{@url} has sha256 #{live_sha256}, the release has #{@expected_sha256}"
        end
        live_sha256
      end

      private

      def fetch_body
        uri = URI(@url)
        raise Refusal, "#{@url} is not an https URL" unless uri.scheme == "https"
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = true
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.min_version = OpenSSL::SSL.const_defined?(:TLS1_3_VERSION) ? OpenSSL::SSL.const_get(:TLS1_3_VERSION) : TLS1_3_VERSION_NUMBER
        http.ca_file = @ca_file if @ca_file
        http.open_timeout = TIMEOUT_SECONDS
        http.read_timeout = TIMEOUT_SECONDS
        response = http.start { |connection| connection.get(uri.request_uri, "User-Agent" => PUBLIC_USER_AGENT) }
        raise Refusal, "#{@url} answered HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)
        response.body.to_s
      rescue OpenSSL::SSL::SSLError, SystemCallError, IOError, Timeout::Error, SocketError => error
        raise Refusal, "could not fetch #{@url} over TLS 1.3: #{error.class}: #{error.message[0, 200]}"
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

    # Copies the relay's config into the release. With a TLS port, the page
    # (public_url) and the direct socket have different origins, so the
    # release's production.yml allows the page's.
    def self.stage_relay_config(game_root, stage, config)
      relay_config = File.join(game_root, "relay", "config")
      FileUtils.cp_r(relay_config, stage) if File.directory?(relay_config)
      return unless config["tls_port"]
      AllowPageOriginOnRelay.new(environment_file: File.join(stage, "config", "environments", "production.yml"),
                                 page_url: config.fetch("public_url")).perform
    end

    # Runs stage_relay_config on a throwaway copy, so --preflight refuses the
    # public_url or production.yml a deploy would refuse.
    def self.check_page_origin_for_relay(game_root, config)
      return unless config["tls_port"]
      Dir.mktmpdir { |stage| stage_relay_config(game_root, stage, config) }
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
        #{caddy_route_check_script(config)}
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
      AmberGameKit::Tooling.check_page_origin_for_relay(game_root, config)
      is_route_ready = true
      if config["caddy_block"]
        begin
          AmberGameKit::Tooling::CheckCaddyRouteBlockOnHost.new(config: config, ssh_runner: AmberGameKit::Tooling::RunCommandOnDeployHost.new(config)).perform
        rescue AmberGameKit::Tooling::Refusal => refusal
          puts "FAIL  #{refusal.message}"
          is_route_ready = false
        end
      end
      checks = ["set -uo pipefail", "failed=0",
                "systemctl is-enabled #{config["unit"]} >/dev/null 2>&1 && echo \"PASS  #{config["unit"]} enabled\" || echo \"NOTE  #{config["unit"]} will be installed\"",
                "readlink -f #{config["srv_dir"]}/current && echo 'PASS  current release present' || echo 'NOTE  first release'",
                "ufw status | grep -q '^Status: active' && echo 'PASS  ufw active' || { echo 'FAIL  ufw is not active'; failed=1; }",
                config["tls_port"] ? "[ -s #{config["origin_key"]} ] && echo 'PASS  origin key present' || { echo 'FAIL  origin key missing'; failed=1; }" : "true",
                "exit $failed"].join("\n")
      is_host_ready = system(*ssh, "bash", "-c", checks.shellescape)
      exit(is_route_ready && is_host_ready ? 0 : 1)
    end
    is_dry_run = AmberGameKit::Tooling.take_flag?(arguments, "--dry-run")
    is_chrome_override_allowed = AmberGameKit::Tooling.take_flag?(arguments, "--allow-chrome-override")
    system("/usr/bin/ruby", File.join(__dir__, "verify_toolchain.rb"), "--game-root", game_root, "--linux-relay") or raise AmberGameKit::Tooling::Refusal, "toolchain check failed"
    commit = AmberGameKit::Tooling.git_head(game_root)
    AmberGameKit::Tooling::RefuseUnsafeRelease.new(game_root: game_root, config: config, kit_root: AmberGameKit::Tooling::KIT_ROOT,
                                                   commit: commit, is_dry_run: is_dry_run,
                                                   is_chrome_override_allowed: is_chrome_override_allowed).perform
    if config["caddy_block"]
      AmberGameKit::Tooling::CheckCaddyRouteBlockOnHost.new(config: config, ssh_runner: AmberGameKit::Tooling::RunCommandOnDeployHost.new(config)).perform
    end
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
    AmberGameKit::Tooling.stage_relay_config(game_root, stage, config)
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
    local_sha = Digest::SHA256.file(File.join(game_root, config["wasm"])).hexdigest
    begin
      AmberGameKit::Tooling::VerifyLiveWasmMatchesRelease.new(url: wasm_url, expected_sha256: local_sha).perform
    rescue AmberGameKit::Tooling::Refusal => refusal
      raise AmberGameKit::Tooling::Refusal, "#{refusal.message} (#{config["wasm"]}); run rollback.rb release if players are affected"
    end
    puts "live wasm sha256 #{local_sha} verified at #{wasm_url}"
    puts "deployed #{release}: #{config["public_url"]}"
  end
end
