require "../spec_helper"

# The shared structs must keep the C layouts of mac/native/game_shell.h; the
# shim asserts the same sizes with _Static_assert (game_shell_relay.m).
describe "LibGameShell struct layouts" do
  it "lays out RelayStatus, RelayCounters and Rect as the shim does" do
    sizeof(LibGameShell::RelayStatus).should eq(28)
    sizeof(LibGameShell::RelayCounters).should eq(112)
    sizeof(LibGameShell::Rect).should eq(16)
    offsetof(LibGameShell::RelayCounters, @opens_started).should eq(8)
    offsetof(LibGameShell::RelayStatus, @pongs_received).should eq(24)
  end
end
