require "../spec_helper"
require "file_utils"

private alias Mac = AmberGameKit::Mac

describe Mac::ReadRoomLaunchArguments do
  it "reads the room arguments and passes over the others" do
    room_arguments = Mac::ReadRoomLaunchArguments.new(["--playtest", "--record", "out.mov", "--host-room",
                                                       "--relay-url", "wss://localhost:3000/rally/ws", "--room-report", "/tmp/room.json"]).perform
    room_arguments.wants_to_host_room?.should be_true
    room_arguments.join_code.should be_nil
    room_arguments.forced_relay_url.should eq "wss://localhost:3000/rally/ws"
    room_arguments.room_report_path.should eq Path.new("/tmp/room.json")
  end

  it "reads a join code from a code or a link" do
    Mac::ReadRoomLaunchArguments.new(["--join", "bcdf"]).perform.join_code.should eq "BCDF"
    Mac::ReadRoomLaunchArguments.new(["--join", "https://agentc.consulting/rally/?join=GHJK"]).perform.join_code.should eq "GHJK"
  end

  it "keeps a refused join text and a refused relay URL apart" do
    room_arguments = Mac::ReadRoomLaunchArguments.new(["--join", "hello world", "--relay-url", "ws://plain/ws"]).perform
    room_arguments.join_code.should be_nil
    room_arguments.refused_join_text.should eq "hello world"
    room_arguments.forced_relay_url.should be_nil
    room_arguments.refused_relay_url.should eq "ws://plain/ws"
  end

  it "hands over a relay trust anchor only in a playtest run" do
    room_arguments = Mac::ReadRoomLaunchArguments.new(["--playtest", "--relay-trust-anchor", "/tmp/authority.crt"]).perform
    room_arguments.relay_trust_anchor_path.should eq Path.new("/tmp/authority.crt")
    room_arguments.refused_relay_trust_anchor.should be_nil
  end

  it "keeps the system trust when a trust anchor comes without --playtest" do
    room_arguments = Mac::ReadRoomLaunchArguments.new(["--relay-trust-anchor", "/tmp/authority.crt", "--host-room"]).perform
    room_arguments.relay_trust_anchor_path.should be_nil
    room_arguments.refused_relay_trust_anchor.should eq "/tmp/authority.crt"
    Mac::ReadRoomLaunchArguments.new(["--playtest"]).perform.relay_trust_anchor_path.should be_nil
  end

  it "reads nothing from no room arguments" do
    room_arguments = Mac::ReadRoomLaunchArguments.new(["--coop-playtest", "host", "--join"]).perform
    room_arguments.wants_to_host_room?.should be_false
    room_arguments.join_code.should be_nil
    room_arguments.room_report_path.should be_nil
  end
end

describe Mac::WriteRoomReport do
  it "writes the report's JSON through a renamed temporary file" do
    folder = Path.new(Dir.tempdir, "gk8m2-room-report-#{Random::Secure.hex(6)}")
    path = folder / "room.json"
    report = Mac::RoomReport.new(role: "host", code: "BCDF", join_url: "https://agentc.consulting/rally/?join=BCDF",
      player_identifier: "m-0123456789abcdef0123", list_of_player_identifiers_in_world: ["m-0123456789abcdef0123", "phone-1"],
      invite_still_path: "/tmp/invite.png", qr_rectangle: Mac::RecordingRectangle.new(264, 264, 259, 259),
      module_count: 29, tls_minimum_version: 0x0304, negotiated_tls_version: 0x0304, snapshots_received: 0,
      envelopes_refused_by_kind: {} of String => Int32)
    Mac::WriteRoomReport.new(path, report).perform
    read_back = Mac::RoomReport.from_json(File.read(path))
    read_back.code.should eq "BCDF"
    read_back.qr_rectangle.try(&.width).should eq 259
    File.read(path).should contain %("player_id": "m-0123456789abcdef0123")
    File.exists?(Path.new("#{path}.writing")).should be_false
  ensure
    FileUtils.rm_rf(folder) if folder
  end
end
