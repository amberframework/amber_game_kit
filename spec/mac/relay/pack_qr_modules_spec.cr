require "../spec_helper"

describe AmberGameKit::Mac::PackQrModules do
  it "packs the rally invite's rows into one byte per module, row-major, 1 dark" do
    list_of_rows = AmberGameKit::Invite::MakeQrModules.new("https://agentc.consulting/rally/?join=BCDF").perform
    modules = AmberGameKit::Mac::PackQrModules.new(list_of_rows).perform
    AmberGameKit::Mac::PackQrModules.side_of(modules).should eq(29)
    list_of_rows.each_with_index do |row, row_index|
      row.each_with_index { |is_dark, column| modules[row_index * 29 + column].should eq(is_dark ? 1_u8 : 0_u8) }
    end
    modules[0].should eq(1_u8) # the top-left finder's corner is dark
  end
end
