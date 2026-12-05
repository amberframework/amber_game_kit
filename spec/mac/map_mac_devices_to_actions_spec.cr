require "./spec_helper"

private def inputs_for(keyboard : LibGameShell::Keyboard, controller_by_slot = {} of Int32 => LibGameShell::Controller,
                       held_last_frame = {} of String => Array(String)) : Array(AmberGameKit::Mac::PlayerInput)
  seats = AmberGameKit::Mac::SeatMacDevices.new(controller_by_slot.keys).perform
  AmberGameKit::Mac::MapMacDevicesToActions.new(rally_actions, keyboard, controller_by_slot, seats, held_last_frame).perform
end

private def pad(left_x = 0.0_f32, right_trigger = 0.0_f32, button_a = 0) : LibGameShell::Controller
  controller = LibGameShell::Controller.new
  controller.is_connected = 1
  controller.left_x = left_x
  controller.right_trigger = right_trigger
  controller.button_a = button_a
  controller
end

describe AmberGameKit::Mac::MapMacDevicesToActions do
  it "maps the page's keyboard defaults: arrows and WASD steer, Up and W throttle, Space honks" do
    input = inputs_for(keyboard_holding(AmberGameKit::Mac::MacKeyCode::LEFT_ARROW, AmberGameKit::Mac::MacKeyCode::UP_ARROW, AmberGameKit::Mac::MacKeyCode::SPACE)).first
    input.player_identifier.should eq AmberGameKit::Mac::DeviceSeat::KEYBOARD_PLAYER
    input.axis("steer").should eq -1.0
    input.axis("throttle").should eq 1.0
    input.pressed?("honk").should be_true
    inputs_for(keyboard_holding(AmberGameKit::Mac::MacKeyCode::D, AmberGameKit::Mac::MacKeyCode::W)).first.axis("steer").should eq 1.0
  end

  it "adds opposite steer keys to nothing" do
    inputs_for(keyboard_holding(AmberGameKit::Mac::MacKeyCode::LEFT_ARROW, AmberGameKit::Mac::MacKeyCode::RIGHT_ARROW)).first.axis("steer").should eq 0.0
  end

  it "maps the page's pad defaults: left stick steers, right trigger throttles, A honks" do
    inputs = inputs_for(LibGameShell::Keyboard.new, {0 => pad(left_x: 1.0_f32, right_trigger: 0.6_f32, button_a: 1)})
    pad_input = inputs.find! { |input| input.player_identifier == "mac-keyboard.p1" }
    pad_input.axis("steer").should be_close(1.0, 0.0001)
    pad_input.axis("throttle").should be_close(0.6, 0.0001)
    pad_input.pressed?("honk").should be_true
  end

  it "gives nothing inside the page's 0.15 stick dead zone and rescales outside it" do
    inputs_for(LibGameShell::Keyboard.new, {0 => pad(left_x: 0.1_f32)})[1].axis("steer").should eq 0.0
    inputs_for(LibGameShell::Keyboard.new, {0 => pad(left_x: 0.575_f32)})[1].axis("steer").should be_close(0.5, 0.0001)
  end

  it "counts a held button as pressed only on its first frame" do
    held = {AmberGameKit::Mac::DeviceSeat::KEYBOARD_PLAYER => ["honk"]}
    input = inputs_for(keyboard_holding(AmberGameKit::Mac::MacKeyCode::SPACE), held_last_frame: held).first
    input.held?("honk").should be_true
    input.pressed?("honk").should be_false
  end

  it "reads an axis2 action with GameController's y turned to screen terms" do
    actions = AmberGameKit::Input::ActionSet.new.axis2(:move)
    controller = pad
    controller.left_y = 1.0_f32
    seats = AmberGameKit::Mac::SeatMacDevices.new([0]).perform
    inputs = AmberGameKit::Mac::MapMacDevicesToActions.new(actions, LibGameShell::Keyboard.new, {0 => controller}, seats, {} of String => Array(String)).perform
    x, y = inputs[1].vector_value_by_action["move"]
    x.should eq 0.0
    y.should be_close(-1.0, 0.0001)
  end
end

describe AmberGameKit::Mac::SeatMacDevices do
  it "seats the keyboard first and each controller slot as its own player" do
    seats = AmberGameKit::Mac::SeatMacDevices.new([2, 0]).perform
    seats.map(&.player_identifier).should eq ["mac-keyboard", "mac-keyboard.p1", "mac-keyboard.p3"]
    seats.first.keyboard?.should be_true
  end

  it "names each pad after the keyboard player with the pad separator" do
    seats = AmberGameKit::Mac::SeatMacDevices.new([1], "m-0123456789abcdef0123").perform
    seats.map(&.player_identifier).should eq ["m-0123456789abcdef0123", "m-0123456789abcdef0123.p2"]
  end
end

describe AmberGameKit::Mac::DeviceSeat do
  describe ".played_on_this_mac?" do
    it "claims the keyboard player and its pads, and no relay identifier a phone could take" do
      keyboard = "m-0123456789abcdef0123"
      AmberGameKit::Mac::DeviceSeat.played_on_this_mac?(keyboard, keyboard).should be_true
      AmberGameKit::Mac::DeviceSeat.played_on_this_mac?("#{keyboard}.p1", keyboard).should be_true
      AmberGameKit::Mac::DeviceSeat.played_on_this_mac?("#{keyboard}-p1", keyboard).should be_false
      AmberGameKit::Mac::DeviceSeat.played_on_this_mac?("phone-1", keyboard).should be_false
    end
  end
end

describe AmberGameKit::Mac::MacKeyCode do
  it "maps the page's KeyboardEvent.code names to macOS key codes" do
    AmberGameKit::Mac::MacKeyCode.from_code_name("ArrowLeft").should eq 123_u16
    AmberGameKit::Mac::MacKeyCode.from_code_name("Space").should eq 49_u16
    AmberGameKit::Mac::MacKeyCode.from_code_name("KeyQ").should eq 12_u16
    AmberGameKit::Mac::MacKeyCode.from_code_name("NoSuchKey").should be_nil
  end
end
