# A small QR Code encoder (ISO/IEC 18004): byte mode, error correction level
# L, versions 1 to 6 (up to 134 bytes, enough for a local game link). Stdlib
# only; dev_server.rb prints its matrix in the terminal for phones to scan.
require "zlib"

module AmberGameKit
  module Tooling
    class EncodeLinkAsQrCode
      # [data codewords per block, blocks, EC codewords per block] for level L.
      BLOCKS_BY_VERSION = { 1 => [19, 1, 7], 2 => [34, 1, 10], 3 => [55, 1, 15], 4 => [80, 1, 20], 5 => [108, 1, 26], 6 => [68, 2, 18] }.freeze
      ALIGNMENT_BY_VERSION = { 2 => 18, 3 => 22, 4 => 26, 5 => 30, 6 => 34 }.freeze
      EC_LEVEL_L_BITS = 0b01

      attr_reader :list_of_rows, :version

      def initialize(text)
        @bytes = text.to_s.b.bytes
      end

      def perform
        @version = BLOCKS_BY_VERSION.keys.find { |version| capacity(version) >= @bytes.size }
        raise ArgumentError, "text is longer than #{capacity(6)} bytes" unless @version
        @size = 17 + 4 * @version
        @modules = Array.new(@size) { Array.new(@size, nil) }
        @is_function = Array.new(@size) { Array.new(@size, false) }
        draw_function_patterns
        codewords = interleave(data_codewords)
        draw_codewords(codewords)
        best = (0..7).min_by { |mask| penalty(masked(mask)) }
        @modules = masked(best)
        draw_format_bits(best, @modules)
        @list_of_rows = @modules
        self
      end

      # The matrix as text for a terminal: two module rows per line with half
      # blocks, dark on a light quiet zone of 2 modules.
      def terminal_text
        quiet = 2
        rows = Array.new(quiet) { Array.new(@size + quiet * 2, false) } +
               @list_of_rows.map { |row| [false] * quiet + row + [false] * quiet } +
               Array.new(quiet + 1) { Array.new(@size + quiet * 2, false) }
        rows.each_slice(2).map do |(upper, lower)|
          lower ||= Array.new(upper.size, false)
          upper.each_index.map do |index|
            { [false, false] => "█", [true, false] => "▄", [false, true] => "▀", [true, true] => " " }[[upper[index], lower[index]]]
          end.join
        end.join("\n")
      end

      # A PNG of the code (scale pixels per module, 4-module quiet zone).
      def png(scale: 8)
        quiet = 4
        width = (@size + quiet * 2) * scale
        raw = +""
        (0...width).each do |pixel_y|
          raw << "\0"
          module_y = pixel_y / scale - quiet
          (0...width).each do |pixel_x|
            module_x = pixel_x / scale - quiet
            is_dark = module_y >= 0 && module_x >= 0 && module_y < @size && module_x < @size && @list_of_rows[module_y][module_x]
            raw << (is_dark ? "\0" : "\xFF".b)
          end
        end
        chunk = ->(type, data) { [data.bytesize].pack("N") + type + data + [Zlib.crc32(type + data)].pack("N") }
        "\x89PNG\r\n\x1A\n".b + chunk.call("IHDR", [width, width, 8, 0, 0, 0, 0].pack("NNCCCCC")) +
          chunk.call("IDAT", Zlib::Deflate.deflate(raw)) + chunk.call("IEND", "")
      end

      private

      def capacity(version)
        data, blocks, = BLOCKS_BY_VERSION[version]
        data * blocks - 2
      end

      def set_function(x_position, y_position, is_dark)
        @modules[y_position][x_position] = is_dark
        @is_function[y_position][x_position] = true
      end

      def draw_function_patterns
        (0...@size).each do |index|
          set_function(6, index, index.even?)
          set_function(index, 6, index.even?)
        end
        [[3, 3], [@size - 4, 3], [3, @size - 4]].each { |(center_x, center_y)| draw_finder(center_x, center_y) }
        if (position = ALIGNMENT_BY_VERSION[@version])
          (-2..2).each { |dy| (-2..2).each { |dx| set_function(position + dx, position + dy, [dx.abs, dy.abs].max != 1) } }
        end
        draw_format_bits(0, @modules)
        set_function(8, @size - 8, true)
      end

      def draw_finder(center_x, center_y)
        (-4..4).each do |dy|
          (-4..4).each do |dx|
            module_x = center_x + dx
            module_y = center_y + dy
            next unless module_x.between?(0, @size - 1) && module_y.between?(0, @size - 1)
            distance = [dx.abs, dy.abs].max
            set_function(module_x, module_y, distance != 2 && distance != 4)
          end
        end
      end

      def format_bits(mask)
        data = (EC_LEVEL_L_BITS << 3) | mask
        remainder = data
        10.times { remainder = (remainder << 1) ^ ((remainder >> 9) * 0x537) }
        ((data << 10) | remainder) ^ 0x5412
      end

      def draw_format_bits(mask, grid)
        bits = format_bits(mask)
        bit = ->(index) { ((bits >> index) & 1) == 1 }
        place = lambda do |x_position, y_position, is_dark|
          grid[y_position][x_position] = is_dark
          @is_function[y_position][x_position] = true
        end
        (0..5).each { |index| place.call(8, index, bit.call(index)) }
        place.call(8, 7, bit.call(6))
        place.call(8, 8, bit.call(7))
        place.call(7, 8, bit.call(8))
        (9..14).each { |index| place.call(14 - index, 8, bit.call(index)) }
        (0..7).each { |index| place.call(@size - 1 - index, 8, bit.call(index)) }
        (8..14).each { |index| place.call(8, @size - 15 + index, bit.call(index)) }
        place.call(8, @size - 8, true)
      end

      def data_codewords
        data_per_block, blocks, = BLOCKS_BY_VERSION[@version]
        total = data_per_block * blocks
        bits = [0b0100, 4], [@bytes.size, 8]
        bits += @bytes.map { |byte| [byte, 8] }
        stream = bits.map { |(value, length)| value.to_s(2).rjust(length, "0") }.join
        stream << "0" * [4, total * 8 - stream.size].min
        stream << "0" * ((8 - stream.size % 8) % 8)
        list = stream.scan(/.{8}/).map { |byte| byte.to_i(2) }
        pad = [0xEC, 0x11]
        list << pad[(list.size - stream.size / 8) % 2] while list.size < total
        list
      end

      def interleave(list_of_data)
        data_per_block, blocks, ec_per_block = BLOCKS_BY_VERSION[@version]
        list_of_blocks = list_of_data.each_slice(data_per_block).to_a
        list_of_ec = list_of_blocks.map { |block| reed_solomon(block, ec_per_block) }
        (0...data_per_block).flat_map { |index| list_of_blocks.map { |block| block[index] } } +
          (0...ec_per_block).flat_map { |index| list_of_ec.map { |ec| ec[index] } }.first(ec_per_block * blocks)
      end

      def gf_multiply(left, right)
        product = 0
        7.downto(0) do |index|
          product = (product << 1) ^ ((product >> 7) * 0x11D)
          product ^= ((right >> index) & 1) * left
        end
        product
      end

      def reed_solomon(data, degree)
        divisor = Array.new(degree, 0)
        divisor[-1] = 1
        root = 1
        degree.times do
          degree.times do |index|
            divisor[index] = gf_multiply(divisor[index], root)
            divisor[index] ^= divisor[index + 1] if index + 1 < degree
          end
          root = gf_multiply(root, 0x02)
        end
        result = Array.new(degree, 0)
        data.each do |byte|
          factor = byte ^ result.shift
          result << 0
          divisor.each_with_index { |coefficient, index| result[index] ^= gf_multiply(coefficient, factor) }
        end
        result
      end

      def draw_codewords(codewords)
        bit_index = 0
        total_bits = codewords.size * 8
        right = @size - 1
        while right >= 1
          right = 5 if right == 6
          @size.times do |vertical|
            2.times do |offset|
              module_x = right - offset
              is_upward = ((right + 1) & 2).zero?
              module_y = is_upward ? @size - 1 - vertical : vertical
              next if @is_function[module_y][module_x]
              is_dark = bit_index < total_bits && ((codewords[bit_index >> 3] >> (7 - (bit_index & 7))) & 1) == 1
              @modules[module_y][module_x] = is_dark
              bit_index += 1
            end
          end
          right -= 2
        end
      end

      def masked(mask)
        @modules.each_with_index.map do |row, module_y|
          row.each_with_index.map do |is_dark, module_x|
            next is_dark if @is_function[module_y][module_x]
            invert = case mask
                     when 0 then (module_x + module_y).even?
                     when 1 then module_y.even?
                     when 2 then (module_x % 3).zero?
                     when 3 then ((module_x + module_y) % 3).zero?
                     when 4 then ((module_x / 3 + module_y / 2) % 2).zero?
                     when 5 then (module_x * module_y % 2 + module_x * module_y % 3).zero?
                     when 6 then ((module_x * module_y % 2 + module_x * module_y % 3) % 2).zero?
                     else (((module_x + module_y) % 2 + module_x * module_y % 3) % 2).zero?
                     end
            invert ? !is_dark : is_dark
          end
        end.tap { |grid| draw_format_bits(mask, grid) }
      end

      # The four standard penalty rules, for choosing the mask.
      def penalty(grid)
        score = 0
        lines = grid + grid.transpose
        lines.each do |line|
          line.chunk { |is_dark| is_dark }.each { |(_, run)| score += run.size - 2 if run.size >= 5 }
          text = line.map { |is_dark| is_dark ? "1" : "0" }.join
          score += 40 * (text.scan(/(?=10111010000|00001011101)/).size)
        end
        (0...@size - 1).each do |module_y|
          (0...@size - 1).each do |module_x|
            color = grid[module_y][module_x]
            score += 3 if grid[module_y][module_x + 1] == color && grid[module_y + 1][module_x] == color && grid[module_y + 1][module_x + 1] == color
          end
        end
        dark = grid.flatten.count(true)
        score + ((dark * 20 - @size * @size * 10).abs / (@size * @size)) * 10
      end
    end
  end
end
