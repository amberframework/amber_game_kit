require "./spec_helper"

private alias Key = AmberGameKit::Mac::MacKeyCode

private def keyboard_inputs(action_set : AmberGameKit::Input::ActionSet, keyboard : LibGameShell::Keyboard,
                            bindings : AmberGameKit::Mac::KeyboardBindings) : AmberGameKit::Mac::PlayerInput
  seats = AmberGameKit::Mac::SeatMacDevices.new([] of Int32).perform
  AmberGameKit::Mac::MapMacDevicesToActions.new(action_set, keyboard, {} of Int32 => LibGameShell::Controller, seats,
    {} of String => Array(String), bindings).perform.first
end

describe AmberGameKit::Mac::KeyboardBindings do
  it "gives the page layer's defaults for every action kind" do
    actions = AmberGameKit::Input::ActionSet.new.axis2(:move).axis1(:steer).axis1(:throttle).button(:use).button(:menu)
    bindings = AmberGameKit::Mac::KeyboardBindings.defaults_for(actions)
    bindings.key_binding_for("move").list_of_left_keys.should eq [Key::LEFT_ARROW, Key::A]
    bindings.key_binding_for("move").list_of_down_keys.should eq [Key::DOWN_ARROW, Key::S]
    bindings.key_binding_for("steer").list_of_negative_keys.should eq [Key::LEFT_ARROW, Key::A]
    bindings.key_binding_for("steer").list_of_positive_keys.should eq [Key::RIGHT_ARROW, Key::D]
    bindings.key_binding_for("throttle").list_of_positive_keys.should eq [Key::UP_ARROW, Key::W]
    bindings.key_binding_for("throttle").list_of_negative_keys.should be_empty
    bindings.key_binding_for("use").list_of_keys.should eq [Key::SPACE, Key::RETURN]
    bindings.key_binding_for("menu").list_of_keys.should eq [Key::ESCAPE]
  end

  it "replaces only the actions an override names" do
    overrides = AmberGameKit::Mac::KeyboardBindings.new({
      "honk" => AmberGameKit::Mac::KeyBinding.new(keys: [Key.key_code_for("KeyH")]),
    })
    settings = AmberGameKit::Mac::AppSettings.new("spec.game", "Spec", 3.0, 60, overrides)
    bindings = settings.keyboard_bindings_for(rally_actions)
    keyboard_inputs(rally_actions, keyboard_holding(4_u16), bindings).pressed?("honk").should be_true
    keyboard_inputs(rally_actions, keyboard_holding(Key::SPACE), bindings).pressed?("honk").should be_false
    keyboard_inputs(rally_actions, keyboard_holding(Key::LEFT_ARROW), bindings).axis("steer").should eq -1.0
  end

  it "drives an axis1 and an axis2 from rebound keys" do
    actions = AmberGameKit::Input::ActionSet.new.axis2(:move).axis1(:steer)
    overrides = AmberGameKit::Mac::KeyboardBindings.new({
      "steer" => AmberGameKit::Mac::KeyBinding.new(negative: [Key.key_code_for("KeyQ")], positive: [Key.key_code_for("KeyE")]),
      "move"  => AmberGameKit::Mac::KeyBinding.new(left: [Key.key_code_for("KeyJ")], right: [Key.key_code_for("KeyL")],
        up: [Key.key_code_for("KeyI")], down: [Key.key_code_for("KeyK")]),
    })
    bindings = AmberGameKit::Mac::KeyboardBindings.defaults_for(actions).overridden_by(overrides)
    input = keyboard_inputs(actions, keyboard_holding(12_u16, 40_u16, 37_u16), bindings)
    input.axis("steer").should eq -1.0
    x, y = input.vector_value_by_action["move"]
    x.should be_close(Math.sqrt(0.5), 0.0001)
    y.should be_close(Math.sqrt(0.5), 0.0001)
    keyboard_inputs(actions, keyboard_holding(Key::LEFT_ARROW), bindings).axis("steer").should eq 0.0
  end

  it "names an undeclared action and a direction the action's kind lacks, and AppSettings refuses them" do
    overrides = AmberGameKit::Mac::KeyboardBindings.new({
      "hnok"  => AmberGameKit::Mac::KeyBinding.new(keys: [Key::SPACE]),
      "steer" => AmberGameKit::Mac::KeyBinding.new(left: [Key::A]),
    })
    overrides.list_of_problems_for(rally_actions).should eq [
      "bindings name the action hnok, which the game does not declare",
      "bindings give steer (axis1) the direction left",
    ]
    settings = AmberGameKit::Mac::AppSettings.new("spec.game", "Spec", 3.0, 60, overrides)
    expect_raises(AmberGameKit::Mac::KeyboardBindingsError, /hnok/) { settings.keyboard_bindings_for(rally_actions) }
  end
end

describe AmberGameKit::Mac::RunOptions do
  it "reads the app's command line" do
    options = AmberGameKit::Mac::RunOptions.from_arguments(["--playtest", "--record", "/tmp/a.mp4", "--save-root", "/tmp/saves"])
    options.playtest?.should be_true
    options.check_save?.should be_false
    options.recording_path.should eq "/tmp/a.mp4"
    options.report_path.should be_nil
    options.save_path_for("spec.game").file.to_s.should eq "/tmp/saves/spec.game/save.json"
  end
end
