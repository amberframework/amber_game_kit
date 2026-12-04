module AmberGameKit::Mac
  # Opens relay sockets and counts system wakes.
  abstract class RelaySocketOpener
    abstract def open(url : String) : RelaySocket? # nil: refused URL or no free slot
    abstract def wake_count : Int64                # rises once per system wake
  end
end
