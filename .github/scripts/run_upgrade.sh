#!/bin/bash
# Upgrades a game made at v0.1.2 by following this release's upgrade notes
# (CHANGELOG.md, "Upgrading a game from 0.1.2 or earlier"), from an empty
# folder beside a kit checkout named amber_game_kit that has the v0.1.2 tag:
#
#   cd old_game && /bin/bash ../amber_game_kit/.github/scripts/run_upgrade.sh STEP
#
# STEP, in order:
#   make_old_game  the v0.1.2 sample game, pinned the way v0.1.2's guide step 3
#                  pins it, with both lockfiles, committed
#   upgrade        notes steps 1 to 6 (step 1's toolchain is guide step 2, run
#                  before this by run_guide.sh install)
#   build          notes step 7's rebuild: guide step 4
#   probe          the relay in production, as upgraded, then with
#                  production.yml as it was before notes step 3: HTTP/2 off on
#                  both listeners, the security headers, and the request head
#                  timeout in force only with step 3's settings
#   playtest       notes step 7's playtest: guide step 6
#
# Notes steps the sample game has nothing for: 4 (it has no deploy.json
# tls_port) and 6 (its page sends no final party copy on pagehide).
set -eo pipefail

kit="$(cd ../amber_game_kit && pwd)"
kit_commit="$(git -C "$kit" rev-parse HEAD)"
export kit_commit
tls_port=8443
plain_port=4300
authority="$HOME/.amber_game_kit/dev_certs/authority.crt"

note() {
  echo "$1"
  if [ -n "$GITHUB_STEP_SUMMARY" ]; then echo "- $1" >> "$GITHUB_STEP_SUMMARY"; fi
}

fail() {
  note "FAILED: $1"
  exit 1
}

# Prints the code block $2 (from 1) of the upgrade notes' step $1.
notes_block() {
  /usr/bin/ruby -e '
    notes = File.read(ARGV[0])[/^### Upgrading a game from 0\.1\.2 or earlier\n(.*?)(?=^##|\z)/m, 1].to_s
    step = notes.split(/^(?=\d+\. )/).find { |text| text.start_with?("#{ARGV[1]}. ") }.to_s
    found = step.scan(/^( *)```\w*\n(.*?)^\1```$/m)[ARGV[2].to_i - 1]
    abort("CHANGELOG.md has no code block #{ARGV[2]} in upgrade step #{ARGV[1]}") unless found
    print(found[1].gsub(/^#{found[0]}/, ""))
  ' "$kit/CHANGELOG.md" "$1" "$2"
}

# Starts the relay in production with its TLS listener, and stops it on exit.
start_relay() {
  set -m
  AMBER_ENV=production AMBER_SERVER_SECRET_KEY_BASE="$(openssl rand -hex 32)" \
    /usr/bin/ruby lib/amber_game_kit/tooling/local_tls_relay.rb --tls-port "$tls_port" --plain-port "$plain_port" > "build/relay_$1.log" 2>&1 &
  relay=$!
  set +m
  trap 'kill -TERM -- "-$relay" 2>/dev/null || true; wait "$relay" 2>/dev/null || true' EXIT
  curl --silent --show-error --fail --retry 30 --retry-delay 1 --retry-all-errors --output /dev/null \
    --cacert "$authority" "https://127.0.0.1:$tls_port/sample_game/health" || { cat "build/relay_$1.log"; fail "the relay did not start ($1)"; }
}

stop_relay() {
  kill -TERM -- "-$relay" 2>/dev/null || true
  wait "$relay" 2>/dev/null || true
  trap - EXIT
}

# Seconds until the relay closes a plain connection that sends nothing, or 20
# if it is still open then.
seconds_until_silent_connection_closes() {
  /usr/bin/ruby -rsocket -e '
    socket = TCPSocket.new("127.0.0.1", ARGV[0].to_i)
    started = Time.now
    closed = IO.select([socket], nil, nil, 20) && (socket.read_nonblock(1, exception: false).nil? rescue true)
    puts(closed ? (Time.now - started).round : 20)
  ' "$plain_port"
}

case "$1" in
  make_old_game)
    git -C "$kit" archive v0.1.2 sample_game | tar -x --strip-components 1
    old_kit_commit="$(git -C "$kit" rev-parse 'v0.1.2^{commit}')"
    KIT_COMMIT="$old_kit_commit" /usr/bin/ruby -i -pe 'sub(%r{^    path: \.\.(/\.\.)?$}, "    github: amberframework/amber_game_kit\n    commit: " + ENV.fetch("KIT_COMMIT"))' shard.yml relay/shard.yml
    rm shard.lock relay/shard.lock
    minecart install
    (cd relay && minecart install)
    printf '%s\n' lib/ build/ web/wasm/ web/kit/ relay/bin/ relay/lib/ .minecart/ '*.dwarf' > .gitignore
    git init --quiet
    git add .
    git commit --quiet -m "A game made at v0.1.2"
    note "v0.1.2 game: kit $old_kit_commit, Amber $(grep -o 'git.commit.[0-9a-f]*' relay/shard.lock | head -1)"
    ;;
  upgrade)
    # 1. The kit commit in both manifests, and the Amber commit of this
    # release's sample relay.
    amber_commit="$(/usr/bin/ruby -ryaml -e 'puts YAML.load_file(ARGV[0])["dependencies"]["amber"]["commit"]' "$kit/sample_game/relay/shard.yml")"
    old_kit_commit="$(git -C "$kit" rev-parse 'v0.1.2^{commit}')"
    old_amber_commit="$(/usr/bin/ruby -ryaml -e 'puts YAML.load_file("relay/shard.yml")["dependencies"]["amber"]["commit"]')"
    sed -i '' "s/commit: $old_kit_commit/commit: $kit_commit/" shard.yml relay/shard.yml
    sed -i '' "s/commit: $old_amber_commit.*/commit: $amber_commit/" relay/shard.yml
    KIT_COMMIT="$kit_commit" /usr/bin/ruby -ryaml -e '
      root, relay = YAML.load_file("shard.yml"), YAML.load_file("relay/shard.yml")
      ok = root["dependencies"]["amber_game_kit"]["commit"] == ENV["KIT_COMMIT"] && relay["dependencies"]["amber_game_kit"]["commit"] == ENV["KIT_COMMIT"]
      ok &&= relay["dependencies"]["amber"]["commit"] == ARGV[0]
      abort("the pins did not move: #{root["dependencies"]} #{relay["dependencies"]}") unless ok
    ' "$amber_commit"
    # 2.
    minecart install
    (cd relay && minecart install)
    git add shard.yml shard.lock relay/shard.yml relay/shard.lock
    git commit --quiet -m "Notes steps 1 and 2: kit $kit_commit, Amber $amber_commit"
    # 3. The block from the notes, merged into the sections of the same names.
    notes_block 3 1 > build_notes_step3.yml
    /usr/bin/ruby -ryaml -e '
      merge = lambda { |into, from| from.each { |key, value| into[key] = value.is_a?(Hash) && into[key].is_a?(Hash) ? merge.call(into[key], value) : value }; into }
      path = "relay/config/environments/production.yml"
      File.write(path, YAML.dump(merge.call(YAML.load_file(path), YAML.load_file(ARGV[0]))))
    ' build_notes_step3.yml
    rm build_notes_step3.yml
    # 5.
    /usr/bin/ruby -i -pe 'sub(/^(\s*)plug Amber::Pipe::Error\.new\n/) { "#{$&}#{$1}plug Amber::Pipe::SecurityHeaders.new\n" }' relay/config/routes.cr
    [ "$(grep -c 'plug Amber::Pipe::SecurityHeaders.new' relay/config/routes.cr)" = 2 ] || fail "notes step 5: two plugs expected in routes.cr"
    git add relay/config
    git commit --quiet -m "Notes steps 3 and 5: the relay's limits and the security headers"
    git show --stat HEAD | tail -3
    note "upgraded to kit $kit_commit and Amber $amber_commit by notes steps 1, 2, 3 and 5"
    ;;
  build)
    /bin/bash "$kit/.github/scripts/run_guide.sh" build
    # build_wasm.rb runs verify_toolchain.rb first, Amber pin included.
    note "notes step 7: page and relay rebuilt; the toolchain and Amber pin checks passed"
    ;;
  probe)
    mkdir -p build
    production=relay/config/environments/production.yml
    for config in upgraded before_step_3; do
      if [ "$config" = before_step_3 ]; then
        cp "$production" build/production.yml.upgraded
        git show HEAD~1:"$production" > "$production"
      fi
      start_relay "$config"
      tls_version="$(curl --silent --show-error --http2 --cacert "$authority" --output /dev/null --write-out '%{http_version}' "https://127.0.0.1:$tls_port/sample_game/health")"
      plain_version="$(curl --silent --http2-prior-knowledge --output /dev/null --write-out '%{http_version}' "http://127.0.0.1:$plain_port/sample_game/health" || true)"
      headers="$(curl --silent --show-error --head --cacert "$authority" "https://127.0.0.1:$tls_port/sample_game/")"
      head_seconds="$(seconds_until_silent_connection_closes)"
      stop_relay
      if [ "$config" = before_step_3 ]; then mv build/production.yml.upgraded "$production"; fi
      nosniff="$(grep -i -c '^x-content-type-options: nosniff' <<< "$headers" || true)"
      note "$config: TLS listener answered HTTP/$tls_version to a client offering h2; plain listener answered h2c prior knowledge with HTTP/${plain_version:-none}; X-Content-Type-Options nosniff: $nosniff; a silent connection closed after ${head_seconds} s (20 = still open)"
      if [ "$config" = upgraded ]; then
        [ "$tls_version" = 1.1 ] || fail "upgraded: the TLS listener negotiated HTTP/$tls_version"
        [ "$plain_version" != 2 ] || fail "upgraded: the plain listener took h2c"
        [ "$nosniff" = 1 ] || fail "upgraded: no security headers"
        [ "$head_seconds" -ge 9 ] && [ "$head_seconds" -le 13 ] || fail "upgraded: request_head_timeout_seconds 10 is not in force (${head_seconds} s)"
      else
        [ "$tls_version" = 2 ] || fail "before step 3: expected Amber's default HTTP/2, got HTTP/$tls_version"
        [ "$head_seconds" = 20 ] || fail "before step 3: expected no request head timeout, closed after ${head_seconds} s"
      fi
    done
    ;;
  playtest) /bin/bash "$kit/.github/scripts/run_guide.sh" budget ;;
  *) echo "unknown step: $1" >&2; exit 2 ;;
esac
