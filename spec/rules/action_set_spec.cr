require "../spec_helper"

describe AmberGameKit::Input::ActionSet do
  it "declares actions in order with their kinds" do
    action_set = AmberGameKit::Input::ActionSet.new
      .axis2(:move)
      .axis1(:steer)
      .button(:use)
      .tap_target(:walk_to)
    action_set.list_of_actions.map(&.action_identifier).should eq(%w(move steer use walk_to))
    action_set.list_of_actions.map(&.action_kind).should eq([
      AmberGameKit::Input::ActionKind::Axis2, AmberGameKit::Input::ActionKind::Axis1,
      AmberGameKit::Input::ActionKind::Button, AmberGameKit::Input::ActionKind::TapTarget,
    ])
  end

  it "leaves the set it was called on unchanged" do
    base = AmberGameKit::Input::ActionSet.new.button(:use)
    base.button(:menu)
    base.list_of_actions.size.should eq(1)
  end

  it "refuses an action declared twice" do
    expect_raises(AmberGameKit::Input::ActionSet::DuplicateActionError) do
      AmberGameKit::Input::ActionSet.new.button(:use).axis1(:use)
    end
  end

  describe "#manifest" do
    it "writes the manifest JSON the page reads" do
      manifest = AmberGameKit::Input::ActionSet.new.axis2(:move).tap_target(:walk_to).manifest
      manifest.to_json.should eq(%({"manifest_version":1,"list_of_actions":[{"action_identifier":"move","action_kind":"axis2"},{"action_identifier":"walk_to","action_kind":"tap_target"}]}))
    end
  end
end
