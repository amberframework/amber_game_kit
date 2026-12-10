require_relative "spec_helper"
require_relative "../owned_process_group"

describe AmberGameKit::Tooling::OwnedProcessGroup do
  include ToolingSpecHelper

  it "stops the whole group, a child the wrapper shell started included" do
    child_mark, leader_mark = rand(70_000..84_999), rand(85_000..99_999)
    relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sh", "-c", "/bin/sleep #{child_mark} & exec /bin/sleep #{leader_mark}"])
    deadline = Time.now + 5
    sleep 0.05 while pids_running_sleep(child_mark).empty? && Time.now < deadline
    assert relay.running?
    relay.stop
    refute relay.running?
    assert_empty pids_running_sleep(child_mark)
    assert_empty pids_running_sleep(leader_mark)
    relay.stop
  end

  it "after the command ends by itself, ends what it left running in its group" do
    mark = rand(70_000..99_999)
    relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sh", "-c", "/bin/sleep #{mark} & sleep 0.3; exit 4"], grace_seconds: 2)
    status = relay.wait
    assert_equal 4, status.exitstatus
    assert_empty pids_running_sleep(mark)
  end

  it "keeps the lifeline out of the command, so only the owner's end releases it" do
    mark = rand(70_000..99_999)
    # Its standard streams are /dev/null, so any pipe it holds would be the lifeline.
    relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sh", "-c", "exec /bin/sleep #{mark}"],
                                                           in: File::NULL, out: File::NULL, err: File::NULL)
    sleep 0.5
    refute_empty pids_running_sleep(mark)
    lsof_output = IO.popen(["/usr/sbin/lsof", "-a", "-p", pids_running_sleep(mark).first.to_s, "-d", "0-20", "-Ft"], &:read)
    refute_includes lsof_output.lines.map(&:chomp), "tPIPE"
    relay.stop
  end
end
