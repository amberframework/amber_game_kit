require "../error"

module AmberGameKit::Invite
  # The text needs more than a version 10 symbol holds at level M (213 bytes).
  class TextTooLongForQrCode < AmberGameKit::Error
  end

  # The QR modules for a text, row-major, true = dark: a line-by-line port of
  # the page's `makeQr` (web/kit/invite.js), so the page and a native screen
  # draw the same symbol. Byte mode, error correction level M, versions 1 to
  # 10, and the mask chosen by the page's own penalty (runs, 2x2 blocks and
  # balance as makeQr scores them, which is not the full ISO/IEC 18004 rule
  # set). No quiet zone: the painter adds it.
  class MakeQrModules
    HIGHEST_VERSION = 10
    MASK_COUNT      =  8

    # Per version: EC codewords per block, blocks in group 1, data codewords
    # each, blocks in group 2, data codewords each (makeQr's BLOCKS_M).
    LIST_OF_BLOCK_LAYOUTS_BY_VERSION = [
      {0, 0, 0, 0, 0},
      {10, 1, 16, 0, 0}, {16, 1, 28, 0, 0}, {26, 1, 44, 0, 0}, {18, 2, 32, 0, 0}, {24, 2, 43, 0, 0},
      {16, 4, 27, 0, 0}, {18, 4, 31, 0, 0}, {22, 2, 38, 2, 39}, {22, 3, 36, 2, 37}, {26, 4, 43, 1, 44},
    ]

    # Per version: the alignment pattern centers (makeQr's ALIGNMENT).
    LIST_OF_ALIGNMENT_CENTERS_BY_VERSION = [
      [] of Int32, [] of Int32, [6, 18], [6, 22], [6, 26], [6, 30], [6, 34], [6, 22, 38], [6, 24, 42], [6, 26, 46], [6, 28, 50],
    ]

    def initialize(@text : String)
    end

    def perform : Array(Array(Bool))
      list_of_bytes = @text.to_slice.to_a.map(&.to_i32)
      version = smallest_version_holding(list_of_bytes.size)
      size = version * 4 + 17
      list_of_codewords = encode_codewords(list_of_bytes, version)
      best_modules = [] of Array(Bool)
      best_score = Int32::MAX
      MASK_COUNT.times do |mask|
        modules = make_grid(size)
        reserved = make_grid(size)
        draw_function_patterns(version, modules, reserved)
        draw_codewords(list_of_codewords, modules, reserved)
        apply_mask(mask, modules, reserved)
        draw_format_bits(mask, modules, reserved)
        score = score_penalty(modules)
        if score < best_score
          best_score = score
          best_modules = modules
        end
      end
      best_modules
    end

    private def smallest_version_holding(byte_count : Int32) : Int32
      version = 1
      while version <= HIGHEST_VERSION && data_capacity(version) < byte_count + (version < 10 ? 2 : 3)
        version += 1
      end
      raise TextTooLongForQrCode.new("#{byte_count} bytes is too long for a version #{HIGHEST_VERSION} QR code at level M") if version > HIGHEST_VERSION
      version
    end

    private def data_capacity(version : Int32) : Int32
      layout = LIST_OF_BLOCK_LAYOUTS_BY_VERSION[version]
      layout[1] * layout[2] + layout[3] * layout[4]
    end

    private def multiply_in_galois_field(left_factor : Int32, right_factor : Int32) : Int32
      product = 0
      7.downto(0) do |bit_index|
        product = (product << 1) ^ ((product >> 7) * 0x11d)
        product ^= ((right_factor >> bit_index) & 1) * left_factor
      end
      product & 0xff
    end

    private def reed_solomon_divisor(degree : Int32) : Array(Int32)
      result = Array(Int32).new(degree, 0)
      result[degree - 1] = 1
      root = 1
      degree.times do
        result.size.times do |j|
          result[j] = multiply_in_galois_field(result[j], root)
          result[j] ^= result[j + 1] if j + 1 < result.size
        end
        root = multiply_in_galois_field(root, 0x02)
      end
      result
    end

    private def reed_solomon_remainder(list_of_data : Array(Int32), divisor : Array(Int32)) : Array(Int32)
      result = Array(Int32).new(divisor.size, 0)
      list_of_data.each do |byte|
        factor = byte ^ result.shift
        result << 0
        divisor.each_with_index do |coefficient, i|
          result[i] ^= multiply_in_galois_field(coefficient, factor)
        end
      end
      result
    end

    private def encode_codewords(list_of_bytes : Array(Int32), version : Int32) : Array(Int32)
      list_of_bits = [] of Int32
      push_bits = ->(value : Int32, length : Int32) do
        (length - 1).downto(0) { |i| list_of_bits << ((value >> i) & 1) }
      end
      push_bits.call(4, 4)
      push_bits.call(list_of_bytes.size, version < 10 ? 8 : 16)
      list_of_bytes.each { |byte| push_bits.call(byte, 8) }
      capacity_bits = data_capacity(version) * 8
      push_bits.call(0, Math.min(4, capacity_bits - list_of_bits.size))
      until list_of_bits.size % 8 == 0
        list_of_bits << 0
      end

      list_of_data = list_of_bits.each_slice(8).map { |eight_bits| eight_bits.reduce(0) { |value, bit| (value << 1) | bit } }.to_a
      pad = 0xec
      while list_of_data.size < data_capacity(version)
        list_of_data << pad
        pad ^= 0xec ^ 0x11
      end

      layout = LIST_OF_BLOCK_LAYOUTS_BY_VERSION[version]
      ec_codewords_per_block = layout[0]
      divisor = reed_solomon_divisor(ec_codewords_per_block)
      list_of_data_blocks = [] of Array(Int32)
      list_of_ec_blocks = [] of Array(Int32)
      offset = 0
      2.times do |group|
        block_count = layout[1 + group * 2]
        block_size = layout[2 + group * 2]
        block_count.times do
          block = list_of_data[offset, block_size]
          offset += block_size
          list_of_data_blocks << block
          list_of_ec_blocks << reed_solomon_remainder(block, divisor)
        end
      end

      list_of_codewords = [] of Int32
      longest = list_of_data_blocks.max_of(&.size)
      longest.times do |d|
        list_of_data_blocks.each { |block| list_of_codewords << block[d] if d < block.size }
      end
      ec_codewords_per_block.times do |e|
        list_of_ec_blocks.each { |block| list_of_codewords << block[e] }
      end
      list_of_codewords
    end

    private def make_grid(size : Int32) : Array(Array(Bool))
      Array.new(size) { Array.new(size, false) }
    end

    private def set_module(modules : Array(Array(Bool)), reserved : Array(Array(Bool)), x : Int32, y : Int32, is_dark : Bool) : Nil
      modules[y][x] = is_dark
      reserved[y][x] = true
    end

    private def draw_format_bits(mask : Int32, modules : Array(Array(Bool)), reserved : Array(Array(Bool))) : Nil
      size = modules.size
      format_data = (0 << 3) | mask # level M has format bits 00
      rem = format_data
      10.times { rem = (rem << 1) ^ ((rem >> 9) * 0x537) }
      bits = ((format_data << 10) | rem) ^ 0x5412
      is_bit_set = ->(n : Int32) { ((bits >> n) & 1) == 1 }
      (0..5).each { |bit_index| set_module(modules, reserved, 8, bit_index, is_bit_set.call(bit_index)) }
      set_module(modules, reserved, 8, 7, is_bit_set.call(6))
      set_module(modules, reserved, 8, 8, is_bit_set.call(7))
      set_module(modules, reserved, 7, 8, is_bit_set.call(8))
      (9...15).each { |bit_index| set_module(modules, reserved, 14 - bit_index, 8, is_bit_set.call(bit_index)) }
      (0...8).each { |bit_index| set_module(modules, reserved, size - 1 - bit_index, 8, is_bit_set.call(bit_index)) }
      (8...15).each { |bit_index| set_module(modules, reserved, 8, size - 15 + bit_index, is_bit_set.call(bit_index)) }
      set_module(modules, reserved, 8, size - 8, true)
    end

    private def draw_function_patterns(version : Int32, modules : Array(Array(Bool)), reserved : Array(Array(Bool))) : Nil
      size = modules.size
      size.times do |timing_index|
        set_module(modules, reserved, 6, timing_index, timing_index.even?)
        set_module(modules, reserved, timing_index, 6, timing_index.even?)
      end
      [{3, 3}, {size - 4, 3}, {3, size - 4}].each do |center|
        (-4..4).each do |dy|
          (-4..4).each do |dx|
            column = center[0] + dx
            row = center[1] + dy
            next if column < 0 || row < 0 || column >= size || row >= size
            distance = Math.max(dx.abs, dy.abs)
            set_module(modules, reserved, column, row, distance != 2 && distance != 4)
          end
        end
      end
      list_of_positions = LIST_OF_ALIGNMENT_CENTERS_BY_VERSION[version]
      last = list_of_positions.size - 1
      list_of_positions.each_with_index do |ay, row_index|
        list_of_positions.each_with_index do |ax, column_index|
          next if (row_index == 0 && column_index == 0) || (row_index == 0 && column_index == last) || (row_index == last && column_index == 0)
          (-2..2).each do |dy|
            (-2..2).each { |dx| set_module(modules, reserved, ax + dx, ay + dy, Math.max(dx.abs, dy.abs) != 1) }
          end
        end
      end
      draw_format_bits(0, modules, reserved)
      draw_version_information(version, modules, reserved) if version >= 7
    end

    private def draw_version_information(version : Int32, modules : Array(Array(Bool)), reserved : Array(Array(Bool))) : Nil
      size = modules.size
      rem = version
      12.times { rem = (rem << 1) ^ ((rem >> 11) * 0x1f25) }
      bits = (version << 12) | rem
      18.times do |bit_index|
        is_dark = ((bits >> bit_index) & 1) == 1
        far_coordinate = size - 11 + (bit_index % 3)
        near_coordinate = bit_index // 3
        set_module(modules, reserved, far_coordinate, near_coordinate, is_dark)
        set_module(modules, reserved, near_coordinate, far_coordinate, is_dark)
      end
    end

    private def draw_codewords(list_of_codewords : Array(Int32), modules : Array(Array(Bool)), reserved : Array(Array(Bool))) : Nil
      size = modules.size
      bit_count = list_of_codewords.size * 8
      bit_index = 0
      right_column = size - 1
      while right_column >= 1
        right_column = 5 if right_column == 6
        size.times do |vertical_step|
          2.times do |column_step|
            column = right_column - column_step
            is_upward = ((right_column + 1) & 2) == 0
            row = is_upward ? size - 1 - vertical_step : vertical_step
            if !reserved[row][column] && bit_index < bit_count
              modules[row][column] = ((list_of_codewords[bit_index >> 3] >> (7 - (bit_index & 7))) & 1) == 1
              bit_index += 1
            end
          end
        end
        right_column -= 2
      end
    end

    private def does_mask_hit?(mask : Int32, column : Int32, row : Int32) : Bool
      case mask
      when 0 then (column + row) % 2 == 0
      when 1 then row % 2 == 0
      when 2 then column % 3 == 0
      when 3 then (column + row) % 3 == 0
      when 4 then (column // 3 + row // 2) % 2 == 0
      when 5 then ((column * row) % 2) + ((column * row) % 3) == 0
      when 6 then (((column * row) % 2) + ((column * row) % 3)) % 2 == 0
      else        (((column + row) % 2) + ((column * row) % 3)) % 2 == 0
      end
    end

    private def apply_mask(mask : Int32, modules : Array(Array(Bool)), reserved : Array(Array(Bool))) : Nil
      size = modules.size
      size.times do |row|
        size.times do |column|
          modules[row][column] = !modules[row][column] if !reserved[row][column] && does_mask_hit?(mask, column, row)
        end
      end
    end

    # makeQr's rough readability score (lower is better). Its column pass
    # walks modules[x][y] inside the row loop, so column y is scored as x
    # runs down it; kept exactly so both pick the same mask.
    private def score_penalty(modules : Array(Array(Bool))) : Int32
      size = modules.size
      score = 0
      dark_count = 0
      size.times do |y|
        run_in_row = 1
        run_in_column = 1
        size.times do |x|
          dark_count += 1 if modules[y][x]
          if x > 0
            if modules[y][x] == modules[y][x - 1]
              run_in_row += 1
              score += run_penalty(run_in_row)
            else
              run_in_row = 1
            end
            if modules[x][y] == modules[x - 1][y]
              run_in_column += 1
              score += run_penalty(run_in_column)
            else
              run_in_column = 1
            end
          end
          if x > 0 && y > 0
            color = modules[y][x]
            score += 3 if color == modules[y][x - 1] && color == modules[y - 1][x] && color == modules[y - 1][x - 1]
          end
        end
      end
      area = size * size
      score + ((dark_count * 20 - area * 10).abs // area) * 10
    end

    private def run_penalty(run_length : Int32) : Int32
      return 3 if run_length == 5
      return 1 if run_length > 5
      0
    end
  end
end
