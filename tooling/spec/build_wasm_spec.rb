require_relative "spec_helper"
require_relative "../build_wasm"

describe "build_wasm" do
  include ToolingSpecHelper

  WASM_OPT_WITH_SPILL = "wasm-opt build/x.wasm -o build/x.wasm --asyncify --spill-pointers -O3\n".freeze
  WASM_OPT_WITHOUT_SPILL = "wasm-opt build/x.wasm -o build/x.wasm --asyncify -O3\n".freeze

  before do
    @dir = Dir.mktmpdir
    @entry = write_file(File.join(@dir, "src", "sample_wasm.cr"), "# rules\n")
    @out = File.join(@dir, "web", "wasm", "sample.wasm")
    @toolchain = File.join(@dir, "toolchain")
    @list_of_commands = []
  end

  after { FileUtils.rm_rf(@dir) }

  # A fake crystal-alpha: the build writes the wasm and prints verbose_output.
  def runner(verbose_output, is_build_ok: true, host_output: "sample_advance\nsample_input_buffer\n", is_host_ok: true)
    lambda do |env, words|
      @list_of_commands << [env, words]
      if words.include?("run") && words.last.end_with?("print_export_names.cr")
        [host_output, is_host_ok]
      elsif words.include?("build")
        write_file(@out, "\0asm")
        ["crystal-alpha build ... --verbose\n#{verbose_output}", is_build_ok]
      else
        ["after-build ran\n", true]
      end
    end
  end

  def build(verbose_output, **options)
    AmberGameKit::Tooling::BuildWasmWithSpillGuard.new(game_root: @dir, entry: @entry, out: @out, toolchain_dir: @toolchain,
                                                       runner: runner(verbose_output, **options), output: StringIO.new).perform
  end

  it "keeps the wasm when the verbose wasm-opt line carries --spill-pointers" do
    result = build(WASM_OPT_WITH_SPILL)
    assert File.exist?(@out)
    assert_equal %w[sample_advance sample_input_buffer], result.list_of_export_names
    build_words = @list_of_commands.map(&:last).find { |words| words.include?("build") }
    assert_includes build_words, "--link-flags=--export=sample_advance --export=sample_input_buffer"
    assert_includes build_words, "-Dwithout_mt"
  end

  it "refuses and deletes the wasm when wasm-opt ran without --spill-pointers" do
    error = assert_raises(AmberGameKit::Tooling::Refusal) { build(WASM_OPT_WITHOUT_SPILL) }
    assert_match(/without --spill-pointers/, error.message)
    refute File.exist?(@out)
  end

  it "refuses and deletes the wasm when no wasm-opt line was printed" do
    assert_raises(AmberGameKit::Tooling::Refusal) { build("") }
    refute File.exist?(@out)
  end

  it "deletes a failed build's output" do
    error = assert_raises(AmberGameKit::Tooling::Refusal) { build(WASM_OPT_WITH_SPILL, is_build_ok: false) }
    assert_match(/wasm build failed/, error.message)
    refute File.exist?(@out)
  end

  it "builds with WASI_SDK_PATH and CRYSTAL_LIBRARY_PATH from the toolchain directory only" do
    build(WASM_OPT_WITH_SPILL)
    env = @list_of_commands.first.first
    assert_equal File.join(@toolchain, "wasi-sdk"), env["WASI_SDK_PATH"]
    assert_equal File.join(@toolchain, "wasm32-wasi-libs"), env["CRYSTAL_LIBRARY_PATH"]
  end

  it "reads build/export_names.txt when the host program cannot build" do
    write_file(File.join(@dir, "build", "export_names.txt"), "sample_route\nsample_step\n")
    result = build(WASM_OPT_WITH_SPILL, is_host_ok: false)
    assert_equal %w[sample_route sample_step], result.list_of_export_names
  end

  it "refuses a build with no export names at all" do
    assert_raises(AmberGameKit::Tooling::Refusal) { build(WASM_OPT_WITH_SPILL, is_host_ok: false) }
  end

  it "answers the spill guard from a verbose line" do
    assert AmberGameKit::Tooling.spill_pointers_in?("x\n#{WASM_OPT_WITH_SPILL}")
    refute AmberGameKit::Tooling.spill_pointers_in?(WASM_OPT_WITHOUT_SPILL)
  end
end
