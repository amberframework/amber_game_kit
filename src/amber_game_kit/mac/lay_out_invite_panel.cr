module AmberGameKit::Mac
  # Where the invite overlay draws each part, in world units (origins are top
  # left), plus the QR bitmap's whole recording pixels per module.
  struct InvitePanelLayout
    getter qr_left : Float64
    getter qr_top : Float64
    getter qr_side : Float64
    getter pixels_per_module : Int32
    getter qr_bitmap_side_in_recording_pixels : Int32
    getter code_left : Float64
    getter code_top : Float64
    getter code_text_size : Float64
    getter text_width : Float64
    getter first_link_line_top : Float64
    getter second_link_line_top : Float64
    getter link_text_size : Float64

    def initialize(@qr_left, @qr_top, @qr_side, @pixels_per_module, @qr_bitmap_side_in_recording_pixels,
                   @code_left, @code_top, @code_text_size, @text_width,
                   @first_link_line_top, @second_link_line_top, @link_text_size)
    end
  end

  # Lays out the invite panel the game passes in world units: the QR on the
  # left in a square as tall as the panel, drawn at a whole number of
  # recording pixels per module with a 4-module quiet zone each side, then
  # the room code (28 world px) to its right and the join link under the code
  # on two lines at 8 world px (e.g. `agentc.consulting/rally/`, `?join=BCDF`).
  class LayOutInvitePanel
    RECORDING_PIXELS_PER_WORLD_PIXEL =    3
    QUIET_ZONE_MODULES               =    4
    CODE_TEXT_SIZE                   = 28.0
    LINK_TEXT_SIZE                   =  8.0
    GAP_AFTER_QR                     =  8.0
    CODE_TOP_INSET                   = 12.0
    GAP_UNDER_CODE                   =  8.0
    LINK_LINE_SPACING                = 10.0

    def initialize(@panel_x : Float64, @panel_y : Float64, @panel_width : Float64, @panel_height : Float64, @module_count : Int32)
    end

    def perform : InvitePanelLayout
      qr_side = @panel_height
      modules_with_quiet_zone = @module_count + QUIET_ZONE_MODULES * 2
      pixels_per_module = (qr_side * RECORDING_PIXELS_PER_WORLD_PIXEL / modules_with_quiet_zone).floor.to_i32
      code_left = @panel_x + qr_side + GAP_AFTER_QR
      code_top = @panel_y + CODE_TOP_INSET
      first_link_line_top = code_top + CODE_TEXT_SIZE + GAP_UNDER_CODE
      InvitePanelLayout.new(
        qr_left: @panel_x,
        qr_top: @panel_y,
        qr_side: qr_side,
        pixels_per_module: pixels_per_module,
        qr_bitmap_side_in_recording_pixels: pixels_per_module * modules_with_quiet_zone,
        code_left: code_left,
        code_top: code_top,
        code_text_size: CODE_TEXT_SIZE,
        text_width: @panel_x + @panel_width - code_left,
        first_link_line_top: first_link_line_top,
        second_link_line_top: first_link_line_top + LINK_LINE_SPACING,
        link_text_size: LINK_TEXT_SIZE,
      )
    end
  end
end
