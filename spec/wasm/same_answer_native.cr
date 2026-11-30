# Runs spec/wasm/probe_calls.json against the probe compiled natively and
# prints one answer per line; same_answer_wasm.mjs prints the same lines from
# the wasm build, and check_same_answer.rb compares them.
require "./bridge_probe_wasm"

struct ProbeCall
  include JSON::Serializable

  getter export_suffix : String
  getter text : String = ""
  getter numbers : Array(Float64) = [] of Float64
end

private def write_input(text : String) : Int32
  AmberGameKit::Bridge::PROBE_RULES_HOST.input_buffer.write(text)
end

private def answer_text(pointer : UInt8*) : String
  String.new(pointer, probe_output_size)
end

private def answer_for(call : ProbeCall) : String
  numbers = call.numbers
  case call.export_suffix
  when "new_world"       then probe_new_world.to_s
  when "advance"         then probe_advance(numbers[0]).to_s
  when "apply"           then answer_text(probe_apply(write_input(call.text)))
  when "world_json"      then answer_text(probe_world_json)
  when "load_world"      then probe_load_world(write_input(call.text)).to_s
  when "step"            then Slice.new(probe_step(numbers[0].to_i, numbers[1], numbers[2], numbers[3], numbers[4]), 8).to_a.to_json
  when "route"           then answer_text(probe_route(numbers[0].to_i, numbers[1], numbers[2], numbers[3].to_i, numbers[4].to_i))
  when "action_manifest" then answer_text(probe_action_manifest)
  when "compare_copies"  then answer_text(probe_compare_copies(write_input(call.text)))
  when "export_names"    then answer_text(probe_export_names).gsub('\n', ',')
  else                        "unknown export #{call.export_suffix}"
  end
end

Array(ProbeCall).from_json(File.read(ARGV[0])).each do |call|
  STDOUT.puts "#{call.export_suffix} #{answer_for(call)}"
end
