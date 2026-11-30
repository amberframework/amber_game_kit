module AmberGameKit::Bridge
  # The eight Float64 slots `_step` answers, reused on every call so a step
  # allocates nothing: [x, y, column, row, on_doorway (0/1), destination,
  # arrival_x, arrival_y]. The page's wrapper turns them into named fields.
  class StepResult
    SLOT_COUNT = 8

    getter slots : Slice(Float64) = Slice(Float64).new(SLOT_COUNT, 0.0)

    def record(feet : Movement::Point, column : Int32, row : Int32, doorway : Movement::Doorway?) : StepResult
      slots[0] = feet.x
      slots[1] = feet.y
      slots[2] = column.to_f
      slots[3] = row.to_f
      if doorway
        slots[4] = 1.0
        slots[5] = doorway.destination.to_f
        slots[6] = doorway.arrival_x
        slots[7] = doorway.arrival_y
      else
        slots[4] = 0.0
        slots[5] = 0.0
        slots[6] = 0.0
        slots[7] = 0.0
      end
      self
    end

    def to_unsafe : Float64*
      slots.to_unsafe
    end
  end
end
