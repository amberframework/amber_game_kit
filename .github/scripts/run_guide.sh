#!/bin/bash
# Runs docs/guide.md as a reader would, one step at a time, from an empty game
# folder beside a kit checkout named amber_game_kit:
#
#   cd my_game && /bin/bash ../amber_game_kit/.github/scripts/run_guide.sh STEP
#
# STEP: install, start, build, play, budget, mac_build, page_origin,
# coop_relay or mac_playtest, in that order. Commands in the guide's code
# blocks are read from the guide itself.
#
# Differences from the guide:
# - Step 1 needs a published release, so kit_commit is the checkout's HEAD.
# - With GUIDE_RUNNER=hosted, step 6 uses the hosted runner's budget and one
#   rerun, as ci.yml does.
# - Step 7 and the key bindings are choices for the game's author; nothing runs.
set -eo pipefail

kit="$(cd ../amber_game_kit && pwd)"
kit_commit="$(git -C "$kit" rev-parse HEAD)"
export kit_commit
tools=lib/amber_game_kit/tooling
tls_port="${GUIDE_TLS_PORT:-8443}"

# Prints code block $2 (from 1) of the guide's section $1.
guide_block() {
  /usr/bin/ruby -e '
    section = File.read(ARGV[0]).split(/^(?=## )/).find { |text| text.start_with?("## #{ARGV[1]}. ") }
    block = section.to_s.scan(/^```sh\n(.*?)^```$/m).flatten[ARGV[2].to_i - 1]
    block ? print(block) : abort("docs/guide.md has no code block #{ARGV[2]} in step #{ARGV[1]}")
  ' "$kit/docs/guide.md" "$1" "$2"
}

run_block() {
  local block
  block="$(guide_block "$1" "$2")"
  printf '%s\n' "--- guide step $1, block $2" "$block" "---"
  /bin/bash -eo pipefail -c "$block"
}

# Starts "$@" in its own process group and stops the group when the step ends.
start_server() {
  set -m
  "$@" &
  server=$!
  set +m
  trap 'kill -TERM -- "-$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true' EXIT
}

wait_for() {
  curl --silent --show-error --fail --retry 30 --retry-delay 1 --retry-all-errors --output /dev/null "$@"
}

note() {
  echo "$1"
  if [ -n "$GITHUB_STEP_SUMMARY" ]; then echo "- $1" >> "$GITHUB_STEP_SUMMARY"; fi
}

case "$1" in
  install) run_block 2 1 ;;
  start) run_block 3 1; run_block 3 2; run_block 3 3 ;;
  build) run_block 4 1 ;;
  play)
    start_server /bin/bash -c "$(guide_block 5 1)"
    wait_for http://127.0.0.1:4232/sample_game/
    echo "the relay serves the game's page"
    ;;
  budget)
    if [ "$GUIDE_RUNNER" != hosted ]; then run_block 6 1; exit; fi
    block="$(guide_block 6 1)"
    hosted="${block/--runner local/--runner hosted}"
    hosted="${hosted/first.json/first.json --runner hosted}"
    [ "$(grep -c -- '--runner hosted' <<< "$hosted")" = 2 ] || { echo "step 6 changed: both commands need --runner hosted"; exit 1; }
    /bin/bash -eo pipefail -c "$hosted" && exit
    echo "::warning title=Guide step 6 missed once::Running it again, as ci.yml does."
    /bin/bash -eo pipefail -c "$hosted"
    ;;
  mac_build) /usr/bin/ruby $tools/build_mac_app.rb --unsigned ;;
  page_origin)
    /usr/bin/ruby $tools/fetch_wasm_toolchain.rb --chrome --chrome-headless-shell
    /usr/bin/ruby $tools/web_socket_transport_check.rb --game-root . --out build/transport --run production_tls_route
    ;;
  coop_relay)
    mkdir -p "$kit/build"
    for source in game_shell.m game_shell_relay.m game_shell_relay_table.c; do
      case "$source" in *.m) language=-fobjc-arc ;; *) language=-std=c11 ;; esac
      clang "$language" -O2 -arch arm64 -mmacosx-version-min=26.0 -c "$kit/mac/native/$source" -o "$kit/build/${source%.*}.o"
    done
    (cd "$kit" && MACOSX_DEPLOYMENT_TARGET=26.0 crystal-alpha build spec/mac/live/relay_socket_smoke.cr -Dwithout_mt -o build/relay_socket_smoke_cr \
      --link-flags "$kit/build/game_shell.o $kit/build/game_shell_relay.o $kit/build/game_shell_relay_table.o")
    start_server /usr/bin/ruby $tools/local_tls_relay.rb --tls-port "$tls_port" --plain-port 4300
    wait_for --cacert "$HOME/.amber_game_kit/dev_certs/authority.crt" "https://127.0.0.1:$tls_port/sample_game/health"
    relay_url="wss://127.0.0.1:$tls_port/sample_game/ws"
    "$kit/build/relay_socket_smoke_cr" "$relay_url" --playtest --relay-trust-anchor "$HOME/.amber_game_kit/dev_certs/authority.crt"
    "$kit/build/relay_socket_smoke_cr" "$relay_url" --expect-refused
    ;;
  mac_playtest)
    # A Mac with no screen session cannot run it, and the Mac budget is set for
    # real hardware: on a hosted runner those two are noted and do not fail.
    # A failed stage, save or recording always fails.
    rm -rf build/mac_playtest
    status=0
    /usr/bin/ruby $tools/mac_playtest.rb "build/mac/Sample Game.app" 2>&1 | tee build/mac_playtest.log || status=$?
    if [ "$status" = 0 ]; then note "Mac playtest: passed"; exit; fi
    [ "$GUIDE_RUNNER" = hosted ] || exit "$status"
    if grep -q -E '^refused: (the console belongs to|no display is online)' build/mac_playtest.log; then
      note "Mac playtest: NOT COVERED, this runner cannot show a window"
    elif /usr/bin/ruby -rjson -e 'misses = JSON.parse(File.read("build/mac_playtest/verdict.json"))["misses"]; exit(misses.any? && misses.all? { |miss| miss.start_with?("budget ") })'; then
      note "Mac playtest: every stage passed; SPEED NOT COVERED, the Mac budget missed on this virtual Mac"
    else
      note "Mac playtest: FAILED"
      exit "$status"
    fi
    ;;
  *) echo "unknown step: $1" >&2; exit 2 ;;
esac
