module AmberGameKit::Mac
  # A color as the renderer takes it (0..1 channels); made from the web page's hex values.
  record Color, red : Float32, green : Float32, blue : Float32, alpha : Float32 = 1.0_f32 do
    # "#3fae49" or "#3fae49" with an alpha.
    def self.from_hex(hex : String, alpha : Float64 = 1.0) : Color
      digits = hex.lchop('#')
      raise ArgumentError.new("A color needs six hex digits: #{hex}") unless digits.size == 6
      Color.new(digits[0, 2].to_i(16) / 255.0_f32, digits[2, 2].to_i(16) / 255.0_f32, digits[4, 2].to_i(16) / 255.0_f32, alpha.to_f32)
    end

    def with_alpha(new_alpha : Float64) : Color
      Color.new(red, green, blue, new_alpha.to_f32)
    end

    def faded_by(share : Float64) : Color
      Color.new(red, green, blue, (alpha * share).to_f32)
    end
  end
end
