require "../spec_helper"
require "file_utils"
require "../../../src/amber_game_kit/relay/token_expiry"

private alias Mac = AmberGameKit::Mac

private def scratch_tokens_path : Path
  Path.new(Dir.tempdir, "gk8m2-relay-tokens-#{Random::Secure.hex(6)}", "relay_tokens.json")
end

describe Mac::MakePlayerIdentifier do
  it "makes m- and 20 lowercase hex digits" do
    player_identifier = Mac::MakePlayerIdentifier.new.perform
    player_identifier.size.should eq 22
    player_identifier.starts_with?("m-").should be_true
    player_identifier[2..].each_char.all? { |char| char.in?('0'..'9') || char.in?('a'..'f') }.should be_true
    Mac::MakePlayerIdentifier.new.perform.should_not eq player_identifier
  end
end

describe Mac::ReadTokenExpiry do
  it "reads expiries exactly as Relay::TokenExpiry.parse? does" do
    list_of_expiry_texts = ["1", "9", "10", "1999999999", "9223372036854775807", "9223372036854775808",
                            "1000000000000000000", "12345678901234567890", "0", "01", "", "-1", "+1", " 1", "1 ",
                            "1a", "a1", "１", "1,5", "17e3", "0x10"]
    list_of_expiry_texts.each do |expiry_text|
      Mac::ReadTokenExpiry.new("#{expiry_text}.signature").perform.should eq(AmberGameKit::Relay::TokenExpiry.parse?(expiry_text)),
        "for #{expiry_text.inspect}"
    end
  end

  it "answers nil for a token with no dot" do
    Mac::ReadTokenExpiry.new("1999999999").perform.should be_nil
  end
end

describe Mac::WriteRelayTokens do
  it "writes the token file with mode 0600 and reads it back" do
    path = scratch_tokens_path
    relay_tokens = Mac::RelayTokens.new("m-0123456789abcdef0123")
      .with_hosted_room(Mac::HostedRoom.new("BCDF", "1999999999.r", "1999999999.s", ["m-0123456789abcdef0123", "phone-1"]))
    Mac::WriteRelayTokens.new(path, relay_tokens).perform
    File.info(path).permissions.value.should eq 0o600
    File.exists?(Path.new("#{path}.writing")).should be_false
    text = File.read(path)
    text.should contain %("player_id":"m-0123456789abcdef0123")
    text.should contain %("list_of_seated_player_ids")
    read_back = Mac::ReadRelayTokens.new(path, 0_i64).perform
    read_back.player_identifier.should eq "m-0123456789abcdef0123"
    read_back.hosted_room.try(&.list_of_seated_player_identifiers).should eq ["m-0123456789abcdef0123", "phone-1"]
    read_back.last_code.should eq "BCDF"
  ensure
    FileUtils.rm_rf(path.parent) if path
  end
end

describe Mac::ReadRelayTokens do
  it "makes a fresh player identifier when there is no file or it is unreadable" do
    path = scratch_tokens_path
    Mac::ReadRelayTokens.new(path, 0_i64).perform.player_identifier.starts_with?("m-").should be_true
    Dir.mkdir_p(path.parent)
    File.write(path, "{broken")
    Mac::ReadRelayTokens.new(path, 0_i64).perform.player_identifier.size.should eq 22
  ensure
    FileUtils.rm_rf(path.parent) if path
  end

  it "drops expired and ill-spelled guest seats" do
    path = scratch_tokens_path
    now_unix_ms = 1_800_000_000_000_i64
    week_ms = Mac::ReadRelayTokens::GUEST_SEAT_LIFETIME_MS
    relay_tokens = Mac::RelayTokens.new("m-0123456789abcdef0123")
      .with_guest_seat("BCDF", Mac::GuestSeat.new("m-a", "1900000000.s", 0_i64))
      .with_guest_seat("GHJK", Mac::GuestSeat.new("m-b", "1700000000.s", now_unix_ms))
      .with_guest_seat("LMNP", Mac::GuestSeat.new("m-c", "", now_unix_ms - week_ms + 1))
      .with_guest_seat("QRST", Mac::GuestSeat.new("m-d", "", now_unix_ms - week_ms))
      .with_guest_seat("VWXZ", Mac::GuestSeat.new("M-UPPER", "1900000000.s", now_unix_ms))
      .with_guest_seat("bcdf", Mac::GuestSeat.new("m-e", "1900000000.s", now_unix_ms))
    Mac::WriteRelayTokens.new(path, relay_tokens).perform
    read_back = Mac::ReadRelayTokens.new(path, now_unix_ms).perform
    read_back.guest_seat_by_code.keys.sort.should eq ["BCDF", "LMNP"]
  ensure
    FileUtils.rm_rf(path.parent) if path
  end

  it "keeps a seat whose 19-digit expiry is far off, comparing in seconds without overflow" do
    path = scratch_tokens_path
    now_unix_ms = 1_800_000_000_999_i64
    relay_tokens = Mac::RelayTokens.new("m-0123456789abcdef0123")
      .with_guest_seat("BCDF", Mac::GuestSeat.new("m-a", "9223372036854775807.s", 0_i64))
      .with_guest_seat("GHJK", Mac::GuestSeat.new("m-b", "1800000000.s", now_unix_ms))
      .with_guest_seat("LMNP", Mac::GuestSeat.new("m-c", "1800000001.s", 0_i64))
    Mac::WriteRelayTokens.new(path, relay_tokens).perform
    read_back = Mac::ReadRelayTokens.new(path, now_unix_ms).perform
    read_back.guest_seat_by_code.keys.sort.should eq ["BCDF", "LMNP"]
  ensure
    FileUtils.rm_rf(path.parent) if path
  end
end
