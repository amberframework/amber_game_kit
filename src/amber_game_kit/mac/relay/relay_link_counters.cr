module AmberGameKit::Mac
  # What the relay link counted this run, for the room report and the logs.
  class RelayLinkCounters
    # The relay's text "ping" (Amber's 30 s heartbeat).
    property server_pings_received : Int64 = 0
    # Texts that do not start with `{`.
    property texts_dropped : Int64 = 0
    # Texts that start with `{` but are no envelope.
    property texts_unreadable : Int64 = 0
    # Texts larger than the relay's `max_message_bytes`.
    property texts_oversized : Int64 = 0
    # Opens the opener answered nil (a refused URL or no free socket slot).
    property no_free_slot : Int64 = 0
    property pings_sent : Int64 = 0
    property pongs_received : Int64 = 0
    property pong_timeouts : Int64 = 0
    property wakes_seen : Int64 = 0
    getter received_count_by_kind : Hash(String, Int64) = {} of String => Int64
  end
end
