#!/usr/bin/ruby
# Checks that the bridge probe gives the same answers natively and in wasm:
# runs spec/wasm/probe_calls.json through the native build and through the
# wasm build in headless Chrome, and compares the lines. Needs
# build/bridge_probe.wasm (see the GK2 report for the build command).
require "open3"
require "base64"
require "json"
require_relative "../../tooling/chrome_pipe"

ROOT = File.expand_path("../..", __dir__)
CALLS = File.join(ROOT, "spec", "wasm", "probe_calls.json")
WASM = File.join(ROOT, "build", "bridge_probe.wasm")
NATIVE = File.join(ROOT, "build", "same_answer_native")

abort("missing #{WASM}; build the probe first") unless File.exist?(WASM)
system("crystal-alpha", "build", File.join(ROOT, "spec", "wasm", "same_answer_native.cr"), "-o", NATIVE) or abort("native build failed")
native_output, native_status = Open3.capture2(NATIVE, CALLS)
abort("native run failed") unless native_status.success?

chrome = ChromePipe.new(label: "same-answer")
begin
  chrome.navigate("about:blank")
  expression = <<~JS
    (async () => {
      #{File.read(File.join(ROOT, "spec", "wasm", "same_answer_wasm.js"))}
      const wasmBytes = Uint8Array.from(atob(#{JSON.generate(Base64.strict_encode64(File.binread(WASM)))}), (c) => c.charCodeAt(0));
      return (await runProbe(wasmBytes, #{File.read(CALLS)})).join("\\n") + "\\n";
    })()
  JS
  wasm_output = chrome.eval(expression)
ensure
  chrome.close
end

native_lines = native_output.lines
wasm_lines = wasm_output.lines
differences = native_lines.zip(wasm_lines).reject { |native_line, wasm_line| native_line == wasm_line }
if native_lines.size != wasm_lines.size || !differences.empty?
  differences.each { |native_line, wasm_line| puts "native: #{native_line}  wasm:   #{wasm_line}" }
  abort("native and wasm answers differ (#{native_lines.size} vs #{wasm_lines.size} lines)")
end
puts native_lines
puts "same answers natively and in wasm: #{native_lines.size} calls"
