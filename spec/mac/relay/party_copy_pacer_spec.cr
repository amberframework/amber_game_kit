require "../spec_helper"

# The page's web/spec/party_copy_pacer_spec.js, for the Mac's pacer.

private alias Mac = AmberGameKit::Mac

private EVERY_MS  = Mac::PartyCopyPacer::EVERY_MS
private BURST     = Mac::PartyCopyPacer::BURST
private MARGIN_MS = Mac::PartyCopyPacer::MARGIN_MS

# The relay's per-room `party_copy` allowance as kind_allowance.cr keeps it:
# starts full at the burst and refills continuously at one per 30 s.
private class RelayRoomAllowance
  @tokens : Float64 = BURST.to_f

  def initialize(@refilled_at_ms : Float64)
  end

  def spend?(now_ms : Float64) : Bool
    @tokens = {BURST.to_f, @tokens + (now_ms - @refilled_at_ms) / EVERY_MS}.min
    @refilled_at_ms = now_ms
    return false if @tokens < 1
    @tokens -= 1
    true
  end
end

private record CopySend, reason : String, at_ms : Float64, passed : Bool

# A host's sends through the pacer, each checked against the relay.
# The proc gives how late the nth copy reaches the relay; copies arrive in order.
private class PacedHost
  getter pacer : Mac::PartyCopyPacer
  getter list_of_sends = [] of CopySend
  getter clock_ms : Float64
  @last_arrival_ms : Float64 = -Float64::INFINITY

  def initialize(@clock_ms : Float64 = 1000.0, @delay_ms : Proc(Int32, Float64) = ->(_n : Int32) { 0.0 }, keeps_one_for_handoff : Bool = true)
    @pacer = Mac::PartyCopyPacer.new(keeps_one_for_handoff: keeps_one_for_handoff)
    @relay = RelayRoomAllowance.new(@clock_ms)
  end

  def advance(ms : Float64) : Nil
    @clock_ms += ms
  end

  def ordinary_copy(reason : String) : Bool
    return false unless @pacer.copy_due?(@clock_ms)
    send(reason)
    true
  end

  def final_copy : Bool
    return false unless @pacer.reserve_copy_due?(@clock_ms)
    send("quit")
    true
  end

  # The frame loop: a held copy goes once one is due.
  def frame : Nil
    ordinary_copy("held") if @pacer.copy_waiting?
  end

  private def send(reason : String) : Nil
    @last_arrival_ms = {@last_arrival_ms, @clock_ms + @delay_ms.call(@list_of_sends.size)}.max
    @list_of_sends << CopySend.new(reason, @clock_ms, @relay.spend?(@last_arrival_ms))
    @pacer.note_copy_sent(@clock_ms)
  end
end

describe Mac::PartyCopyPacer do
  it "names the relay's party_copy allowance: one per 30 s, burst 2" do
    pacer = Mac::PartyCopyPacer.new
    {pacer.every_ms, pacer.burst, pacer.keeps_one_for_handoff?}.should eq({30_000.0, 2, true})
    pacer.copy_waiting?.should be_false
  end

  it "keeps two joins in a row and a quit inside the room's allowance with the final copy sent" do
    host = PacedHost.new
    host.ordinary_copy("first join").should be_true
    host.advance(200.0)
    host.ordinary_copy("second join").should be_false
    host.pacer.copy_waiting?.should be_true
    host.advance(200.0)
    host.final_copy.should be_true
    host.list_of_sends.map(&.reason).should eq ["first join", "quit"]
    host.list_of_sends.all?(&.passed).should be_true
    host.pacer.copy_waiting?.should be_false
    host.pacer.reserve_copy_due?(host.clock_ms).should be_false
  end

  it "sends a held copy when the allowance refills, and the relay passes every copy" do
    host = PacedHost.new
    host.ordinary_copy("first join")
    host.advance(1000.0)
    host.ordinary_copy("second join").should be_false
    (40_000 // 16).times do
      host.advance(16.0)
      host.frame
    end
    host.list_of_sends.map(&.reason).should eq ["first join", "held"]
    held_after_ms = host.list_of_sends[1].at_ms - host.list_of_sends[0].at_ms
    held_after_ms.should be > EVERY_MS - 1
    held_after_ms.should be < EVERY_MS + MARGIN_MS + 20
    host.list_of_sends.all?(&.passed).should be_true
    host.pacer.copy_waiting?.should be_false
    host.final_copy.should be_true
    host.list_of_sends.all?(&.passed).should be_true
  end

  {true, false}.each do |keeps_one_for_handoff|
    {
      {"with every copy on time", ->(_n : Int32) { 0.0 }},
      {"with copies reaching the relay up to the margin late", ->(n : Int32) { n % 3 == 0 ? MARGIN_MS : ((n * 37) % 200).to_f }},
    }.each do |label, delay_ms|
      it "never sends past the relay's allowance in a busy room, #{label}, keeps_one_for_handoff #{keeps_one_for_handoff}" do
        host = PacedHost.new(1000.0, delay_ms, keeps_one_for_handoff)
        last_every_at = -Float64::INFINITY
        at = 0
        while at < 10 * 60_000
          host.advance(50.0)
          last_every_at = at.to_f if at - last_every_at >= EVERY_MS && host.ordinary_copy("every 30 s")
          host.ordinary_copy("join") if at % 7_000 == 0
          host.final_copy if at % 95_000 == 0
          host.frame
          at += 50
        end
        host.list_of_sends.size.should be > 19
        host.list_of_sends.reject(&.passed).should be_empty
      end
    end
  end

  it "lets an ordinary copy spend the whole burst without keeps_one_for_handoff" do
    pacer = Mac::PartyCopyPacer.new(keeps_one_for_handoff: false)
    clock_ms = 0.0
    pacer.copy_due?(clock_ms).should be_true
    pacer.note_copy_sent(clock_ms)
    pacer.copy_due?(clock_ms).should be_true
    pacer.note_copy_sent(clock_ms)
    pacer.copy_due?(clock_ms).should be_false
    clock_ms += EVERY_MS - 1
    pacer.copy_due?(clock_ms).should be_false
    clock_ms += MARGIN_MS + 2
    pacer.copy_due?(clock_ms).should be_true
  end

  describe "#note_room_taken_over" do
    it "sends nothing the relay drops after taking over a room whose allowance the host before spent" do
      relay = RelayRoomAllowance.new(0.0)
      relay.spend?(4000.0).should be_true
      relay.spend?(4100.0).should be_true
      clock_ms = 5000.0
      pacer = Mac::PartyCopyPacer.new
      pacer.note_room_taken_over(clock_ms)
      list_of_passed = [] of Bool
      while clock_ms < 5000.0 + 3 * EVERY_MS
        if pacer.copy_due?(clock_ms)
          list_of_passed << relay.spend?(clock_ms)
          pacer.note_copy_sent(clock_ms)
        elsif pacer.reserve_copy_due?(clock_ms) && clock_ms.to_i % 10_000 == 0
          list_of_passed << relay.spend?(clock_ms)
          pacer.note_copy_sent(clock_ms)
        end
        clock_ms += 50.0
      end
      list_of_passed.size.should be > 1
      list_of_passed.all?.should be_true
    end

    it "hands out a copy of its send times, so a caller cannot edit its history" do
      pacer = Mac::PartyCopyPacer.new
      pacer.note_copy_sent(1_000.0)
      pacer.list_of_sent_at_ms << 2_000.0
      pacer.list_of_sent_at_ms.should eq [1_000.0]
    end

    it "counts the room's allowance as spent once, however often it is called" do
      {1, 2, 5}.each do |calls|
        clock_ms = 10_000.0
        pacer = Mac::PartyCopyPacer.new
        pacer.note_copy_sent(clock_ms - 20_000)
        calls.times { pacer.note_room_taken_over(clock_ms) }
        pacer.list_of_sent_at_ms.size.should eq BURST
        clock_ms += EVERY_MS + 1
        {calls, pacer.reserve_copy_due?(clock_ms)}.should eq({calls, true})
        {calls, pacer.copy_due?(clock_ms)}.should eq({calls, false})
        clock_ms += EVERY_MS
        {calls, pacer.copy_due?(clock_ms)}.should eq({calls, true})
      end
    end

    it "never pushes the hold past one burst when reconnects each take the room over again" do
      clock_ms = 0.0
      pacer = Mac::PartyCopyPacer.new
      10.times do
        pacer.note_room_taken_over(clock_ms)
        clock_ms += 1000.0
      end
      clock_ms += 2 * EVERY_MS + 1
      pacer.copy_due?(clock_ms).should be_true
    end
  end

  it "counts a copy that reached the relay late against copies sent soon after the next refill, in both modes" do
    {true, false}.each do |keeps_one_for_handoff|
      gap_ms = 0
      while gap_ms <= 1200
        host = PacedHost.new(0.0, ->(n : Int32) { n == 0 ? MARGIN_MS : 0.0 }, keeps_one_for_handoff)
        host.ordinary_copy("first")
        host.advance(EVERY_MS)
        host.ordinary_copy("second") || host.final_copy
        host.advance(gap_ms.to_f)
        host.ordinary_copy("third") || host.final_copy
        host.advance(1.0)
        host.final_copy
        {keeps_one_for_handoff, gap_ms, host.list_of_sends.reject(&.passed)}.should eq({keeps_one_for_handoff, gap_ms, [] of CopySend})
        gap_ms += 3
      end
    end
  end

  it "lets a copy that may spend the reserve go, and never more than the relay allows" do
    host = PacedHost.new
    host.ordinary_copy("join")
    host.advance(3000.0)
    host.ordinary_copy("new stint").should be_false
    host.pacer.reserve_copy_due?(host.clock_ms).should be_true
    host.final_copy
    host.pacer.reserve_copy_due?(host.clock_ms).should be_false
    host.list_of_sends.all?(&.passed).should be_true
  end
end
