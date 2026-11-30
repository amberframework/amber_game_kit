require "./spec_helper"

include AmberGameKit::Relay

describe HmacSha1 do
  it "matches the RFC 2104 construction" do
    HmacSha1.digest("key", "The quick brown fox jumps over the lazy dog").hexstring
      .should eq("de7c9b85b8b78aa6bc8a7a36f70a90701c9db4d9")
  end
end

describe TurnCredential do
  describe ".mint" do
    it "names the expiry and the game code, signed with the shared secret" do
      expires_at = Time.unix(1_800_000_000)
      login = TurnCredential.mint("agentc-placeholder:turn", "BCDF", expires_at)
      login.username.should eq("1800000000:BCDF")
      login.credential.should eq(Base64.strict_encode(HmacSha1.digest("agentc-placeholder:turn", "1800000000:BCDF")))
      Base64.decode(login.credential).size.should eq(20)
    end
  end
end

describe WebrtcIntroduction do
  it "lists STUN first, then TURN with a login good for turn_credential_seconds" do
    settings = WebrtcSettings.new(list_of_stun_urls: ["stun:stun.example:3478"], list_of_turn_urls: ["turn:turn.example:3478"],
      turn_shared_secret: "agentc-placeholder:turn", turn_credential_seconds: 600)
    now = Time.unix(1_800_000_000)
    introduction = WebrtcIntroduction.for_game(settings, "BCDF", now)
    introduction.list_of_ice_servers.size.should eq(2)
    introduction.list_of_ice_servers[0].username.should be_nil
    introduction.list_of_ice_servers[1].username.should eq("1800000600:BCDF")
    JSON.parse(introduction.to_json)["ice_servers"][0]["urls"].should eq(["stun:stun.example:3478"])
  end

  it "carries no TURN entry without a shared secret" do
    settings = WebrtcSettings.new(list_of_turn_urls: ["turn:turn.example:3478"])
    WebrtcIntroduction.for_game(settings, "BCDF").list_of_ice_servers.should be_empty
  end
end
