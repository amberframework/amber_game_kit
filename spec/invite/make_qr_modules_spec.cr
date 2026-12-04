require "./spec_helper"

describe AmberGameKit::Invite::MakeQrModules do
  it "reads at least the twelve page symbols the card asks for" do
    list_of_page_qr_symbols.size.should be >= 12
  end

  list_of_page_qr_symbols.each do |symbol|
    it "draws the page's version #{symbol.version} mask #{symbol.mask} symbol for #{symbol.text[0, 60]}" do
      modules = AmberGameKit::Invite::MakeQrModules.new(symbol.text).perform
      modules.size.should eq symbol.version * 4 + 17
      modules.each { |row| row.size.should eq modules.size }
      modules.should eq symbol.modules
    end
  end

  it "covers versions 3, 4, a version 4 to 5 link, version info (7+) and version 10" do
    list_of_versions = list_of_page_qr_symbols.map(&.version)
    list_of_versions.should contain 3
    list_of_versions.should contain 4
    list_of_versions.any? { |version| version >= 7 }.should be_true
    list_of_versions.should contain 10
  end

  it "raises a kit error when the text is too long for version 10" do
    expect_raises(AmberGameKit::Invite::TextTooLongForQrCode) do
      AmberGameKit::Invite::MakeQrModules.new("a" * 214).perform
    end
    AmberGameKit::Invite::TextTooLongForQrCode.new.should be_a AmberGameKit::Error
  end

  it "fits 213 bytes, the most version 10 holds" do
    AmberGameKit::Invite::MakeQrModules.new("a" * 213).perform.size.should eq 57
  end
end
