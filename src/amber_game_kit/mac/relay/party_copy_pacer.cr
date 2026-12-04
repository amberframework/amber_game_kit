module AmberGameKit::Mac
  # Paces a host's `party_copy` sends inside the relay's allowance for the
  # room, as the page's `web/kit/party_copy_pacer.js` does. The relay lets a
  # room send one party copy per 30 s with a burst of 2 (`MessageKind`
  # `party_copy`, a per-room bucket that starts full and refills
  # continuously) and drops a copy past that without a word. The Mac cannot
  # see the relay's bucket, so it keeps the same bucket and sends only what
  # the relay will pass.
  #
  # With `keeps_one_for_handoff?` (the default) an ordinary copy (every
  # party_copy_every_ms, a player joining) is due only while the whole burst
  # is there, so one copy always stays in reserve; the final copy when the
  # app quits may spend it. A copy that is not due is held: `copy_waiting?`
  # answers true until a copy is sent, and the room link sends it once
  # `copy_due?` answers true again.
  #
  # The relay counts per room, not per host: a Mac promoted to host calls
  # `note_room_taken_over`, which counts the room's whole allowance as spent
  # by the host before it, so its first copies wait for the refill instead
  # of being dropped.
  #
  # How the bound is kept: the relay's bucket is capped, so its deficit when
  # a copy arrives is the largest, over each copy j sent since, of (copies
  # from j on) x every_ms - (time since copy j arrived). Each copy is taken
  # as reaching the relay as late as margin_ms after it was sent (1 ms later
  # still, for the relay's floating-point sums), and the copy about to go as
  # early as now, which gives the relay's allowance its lowest possible
  # value; a copy goes only when even that value has room.
  class PartyCopyPacer
    EVERY_MS  = 30_000.0
    BURST     =        2
    MARGIN_MS =    500.0
    SLACK_MS  =      1.0

    getter every_ms : Float64
    getter burst : Int32
    getter margin_ms : Float64
    getter? keeps_one_for_handoff : Bool
    # When each recent copy was sent (the room's, as far as this Mac knows), oldest first.
    @list_of_sent_at_ms = [] of Float64
    getter sent_count : Int32 = 0
    # True while a copy was held back and none has gone since.
    getter? copy_waiting : Bool = false

    def initialize(*, @every_ms : Float64 = EVERY_MS, @burst : Int32 = BURST, @margin_ms : Float64 = MARGIN_MS,
                   @keeps_one_for_handoff : Bool = true)
    end

    # A copy of the send times, oldest first; editing it leaves the pacer's history alone.
    def list_of_sent_at_ms : Array(Float64)
      @list_of_sent_at_ms.dup
    end

    # The most the relay's bucket can be short of full (in ms of refill)
    # when a copy sent at *now_ms* reaches it.
    def worst_deficit_ms_at(now_ms : Float64) : Float64
      deficit = 0.0
      count = @list_of_sent_at_ms.size
      @list_of_sent_at_ms.each_with_index do |sent_at_ms, index|
        since_arrival_ms = {0.0, now_ms - sent_at_ms - @margin_ms - SLACK_MS}.max
        deficit = {deficit, (count - index) * @every_ms - since_arrival_ms}.max
      end
      deficit
    end

    # Whether *count* copies may go at *now_ms*.
    def allowance_for?(count : Int32, now_ms : Float64) : Bool
      worst_deficit_ms_at(now_ms) <= (@burst - count) * @every_ms
    end

    # Whether an ordinary copy may go at *now_ms*. One that may not is held
    # (`copy_waiting?`) until a copy goes.
    def copy_due?(now_ms : Float64) : Bool
      is_due = allowance_for?(@keeps_one_for_handoff ? @burst : 1, now_ms)
      @copy_waiting = true unless is_due
      is_due
    end

    # Whether a copy that may spend the reserve (the final copy when the app
    # quits) may go at *now_ms*.
    def reserve_copy_due?(now_ms : Float64) : Bool
      allowance_for?(1, now_ms)
    end

    # A copy went at *now_ms*: it spends one, and any held copy is answered
    # by it. The oldest copy stops counting once a later copy k places on
    # always weighs at least as much (sent k refills after it, plus the
    # margin and the slack).
    def note_copy_sent(now_ms : Float64) : Nil
      @list_of_sent_at_ms << now_ms
      while @list_of_sent_at_ms.size > 1 && oldest_outweighed?
        @list_of_sent_at_ms.shift
      end
      @copy_waiting = false
      @sent_count += 1
    end

    # This Mac became host of a room another host was playing in at
    # *now_ms*: the room's allowance may be spent, so it counts as spent.
    # The relay's bucket is never more than one burst short, so the copies
    # counted before that moment no longer matter and a second call at the
    # same moment changes nothing; copies sent within the last margin_ms
    # still count.
    def note_room_taken_over(now_ms : Float64) : Nil
      spent_at_ms = now_ms - @margin_ms
      list_of_recent = @list_of_sent_at_ms.select { |sent_at_ms| sent_at_ms > spent_at_ms }
      @list_of_sent_at_ms = Array.new(@burst, spent_at_ms) + list_of_recent
    end

    private def oldest_outweighed? : Bool
      oldest_ms = @list_of_sent_at_ms.first
      @list_of_sent_at_ms.each_with_index.any? do |sent_at_ms, index|
        index > 0 && sent_at_ms - oldest_ms >= index * @every_ms + @margin_ms + SLACK_MS
      end
    end
  end
end
