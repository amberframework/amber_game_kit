module AmberGameKit::Mac
  # A rectangle in recording pixels (the QR code in the invite still).
  struct RecordingRectangle
    include JSON::Serializable

    getter left : Int32
    getter top : Int32
    getter width : Int32
    getter height : Int32

    def initialize(@left : Int32, @top : Int32, @width : Int32, @height : Int32)
    end
  end
end
