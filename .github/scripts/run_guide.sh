#!/bin/bash
# Runs docs/guide.md as a reader would, one step at a time, from an empty game
# folder beside a kit checkout named amber_game_kit:
#
#   cd my_game && /bin/bash ../amber_game_kit/.github/scripts/run_guide.sh STEP
#
# STEP: install, start, build, play, budget, mac_build, page_origin,
# coop_relay or mac_playtest, in that order. Every command a step runs is
# read from the guide's own code blocks, step 8's included (blocks 1 to 5 of
# section 8: build, Mac playtest, page origin check, local TLS relay, socket
# smoke). The script adds only waits, the hosted budget and the outcome notes.
#
# Differences from the guide:
# - Step 1 needs a published release, so kit_commit is the checkout's HEAD.
# - With GUIDE_RUNNER=hosted, step 6 uses the hosted runner's budget and one
#   rerun, as ci.yml does.
# - Step 7 and the key bindings are choices for the game's author; nothing runs.
# - Step 8's Mac playtest needs a screen session. On a hosted runner without one
#   it ends with a ::warning annotation, "Mac playtest not covered", and does
#   not fail; any failed stage, save or recording still fails.
set -eo pipefail

kit="$(cd ../amber_game_kit && pwd)"
kit_commit="$(git -C "$kit" rev-parse HEAD)"
export kit_commit

# Prints code block $2 (from 1) of the guide's section $1.
guide_block() {
  /usr/bin/ruby -e '
    section = File.read(ARGV[0]).split(/^(?=## )/).find { |text| text.start_with?("## #{ARGV[1]}. ") }
    # A block may sit in a list item, indented; its lines lose that indent.
    found = section.to_s.scan(/^( *)```sh\n(.*?)^\1```$/m)[ARGV[2].to_i - 1]
    abort("docs/guide.md has no code block #{ARGV[2]} in step #{ARGV[1]}") unless found
    print(found[1].gsub(/^#{found[0]}/, ""))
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
mac_build) run_block 8 1 ;;
page_origin) run_block 8 3 ;;
coop_relay)
  start_server /bin/bash -eo pipefail -c "$(guide_block 8 4)"
  wait_for --cacert "$HOME/.amber_game_kit/dev_certs/authority.crt" "https://127.0.0.1:8443/sample_game/health"
  run_block 8 5
  ;;
mac_playtest)
  # A Mac with no screen session cannot run it, and the Mac budget is set for
  # real hardware: on a hosted runner those two are noted as warnings and do
  # not fail. A failed stage, save or recording always fails.
  rm -rf build/mac_playtest
  status=0
  run_block 8 2 2>&1 | tee build/mac_playtest.log || status=$?
  if [ "$status" = 0 ]; then note "Mac playtest: passed"; exit; fi
  [ "$GUIDE_RUNNER" = hosted ] || exit "$status"
  if grep -q -E '^refused: (the console belongs to|no display is online)' build/mac_playtest.log; then
    note "Mac playtest: NOT COVERED, this runner cannot show a window"
    echo "::warning title=Mac playtest not covered::This runner cannot show a window, so guide step 8's Mac playtest did not run. Run it on a Mac with a screen session."
  elif /usr/bin/ruby -rjson -e 'misses = JSON.parse(File.read("build/mac_playtest/verdict.json"))["misses"]; exit(misses.any? && misses.all? { |miss| miss.start_with?("budget ") })'; then
    note "Mac playtest: every stage passed; SPEED NOT COVERED, the Mac budget missed on this virtual Mac"
    echo "::warning title=Mac playtest speed not covered::Every stage passed, but the Mac budget missed on this virtual Mac. Check its speed on real hardware."
  else
    note "Mac playtest: FAILED"
    exit "$status"
  fi
  ;;
*) echo "unknown step: $1" >&2; exit 2 ;;
esac
