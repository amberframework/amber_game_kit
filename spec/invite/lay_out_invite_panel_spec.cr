require "./spec_helper"

# Pocket Rally's infield (columns 5 to 18, rows 5 to 10 of its track) and
# the 1152 x 768 recording (the 384 x 256 world at 3 pixels per world pixel).
INFIELD_LEFT      =  80.0
INFIELD_RIGHT     = 304.0
INFIELD_TOP       =  80.0
INFIELD_BOTTOM    = 176.0
RECORDING_WIDTH   =  1152
RECORDING_HEIGHT  =   768
PANEL_SCALE_LIMIT =   264

private def rally_panel_layout(module_count : Int32) : AmberGameKit::Mac::InvitePanelLayout
  AmberGameKit::Mac::LayOutInvitePanel.new(84.0, 84.0, 216.0, 88.0, module_count).perform
end

private def should_lie_inside(left : Float64, top : Float64, right : Float64, bottom : Float64,
                              outer_left : Float64, outer_top : Float64, outer_right : Float64, outer_bottom : Float64) : Nil
  left.should be >= outer_left
  top.should be >= outer_top
  right.should be <= outer_right
  bottom.should be <= outer_bottom
end

describe AmberGameKit::Mac::LayOutInvitePanel do
  it "gives version 3 seven recording pixels per module, 259 px in all" do
    layout = rally_panel_layout(29)
    layout.qr_side.should eq 88.0
    layout.pixels_per_module.should eq 7
    layout.qr_bitmap_side_in_recording_pixels.should eq 259
  end

  it "gives version 4 six recording pixels per module, 246 px in all" do
    layout = rally_panel_layout(33)
    layout.pixels_per_module.should eq 6
    layout.qr_bitmap_side_in_recording_pixels.should eq 246
  end

  {29, 33}.each do |module_count|
    it "keeps every part inside the panel and the infield for #{module_count} modules" do
      layout = rally_panel_layout(module_count)
      list_of_boxes = [
        {layout.qr_left, layout.qr_top, layout.qr_left + layout.qr_side, layout.qr_top + layout.qr_side},
        {layout.code_left, layout.code_top, layout.code_left + layout.text_width, layout.code_top + layout.code_text_size},
        {layout.code_left, layout.first_link_line_top, layout.code_left + layout.text_width, layout.first_link_line_top + layout.link_text_size},
        {layout.code_left, layout.second_link_line_top, layout.code_left + layout.text_width, layout.second_link_line_top + layout.link_text_size},
      ]
      list_of_boxes.each do |box|
        should_lie_inside(*box, 84.0, 84.0, 300.0, 172.0)
        should_lie_inside(*box, INFIELD_LEFT, INFIELD_TOP, INFIELD_RIGHT, INFIELD_BOTTOM)
      end
      layout.code_left.should be >= layout.qr_left + layout.qr_side
      layout.first_link_line_top.should be >= layout.code_top + layout.code_text_size
      layout.second_link_line_top.should be >= layout.first_link_line_top + layout.link_text_size
    end

    it "fits the #{module_count}-module bitmap in the panel at scale 3 and in the recording" do
      layout = rally_panel_layout(module_count)
      bitmap_side = layout.qr_bitmap_side_in_recording_pixels
      bitmap_side.should be <= PANEL_SCALE_LIMIT
      bitmap_side.should eq layout.pixels_per_module * (module_count + 8)
      recording_left = (layout.qr_left * 3).to_i32
      recording_top = (layout.qr_top * 3).to_i32
      (recording_left + bitmap_side).should be <= RECORDING_WIDTH
      (recording_top + bitmap_side).should be <= RECORDING_HEIGHT
    end
  end
end
