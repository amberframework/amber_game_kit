module AmberGameKit::Mac
  # One frame's picture as colored triangles in world units, the only thing
  # the Metal renderer draws. Shapes are triangulated here (fans for the
  # convex ones). A transform (translate, then rotate) places shapes drawn
  # in a sprite's own frame, as the page's canvas does with translate/rotate.
  class DrawList
    getter list_of_vertices : Array(LibGameShell::Vertex)

    def initialize(capacity : Int32 = 4096)
      @list_of_vertices = Array(LibGameShell::Vertex).new(capacity)
      @origin_x = 0.0
      @origin_y = 0.0
      @cosine = 1.0
      @sine = 0.0
    end

    def clear : Nil
      list_of_vertices.clear
    end

    def size : Int32
      list_of_vertices.size
    end

    # Appends another list's vertices as they are (a cached track picture).
    def append(other : DrawList) : Nil
      list_of_vertices.concat(other.list_of_vertices)
    end

    # Draws what the block draws moved to (x, y) and turned by *angle* radians.
    def with_transform(x : Float64, y : Float64, angle : Float64, &) : Nil
      saved_origin_x, saved_origin_y, saved_cosine, saved_sine = @origin_x, @origin_y, @cosine, @sine
      @origin_x, @origin_y = x, y
      @cosine, @sine = Math.cos(angle), Math.sin(angle)
      begin
        yield
      ensure
        @origin_x, @origin_y, @cosine, @sine = saved_origin_x, saved_origin_y, saved_cosine, saved_sine
      end
    end

    def fill_triangle(first : {Float64, Float64}, second : {Float64, Float64}, third : {Float64, Float64}, color : Color) : Nil
      add_point(first, color)
      add_point(second, color)
      add_point(third, color)
    end

    def fill_rect(left : Float64, top : Float64, width : Float64, height : Float64, color : Color) : Nil
      fill_polygon([{left, top}, {left + width, top}, {left + width, top + height}, {left, top + height}], color)
    end

    def fill_rounded_rect(left : Float64, top : Float64, width : Float64, height : Float64, radius : Float64, color : Color, segments : Int32 = 4) : Nil
      radius = Math.min(radius, Math.min(width, height) / 2.0)
      list_of_corners = [
        {left + width - radius, top + radius, -Math::PI / 2},
        {left + width - radius, top + height - radius, 0.0},
        {left + radius, top + height - radius, Math::PI / 2},
        {left + radius, top + radius, Math::PI},
      ]
      list_of_points = [] of {Float64, Float64}
      list_of_corners.each do |center_x, center_y, start|
        (0..segments).each do |step|
          angle = start + (Math::PI / 2) * step / segments
          list_of_points << {center_x + radius * Math.cos(angle), center_y + radius * Math.sin(angle)}
        end
      end
      fill_polygon(list_of_points, color)
    end

    # The outline of a rounded rectangle, *thickness* wide, inside its edge.
    def stroke_rounded_rect(left : Float64, top : Float64, width : Float64, height : Float64, radius : Float64, thickness : Float64, color : Color) : Nil
      fill_rect(left + radius, top, width - 2 * radius, thickness, color)
      fill_rect(left + radius, top + height - thickness, width - 2 * radius, thickness, color)
      fill_rect(left, top + radius, thickness, height - 2 * radius, color)
      fill_rect(left + width - thickness, top + radius, thickness, height - 2 * radius, color)
    end

    def fill_circle(center_x : Float64, center_y : Float64, radius : Float64, color : Color, segments : Int32 = 24) : Nil
      list_of_points = (0...segments).map do |step|
        angle = Math::PI * 2 * step / segments
        {center_x + radius * Math.cos(angle), center_y + radius * Math.sin(angle)}
      end
      fill_polygon(list_of_points, color)
    end

    # A convex polygon, as a fan from its first point.
    def fill_polygon(list_of_points : Array({Float64, Float64}), color : Color) : Nil
      return if list_of_points.size < 3
      (1...list_of_points.size - 1).each do |index|
        fill_triangle(list_of_points[0], list_of_points[index], list_of_points[index + 1], color)
      end
    end

    private def add_point(point : {Float64, Float64}, color : Color) : Nil
      local_x, local_y = point
      x = @origin_x + local_x * @cosine - local_y * @sine
      y = @origin_y + local_x * @sine + local_y * @cosine
      list_of_vertices << LibGameShell::Vertex.new(x: x.to_f32, y: y.to_f32, r: color.red, g: color.green, b: color.blue, a: color.alpha)
    end
  end
end
