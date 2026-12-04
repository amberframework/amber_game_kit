require "spec"
require "json"
require "../../src/amber_game_kit/invite/*"
require "../../src/amber_game_kit/mac/lay_out_invite_panel"

# One symbol from spec/fixtures/invite/make_qr_modules.json, which the page's
# own makeQr wrote (see generate_make_qr_modules.mjs beside it).
struct PageQrSymbol
  include JSON::Serializable

  getter text : String = ""
  getter version : Int32 = 0
  getter mask : Int32 = -1
  getter list_of_rows : Array(String) = [] of String

  def modules : Array(Array(Bool))
    list_of_rows.map { |row| row.chars.map { |char| char == '1' } }
  end
end

struct PageQrFixture
  include JSON::Serializable

  getter list_of_symbols : Array(PageQrSymbol) = [] of PageQrSymbol
end

def list_of_page_qr_symbols : Array(PageQrSymbol)
  path = File.expand_path("../fixtures/invite/make_qr_modules.json", __DIR__)
  PageQrFixture.from_json(File.read(path)).list_of_symbols
end
