require "./spec_helper"

describe AmberGameKit::Mac::DrawList do
  it "draws a rectangle as two triangles in world units" do
    list = AmberGameKit::Mac::DrawList.new
    list.fill_rect(10.0, 20.0, 30.0, 40.0, AmberGameKit::Mac::Color.from_hex("#ff0000"))
    list.size.should eq 6
    list.list_of_vertices.map { |vertex| {vertex.x, vertex.y} }.uniq.sort.should eq [{10.0_f32, 20.0_f32}, {10.0_f32, 60.0_f32}, {40.0_f32, 20.0_f32}, {40.0_f32, 60.0_f32}]
    list.list_of_vertices.first.r.should eq 1.0_f32
  end

  it "places shapes drawn inside a transform, then forgets the transform" do
    list = AmberGameKit::Mac::DrawList.new
    color = AmberGameKit::Mac::Color.from_hex("#ffffff")
    list.with_transform(100.0, 50.0, Math::PI / 2) do
      list.fill_triangle({10.0, 0.0}, {0.0, 0.0}, {0.0, 0.0}, color)
    end
    list.fill_triangle({1.0, 2.0}, {0.0, 0.0}, {0.0, 0.0}, color)
    turned = list.list_of_vertices[0]
    turned.x.should be_close(100.0, 0.0001)
    turned.y.should be_close(60.0, 0.0001)
    plain = list.list_of_vertices[3]
    {plain.x, plain.y}.should eq({1.0_f32, 2.0_f32})
  end

  it "fans a circle into one triangle per segment" do
    list = AmberGameKit::Mac::DrawList.new
    list.fill_circle(0.0, 0.0, 5.0, AmberGameKit::Mac::Color.from_hex("#000000"), segments: 12)
    list.size.should eq (12 - 2) * 3
  end

  it "appends a cached list as it is" do
    track = AmberGameKit::Mac::DrawList.new
    track.fill_rect(0.0, 0.0, 1.0, 1.0, AmberGameKit::Mac::Color.from_hex("#000000"))
    frame = AmberGameKit::Mac::DrawList.new
    frame.append(track)
    frame.list_of_vertices.should eq track.list_of_vertices
  end
end

describe AmberGameKit::Mac::Color do
  it "reads the page's hex colors and an alpha" do
    color = AmberGameKit::Mac::Color.from_hex("#3fae49", 0.45)
    color.red.should be_close(0x3f / 255.0, 0.0001)
    color.green.should be_close(0xae / 255.0, 0.0001)
    color.alpha.should be_close(0.45, 0.0001)
    color.faded_by(0.4).alpha.should be_close(0.18, 0.0001)
  end

  it "refuses a color without six hex digits" do
    expect_raises(ArgumentError) { AmberGameKit::Mac::Color.from_hex("#fff") }
  end
end
