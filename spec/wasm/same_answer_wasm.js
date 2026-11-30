// Runs the probe calls (spec/wasm/probe_calls.json) against the wasm probe
// with the same WASI shape the page uses and returns one answer per line.
// check_same_answer.rb evaluates this in headless Chrome.
async function runProbe(wasmBytes, listOfCalls) {
  class ProcessExit { constructor(code) { this.code = code; } }
  const memoryRef = { memory: null };
  const view = () => new DataView(memoryRef.memory.buffer);
  const wasi = {
    args_get: () => 0,
    args_sizes_get: (countPtr, sizePtr) => { view().setUint32(countPtr, 0, true); view().setUint32(sizePtr, 0, true); return 0; },
    environ_get: () => 0,
    environ_sizes_get: (countPtr, sizePtr) => { view().setUint32(countPtr, 0, true); view().setUint32(sizePtr, 0, true); return 0; },
    clock_time_get: (_id, _precision, outPtr) => { view().setBigUint64(outPtr, BigInt(Date.now()) * 1000000n, true); return 0; },
    fd_close: () => 0, fd_fdstat_get: () => 0, fd_fdstat_set_flags: () => 0, fd_prestat_get: () => 8, fd_prestat_dir_name: () => 28,
    fd_seek: () => 0, fd_read: () => 0, fd_pread: () => 0,
    fd_write: (_fd, iovs, count, writtenPtr) => {
      const dv = view();
      let total = 0;
      for (let i = 0; i < count; i++) total += dv.getUint32(iovs + i * 8 + 4, true);
      dv.setUint32(writtenPtr, total, true);
      return 0;
    },
    path_open: () => 76, poll_oneoff: () => 0,
    proc_exit: (code) => { throw new ProcessExit(code); },
    random_get: (ptr, len) => { crypto.getRandomValues(new Uint8Array(memoryRef.memory.buffer, ptr, len)); return 0; },
    sched_yield: () => 0,
  };
  const { instance } = await WebAssembly.instantiate(wasmBytes, { wasi_snapshot_preview1: wasi });
  const x = instance.exports;
  memoryRef.memory = x.memory;
  try { x._start(); } catch (error) { if (!(error instanceof ProcessExit)) throw error; }

  const encoder = new TextEncoder();
  const decoder = new TextDecoder();
  const writeInput = (text) => {
    const bytes = encoder.encode(text);
    new Uint8Array(x.memory.buffer, x.probe_input_buffer(), bytes.length).set(bytes);
    return bytes.length;
  };
  const answerText = (ptr) => decoder.decode(new Uint8Array(x.memory.buffer, ptr, x.probe_output_size()).slice());
  const crystalFloat = (value) => (Number.isInteger(value) ? value.toFixed(1) : String(value));

  const listOfLines = [];
  for (const call of listOfCalls) {
    const n = call.numbers || [];
    const text = call.text || "";
    let answer;
    switch (call.export_suffix) {
      case "new_world": answer = String(x.probe_new_world()); break;
      case "advance": answer = String(x.probe_advance(n[0])); break;
      case "apply": answer = answerText(x.probe_apply(writeInput(text))); break;
      case "world_json": answer = answerText(x.probe_world_json()); break;
      case "load_world": answer = String(x.probe_load_world(writeInput(text))); break;
      case "step": {
        const slots = new Float64Array(x.memory.buffer, x.probe_step(n[0], n[1], n[2], n[3], n[4]), 8);
        answer = "[" + Array.from(slots, crystalFloat).join(",") + "]";
        break;
      }
      case "route": answer = answerText(x.probe_route(n[0], n[1], n[2], n[3], n[4])); break;
      case "action_manifest": answer = answerText(x.probe_action_manifest()); break;
      case "compare_copies": answer = answerText(x.probe_compare_copies(writeInput(text))); break;
      case "export_names": answer = answerText(x.probe_export_names()).replaceAll("\n", ","); break;
      default: answer = `unknown export ${call.export_suffix}`;
    }
    listOfLines.push(`${call.export_suffix} ${answer}`);
  }
  return listOfLines;
}
