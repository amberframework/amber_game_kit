require_relative "spec_helper"
require_relative "../merge_gate"

describe "merge_gate" do
  include ToolingSpecHelper

  COMMIT_UNDER_GATE = ("9" * 40).freeze

  before do
    @dir = Dir.mktmpdir
    @game = File.join(@dir, "game")
    @kit = File.join(@game, "lib", "amber_game_kit")
    FileUtils.mkdir_p(@kit)
    @list_of_calls = []
  end

  after { FileUtils.rm_rf(@dir) }

  # Every tool succeeds; the soak dispatch leaves a passing summary behind.
  def runner(soak_summary: { "summary" => true, "passed" => true, "minutes" => 60 })
    lambda do |words, chdir|
      @list_of_calls << [words, chdir]
      if words.first == "cluster-pool"
        evidence = words[words.index("--result") + 1]
        write_file(File.join(chdir, evidence, "soak.jsonl"), "{\"run\":true}\n#{JSON.generate(soak_summary)}\n")
      elsif words.any? { |word| word.end_with?("playtest.rb") }
        write_file(File.join(chdir, "build", "playtest", "#{words[words.index("--run") + 1]}.json"), "{}")
      end
      true
    end
  end

  def gate(env: {}, is_chrome_override_allowed: false, **options)
    AmberGameKit::Tooling::PassMergeGate.new(game_root: @game, kit_root: @kit, commit: COMMIT_UNDER_GATE,
                                             config: { "game" => "sample", "list_of_playtest_steps" => ["tooling/steps.rb"] },
                                             runner: runner(**options), output: StringIO.new, env: env,
                                             is_chrome_override_allowed: is_chrome_override_allowed).perform
  end

  def written_receipt
    JSON.parse(File.read(File.join(@game, "build", "merge_gate", "#{COMMIT_UNDER_GATE}.json")))
  end

  it "records no Chrome override in the receipt when AMBER_GAME_KIT_CHROME is unset" do
    gate
    assert written_receipt.key?("chrome_override")
    assert_nil written_receipt["chrome_override"]
  end

  it "refuses AMBER_GAME_KIT_CHROME without --allow-chrome-override, before running anything or writing a receipt" do
    message = assert_raises(AmberGameKit::Tooling::Refusal) { gate(env: { "AMBER_GAME_KIT_CHROME" => "/opt/other/chrome" }) }.message
    assert_match(%r{AMBER_GAME_KIT_CHROME=/opt/other/chrome is set; .*--allow-chrome-override}, message)
    assert_empty @list_of_calls
    refute File.exist?(File.join(@game, "build", "merge_gate", "#{COMMIT_UNDER_GATE}.json"))
  end

  it "records an allowed Chrome override in the receipt" do
    result = gate(env: { "AMBER_GAME_KIT_CHROME" => "/opt/other/chrome" }, is_chrome_override_allowed: true)
    assert_equal "/opt/other/chrome", result.receipt["chrome_override"]
    assert_equal "/opt/other/chrome", written_receipt["chrome_override"]
  end

  it "runs the toolchain check, the 3-minute playtest, the budget check and the 60-minute soak on m4-mini-02, then writes the receipt" do
    result = gate
    assert result.receipt["passed"], JSON.pretty_generate(result.receipt)
    receipt = JSON.parse(File.read(File.join(@game, "build", "merge_gate", "#{COMMIT_UNDER_GATE}.json")))
    assert_equal COMMIT_UNDER_GATE, receipt["commit"]
    tools = @list_of_calls.map { |(words, _)| words.find { |word| word.end_with?(".rb") } }
    assert_equal %w[lib/amber_game_kit/tooling/verify_toolchain.rb lib/amber_game_kit/tooling/playtest.rb
                    lib/amber_game_kit/tooling/budget_check.rb lib/amber_game_kit/tooling/tap_soak.rb], tools
    playtest = @list_of_calls[1].first
    assert_equal "3", playtest[playtest.index("--minutes") + 1]
    dispatch = @list_of_calls.last.first
    assert_equal "m4-mini-02", dispatch[dispatch.index("--on") + 1]
    assert_equal "60", dispatch[dispatch.index("--minutes") + 1]
  end

  it "fails the receipt when the soak did not pass" do
    refute gate(soak_summary: { "summary" => true, "passed" => false, "minutes" => 60 }).receipt["passed"]
    refute gate(soak_summary: { "summary" => true, "passed" => true, "minutes" => 3 }).receipt["passed"]
  end
end
