require "./spec_helper"

describe AmberGameKit::Invite::BuildJoinUrl do
  it "appends ?join=CODE to the public URL like the page's joinUrl" do
    AmberGameKit::Invite::BuildJoinUrl.new("https://agentc.consulting/rally/", "BCDF").perform
      .should eq "https://agentc.consulting/rally/?join=BCDF"
    AmberGameKit::Invite::BuildJoinUrl.new("https://agentc.consulting:8443/rally/", "XZQW").perform
      .should eq "https://agentc.consulting:8443/rally/?join=XZQW"
  end
end
