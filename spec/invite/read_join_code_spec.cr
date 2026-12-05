require "./spec_helper"

private def read(text : String) : String?
  AmberGameKit::Invite::ReadJoinCode.new(text).perform
end

describe AmberGameKit::Invite::ReadJoinCode do
  {
    "bcdf"                                              => "BCDF",
    "BC-DF"                                             => "BCDF",
    " b c d f "                                         => "BCDF",
    "https://agentc.consulting/rally/?join=BCDF"        => "BCDF",
    "https://agentc.consulting:8443/rally/?join=xzqw"   => "XZQW",
    "https://agentc.consulting/rally/?join=B-C.D_F!"    => "BCDF",
    "https://agentc.consulting/rally/?join=BCDFGH"      => "BCDF",
    "https://agentc.consulting/rally/?join=%42CDF"      => "BCDF",
    "https://agentc.consulting/rally/?seat=2&join=GHJK" => "GHJK",
    "https://agentc.consulting/rally/?join=BCDF#top"    => "BCDF",
  }.each do |text, code|
    it "reads #{text.inspect} as #{code}" do
      read(text).should eq code
    end
  end

  [
    "aeio",
    "BCAF",
    "bcd",
    "bcdfg",
    "",
    "   ",
    "BCD!F",
    "https://agentc.consulting/rally/?join=BCA",
    "https://agentc.consulting/rally/?join=",
    "https://agentc.consulting/rally/?rejoin=BCDF",
    "https://agentc.consulting/rally/#join=BCDF",
  ].each do |text|
    it "rejects #{text.inspect}" do
      read(text).should be_nil
    end
  end
end
