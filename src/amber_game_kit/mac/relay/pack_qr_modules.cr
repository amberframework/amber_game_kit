module AmberGameKit::Mac
  # When the QR code goes to the shim, then its rows become one byte per
  # module, row-major, 1 dark, as `game_shell_set_invite` reads them.
  struct PackQrModules
    def initialize(@list_of_rows : Array(Array(Bool)))
    end

    def perform : Bytes
      module_count = @list_of_rows.size
      modules = Bytes.new(module_count * module_count)
      @list_of_rows.each_with_index do |row, row_index|
        row.each_with_index { |is_dark, column| modules[row_index * module_count + column] = is_dark ? 1_u8 : 0_u8 }
      end
      modules
    end

    def self.side_of(modules : Bytes) : Int32
      Math.isqrt(modules.size)
    end
  end
end
