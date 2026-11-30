module AmberGameKit::Bridge
  # The one buffer the page writes UTF-8 into before a call that takes a length.
  class InputBuffer
    DEFAULT_CAPACITY = 524_288

    getter capacity : Int32
    getter bytes : Bytes

    def initialize(@capacity : Int32 = DEFAULT_CAPACITY)
      @bytes = Bytes.new(@capacity)
    end

    def to_unsafe : UInt8*
      bytes.to_unsafe
    end

    # The first *length* bytes as text; a length outside the buffer is clamped.
    def text(length : Int32) : String
      String.new(bytes[0, length.clamp(0, capacity)])
    end

    # Copies *text* in as the page would (used by specs and native hosts).
    def write(text : String) : Int32
      length = Math.min(text.bytesize, capacity)
      text.to_slice[0, length].copy_to(bytes)
      length
    end
  end
end
