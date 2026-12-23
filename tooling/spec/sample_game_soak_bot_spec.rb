require_relative "spec_helper"
require_relative "../tap_soak"
require_relative "../../sample_game/tooling/soak_bot"

describe "the sample game's room floor for the soak" do
  include ToolingSpecHelper

  before { @floor = SampleGameRoomFloor.new }

  it "is the room the rules and the page use, walked with the kit's feet box" do
    ["src/sample_game/room.cr", "web/js/sample_game.js"].each do |path|
      source = File.read(File.join(kit_root, "sample_game", path))
      assert_equal SampleGameRoomFloor::LIST_OF_ROWS, source.scan(/"([#.S]{12})"/).flatten, path
    end
    assert_match(/TILE_SIZE = #{SampleGameRoomFloor::TILE}$/, File.read(File.join(kit_root, "sample_game/src/sample_game/room.cr")))
    assert_includes File.read(File.join(kit_root, "src/amber_game_kit/movement/feet_box.cr")),
                    "half_width : Float64 = #{SampleGameRoomFloor::FEET_HALF_WIDTH}, top : Float64 = #{SampleGameRoomFloor::FEET_TOP}, bottom : Float64 = #{SampleGameRoomFloor::FEET_BOTTOM}"
  end

  it "covers the check's hold at the game's walking speed, with a slow frame to spare" do
    walk_speed = File.read(File.join(kit_root, "sample_game/web/game_config.js"))[/walkSpeed: (\d+)/, 1].to_i
    longest_frame_seconds = 0.1
    assert_operator SampleGameSoakBot::OPEN_WORLD_PX_NEEDED, :>=, walk_speed * (SampleGameSoakBot::MOVE_HOLD_SECONDS + longest_frame_seconds)
  end

  it "stops the feet at the walls and one step short of them" do
    assert @floor.feet_fit?(59.0, 56.0)
    refute @floor.feet_fit?(59.1, 56.0)
    assert @floor.feet_fit?(133.0, 56.0)
    refute @floor.feet_fit?(132.9, 56.0)
    assert @floor.feet_fit?(96.0, 45.0)
    refute @floor.feet_fit?(96.0, 45.1)
    assert @floor.feet_fit?(96.0, 68.0)
    refute @floor.feet_fit?(96.0, 67.9)
  end

  it "measures the open floor and names the wall that ends it" do
    assert_equal 2, @floor.open_distance(56.3, 47.3, "ArrowRight")
    assert_equal [4, 3], @floor.wall_ahead(56.3, 47.3, "ArrowRight")
    assert_equal 0, @floor.open_distance(96.0, 56.0, "ArrowLeft")
  end

  it "has an arrow open for the whole hold from every spot a walker can stand on" do
    list_of_spots = (16..176).step(2).to_a.product((16..144).step(2).to_a).flat_map { |x, y| [[x, y], [x + 0.93, y + 0.93]] }
    list_of_spots = list_of_spots.select { |x, y| @floor.feet_fit?(x, y) }
    assert_operator list_of_spots.size, :>, 5000
    list_of_tight_spots = list_of_spots.reject { |x, y| @floor.open_distance(x, y, @floor.most_open_arrow(x, y)) >= SampleGameSoakBot::OPEN_WORLD_PX_NEEDED }
    assert_empty list_of_tight_spots
  end
end

describe "the sample game soak's move check" do
  # A page whose walker follows the room's walls, one frame at a time. fault:
  # :deaf hears no key, :no_frames draws nothing, :wedged takes each step back,
  # :reloads loads the page anew during the hold.
  class FakeWalkerPhone
    FRAMES_PER_HOLD = 24
    STRIDE = 64 / 60.0
    attr_reader :list_of_arrows

    def initialize(x, y, fault: nil, list_of_route_steps: [], walks_px: nil, feet_after_reload: nil)
      @feet_after_reload = feet_after_reload
      @feet = x && { "x" => x, "y" => y }
      @fault = fault
      @list_of_route_steps = list_of_route_steps
      @walks_px = walks_px
      @frames = 0
      @list_of_arrows = []
      @floor = SampleGameRoomFloor.new
    end

    def eval(expression)
      case expression
      when "sampleGame.feet" then @feet && @feet.dup
      when "window.soakFrameCount" then @frames
      when SampleGameSoakBot::FRAME_COUNTER_SCRIPT then nil
      else raise "unexpected #{expression}"
      end
    end

    # A walk an earlier tap started goes on while no key is held.
    def wait
      step = @list_of_route_steps.shift
      @feet = { "x" => @feet["x"] + step[0], "y" => @feet["y"] + step[1] } if step
    end

    def hold_key(arrow, _key_name, seconds)
      raise "held #{seconds} s" unless seconds == 0.4
      @list_of_arrows << arrow
      return if @fault == :no_frames
      return (@feet, @frames = @feet_after_reload, nil) if @fault == :reloads
      @frames += FRAMES_PER_HOLD
      return if @fault
      step_x, step_y = SampleGameRoomFloor::STEP_BY_ARROW.fetch(arrow)
      return @feet = { "x" => @feet["x"] + step_x * @walks_px, "y" => @feet["y"] + step_y * @walks_px } if @walks_px
      FRAMES_PER_HOLD.times do
        x = @feet["x"] + step_x * STRIDE
        y = @feet["y"] + step_y * STRIDE
        @feet = { "x" => x, "y" => y } if @floor.feet_fit?(x, y)
      end
    end
  end

  class UnhurriedSoakBot < SampleGameSoakBot
    private

    def pause(_seconds)
      phone.wait
    end
  end

  SpecSoak = Struct.new(:phone)

  SPOT_BY_NAME = {
    "left of the short wall" => [58.4, 47.3], "right of the short wall" => [133.8, 56.0],
    "above the short wall" => [96.0, 45.0], "below the short wall" => [96.0, 68.0],
    "the short wall's top left corner" => [59.0, 45.0], "the short wall's bottom right corner" => [133.0, 68.0],
    "the room's top left corner" => [21.0, 20.0], "the room's top right corner" => [171.0, 20.0],
    "the room's bottom left corner" => [21.0, 141.0], "the room's bottom right corner" => [171.0, 141.0],
    "open floor" => [96.0, 100.0],
  }.freeze

  def check(phone)
    UnhurriedSoakBot.new(SpecSoak.new(phone)).check_move
  end

  SPOT_BY_NAME.each do |name, (x, y)|
    it "passes a walker that walks from #{name}" do
      move = check(FakeWalkerPhone.new(x, y))
      assert move["ok"], move.inspect
      assert_equal 25.6, move["moved_world_px"]
    end

    it "fails a stuck walker at #{name}" do
      %i[deaf wedged no_frames].each { |fault| refute check(FakeWalkerPhone.new(x, y, fault: fault))["ok"], fault }
    end
  end

  it "says where a stuck walker stood, which way it was sent, the wall ahead and the frames drawn" do
    move = check(FakeWalkerPhone.new(58.4, 47.3, fault: :deaf))
    assert_equal "the walker moved 0.0 world px on a 0.4 s ArrowDown with 93 px open ahead", move["reason"]
    spot = { "x" => 58.4, "y" => 47.3 }
    assert_equal [spot, spot, "ArrowDown", 93, [3, 9], 24, 0.0], move.values_at("from", "to", "arrow", "open_world_px", "wall_ahead", "frames", "moved_world_px")
    assert_equal 0, check(FakeWalkerPhone.new(58.4, 47.3, fault: :no_frames))["frames"]
  end

  it "holds the 4 px limit: 4 px is stuck, just over it walks, and a walk the other way is no answer" do
    refute check(FakeWalkerPhone.new(96.0, 100.0, walks_px: 4.0))["ok"]
    assert check(FakeWalkerPhone.new(96.0, 100.0, walks_px: 4.1))["ok"]
    refute check(FakeWalkerPhone.new(96.0, 100.0, walks_px: -25.6))["ok"]
  end

  it "lets a tapped walk finish first, so it neither hides a stuck walker nor moves the start" do
    route = [[8.0, 0.0]] * 5
    stuck = check(FakeWalkerPhone.new(40.0, 100.0, fault: :deaf, list_of_route_steps: route.dup))
    refute stuck["ok"]
    assert_equal({ "x" => 80.0, "y" => 100.0 }, stuck["from"])
    assert check(FakeWalkerPhone.new(40.0, 100.0, list_of_route_steps: route.dup))["ok"]
  end

  it "waits up to 10 s for a tapped walk: 49 reads of walking and one at rest pass, 50 of walking fail" do
    assert_equal 10, SampleGameSoakBot::REST_SECONDS
    steps = ->(count) { Array.new(count) { |index| [index.even? ? 1.0 : -1.0, 0.0] } }
    assert check(FakeWalkerPhone.new(40.0, 100.0, list_of_route_steps: steps.call(49)))["ok"]
    restless = FakeWalkerPhone.new(40.0, 100.0, list_of_route_steps: steps.call(50))
    assert_equal "the walker was still walking 10 s after the last input", check(restless)["reason"]
    assert_empty restless.list_of_arrows
  end

  it "fails a page that reloads during the hold, with its walker back or not" do
    [{ "x" => 40.0, "y" => 42.0 }, nil].each do |feet_after|
      move = check(FakeWalkerPhone.new(40.0, 100.0, fault: :reloads, feet_after_reload: feet_after))
      assert_equal "the page lost its walker or reloaded during a 0.4 s ArrowRight", move["reason"]
      assert_equal [feet_after, nil], move.values_at("to", "frames")
    end
  end

  it "fails a page without a walker, and a walker inside a wall" do
    assert_equal "the page has no walker", check(FakeWalkerPhone.new(nil, nil))["reason"]
    walled_in = FakeWalkerPhone.new(96.0, 56.0)
    assert_match(/no arrow has 32 open world px/, check(walled_in)["reason"])
    assert_empty walled_in.list_of_arrows
  end
end
