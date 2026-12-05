# The sample relay with `RecordCollectorActivity` running, for measurement
# builds. Build it from sample_game/relay (so its lib/ resolves):
#
#   crystal-alpha build --release -Dwithout_mt ../../tooling/relay_load/relay_with_collector_record.cr -o relay
#   RELAY_COLLECTOR_RECORD=/tmp/collector.jsonl ./relay
require "json"
require "./record_collector_activity"

if record_path = ENV["RELAY_COLLECTOR_RECORD"]?
  RelayLoad::RecordCollectorActivity.new(record_path).perform
end

require "../../sample_game/relay/src/relay"
