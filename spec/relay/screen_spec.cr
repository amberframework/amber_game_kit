require "./spec_helper"

include AmberGameKit::Relay

private SCREEN_SPEC_KIND = MessageKind.new("rtc_status", 64, SenderRole::Guest, Delivery::ToHost, 2.0, 4)

# kit#8 item 6: a seated phone and a watcher keep their screen state in
# one place, `Screen`, and each behaves the same through it.
describe Screen do
  {
    "a seat"    => ->(now : Time::Instant) { Seat.new("guest0", memory_socket[0], now).as(Screen) },
    "a watcher" => ->(now : Time::Instant) { Watcher.new("tv-000000000000", memory_socket[0], now).as(Screen) },
  }.each do |description, make_screen|
    context description do
      it "starts on the relay, with its TURN credentials minted when it arrived" do
        arrived_at = Time.instant
        screen = make_screen.call(arrived_at)
        screen.connection_path.should eq(ConnectionPath::RelayOnly)
        screen.relay_feeds?.should be_true
        screen.credentials_minted_at.should eq(arrived_at)
      end

      it "is fed by the relay on RelayOnly only, not on either data channel path" do
        screen = make_screen.call(Time.instant)
        {ConnectionPath::Direct => false, ConnectionPath::Turn => false, ConnectionPath::RelayOnly => true}.each do |path, is_relay_fed|
          screen.connection_path = path
          screen.relay_feeds?.should eq(is_relay_fed)
        end
      end

      it "keeps one allowance per kind for the life of the screen" do
        now = Time.instant
        screen = make_screen.call(now)
        first = screen.kind_allowance(SCREEN_SPEC_KIND, now)
        screen.kind_allowance(SCREEN_SPEC_KIND, now + 1.second).should be(first)
      end
    end
  end
end
