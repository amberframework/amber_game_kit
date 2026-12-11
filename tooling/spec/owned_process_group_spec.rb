require_relative "spec_helper"
require_relative "../owned_process_group"
require "rbconfig"
require "timeout"

describe AmberGameKit::Tooling::OwnedProcessGroup do
  include ToolingSpecHelper

  # A command that ignores TERM (SIG_IGN survives exec), shown by ps as `/bin/sleep MARK`.
  def term_ignoring_command(mark)
    ["/usr/bin/ruby", "-e", "trap('TERM', 'IGNORE'); exec('/bin/sleep', '#{mark}')"]
  end

  def wait_for_sleep(mark)
    deadline = Time.now + 5
    sleep 0.05 while pids_running_sleep(mark).empty? && Time.now < deadline
    refute_empty pids_running_sleep(mark), "/bin/sleep #{mark} never started"
  end

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  # Reaps the watcher of `relay` and returns its status. It gets 10 s (its start
  # allowance plus any grace these specs give, with room to spare); a watcher that
  # hangs fails the spec with Timeout::Error and is KILLed and reaped.
  def wait_for_the_watcher(relay)
    watcher_pid = relay.instance_variable_get(:@watcher_pid)
    watcher_status = nil
    Timeout.timeout(10) { _, watcher_status = Process.wait2(watcher_pid) }
    watcher_status
  ensure
    unless watcher_status
      Process.kill("KILL", watcher_pid) rescue nil
      Process.wait(watcher_pid) rescue nil
    end
  end

  # A Ruby owner in a child process that starts `command` with the given grace,
  # prints "ready", then runs `then_code`.
  def start_owner(command, grace_seconds, then_code)
    owner = <<~RUBY
      require #{File.expand_path("../owned_process_group", __dir__).inspect}
      relay = AmberGameKit::Tooling::OwnedProcessGroup.start(#{command.inspect}, grace_seconds: #{grace_seconds})
      puts "ready"
      STDOUT.flush
      #{then_code}
    RUBY
    io = IO.popen([RbConfig.ruby, "-e", owner])
    assert_equal "ready", io.gets.to_s.chomp
    io
  end

  it "stops the whole group, a child the wrapper shell started included" do
    child_mark, leader_mark = rand(70_000..84_999), rand(85_000..99_999)
    relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sh", "-c", "/bin/sleep #{child_mark} & exec /bin/sleep #{leader_mark}"])
    wait_for_sleep(child_mark)
    assert relay.running?
    relay.stop
    refute relay.running?
    assert_empty pids_running_sleep(child_mark)
    assert_empty pids_running_sleep(leader_mark)
    relay.stop
  end

  it "after the command ends by itself, ends what it left running in its group and returns its status" do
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
    wait_for_sleep(mark)
    lsof_output = IO.popen(["/usr/sbin/lsof", "-a", "-p", pids_running_sleep(mark).first.to_s, "-d", "0-20", "-Ft"], &:read)
    refute_includes lsof_output.lines.map(&:chomp), "tPIPE"
    relay.stop
  end

  describe "grace_seconds" do
    it "accepts a positive number of seconds, fractions included" do
      [0.5, Rational(1, 2), 1, 10].each do |grace_seconds|
        relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sleep", "30"], grace_seconds: grace_seconds)
        assert_equal grace_seconds, relay.grace_seconds
        relay.stop
      end
    end

    it "refuses nil, zero, a negative number, text and infinity before starting anything" do
      mark = rand(70_000..99_999)
      [nil, 0, -1, "10", Float::INFINITY].each do |grace_seconds|
        error = assert_raises(ArgumentError) do
          AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sleep", mark.to_s], grace_seconds: grace_seconds)
        end
        assert_equal "grace_seconds must be a positive number of seconds, got #{grace_seconds.inspect}", error.message
      end
      assert_empty pids_running_sleep(mark)
    end
  end

  describe "#stop at the grace (1 s)" do
    it "lets a command whose TERM cleanup ends just inside the grace exit by itself, with its own status" do
      relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/usr/bin/ruby", "-e", "trap('TERM') { sleep 0.7; exit 7 }; sleep 60"],
                                                             grace_seconds: 1)
      sleep 0.4 # its TERM handler is set
      started = Time.now
      relay.stop
      assert_operator Time.now - started, :<, 1.0
      assert_equal 7, relay.status.exitstatus
    end

    it "sends KILL to a command that ignores TERM at the grace, not before" do
      mark = rand(70_000..99_999)
      relay = AmberGameKit::Tooling::OwnedProcessGroup.start(term_ignoring_command(mark), grace_seconds: 1)
      wait_for_sleep(mark)
      alive_just_before_the_grace = nil
      watcher = Thread.new do
        sleep 0.8
        alive_just_before_the_grace = pids_running_sleep(mark).any?
      end
      started = Time.now
      relay.stop
      took = Time.now - started
      watcher.join
      assert alive_just_before_the_grace, "KILL came before the grace"
      assert_operator took, :>=, 1.0
      assert_operator took, :<, 1.5
      assert_equal 9, relay.status.termsig
      assert_empty pids_running_sleep(mark)
    end

    it "waits for a relay slow to leave on a playtest restart, up to the grace" do
      dir = Dir.mktmpdir
      FileUtils.mkdir_p(File.join(dir, "build"))
      File.write(File.join(dir, "index.html"), "ok")
      serve_command = ["/usr/bin/ruby", "-e", "File.open('starts.txt', 'a') { |file| file.puts 'started' }; trap('TERM') { sleep 1; exit 0 }; sleep 60"]
      require_relative "../playtest"
      server = AmberGameKit::Tooling::ServeGameWhileRunning.new(game_root: dir, serve_command: serve_command, url: "file://#{dir}/index.html")
      took = nil
      server.perform do |serving|
        sleep 0.4
        started = Time.now
        serving.restart
        took = Time.now - started
        sleep 0.4
      end
      assert_operator took, :>=, 1.0
      assert_operator took, :<, 3.0
      assert_equal ["started"] * 2, File.readlines(File.join(dir, "starts.txt"), chomp: true)
    ensure
      FileUtils.rm_rf(dir) if dir
    end
  end

  describe "the lifeline" do
    it "ends a TERM-ignoring relay at the grace after its owner is killed with KILL" do
      mark = rand(70_000..99_999)
      io = start_owner(term_ignoring_command(mark), 1, "sleep 600")
      wait_for_sleep(mark)
      Process.kill("KILL", io.pid)
      Process.wait(io.pid)
      killed_at = Time.now
      sleep 0.05 while pids_running_sleep(mark).any? && Time.now - killed_at < 3
      gone_after = Time.now - killed_at
      assert_empty pids_running_sleep(mark)
      # The watcher saw its lifeline end a moment before Process.wait returned here.
      assert_operator gone_after, :>=, 0.9, "the watcher sent KILL before the grace"
      assert_operator gone_after, :<, 1.6
    ensure
      io&.close
    end

    it "ends the group, and exits with its own status, when its lifeline ends without the stand-down byte" do
      mark = rand(70_000..99_999)
      relay = AmberGameKit::Tooling::OwnedProcessGroup.start(term_ignoring_command(mark), grace_seconds: 0.5)
      wait_for_sleep(mark)
      relay.instance_variable_get(:@lifeline_write).close # as when the owner dies
      watcher_status = wait_for_the_watcher(relay)
      assert_equal AmberGameKit::Tooling::OwnedProcessGroup::WATCHER_ENDED_THE_GROUP, watcher_status.exitstatus
      assert_empty pids_running_sleep(mark)
    ensure
      if relay
        # The leader is not reaped yet, so its pid and group id are still this spec's: a KILL
        # here reaches only what the watcher left running, then the reap is bounded.
        Process.kill("KILL", -relay.pid) rescue nil
        Timeout.timeout(5) { Process.wait(relay.pid) } rescue nil
      end
    end

    it "stands down without signaling when its owner ends the group itself" do
      relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sh", "-c", "exit 0"])
      sleep 0.2
      refute relay.running?
      refute alive?(relay.instance_variable_get(:@watcher_pid))
      assert_equal 0, relay.status.exitstatus
      assert_equal AmberGameKit::Tooling::OwnedProcessGroup::WATCHER_STOOD_DOWN, relay.watcher_status.exitstatus
    end

    it "exits with its own status, and signals nothing, when its lifeline ends after the group is already gone" do
      relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sh", "-c", "exit 0"])
      Process.wait(relay.pid) # the command ended and is reaped: its group is gone
      relay.instance_variable_get(:@lifeline_write).close # as when the owner dies
      watcher_status = wait_for_the_watcher(relay)
      assert_equal AmberGameKit::Tooling::OwnedProcessGroup::WATCHER_FOUND_THE_GROUP_GONE, watcher_status.exitstatus
    end

    it "KILLs and reaps a watcher that does not exit within WATCHER_STOP_SECONDS of the stand-down byte" do
      # Stated here, not read from the constant, so a changed bound fails this spec.
      bound = 2
      assert_equal bound, AmberGameKit::Tooling::OwnedProcessGroup::WATCHER_STOP_SECONDS
      mark = rand(70_000..99_999)
      relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sleep", mark.to_s], grace_seconds: 0.5)
      watcher_pid = relay.instance_variable_get(:@watcher_pid)
      Process.kill("STOP", watcher_pid) # a watcher that cannot read its byte
      started = Time.now
      # A stop with no working bound fails here instead of hanging the suite.
      Timeout.timeout(10) { relay.stop }
      took = Time.now - started
      assert_operator took, :>=, bound
      assert_operator took, :<, bound + 0.5
      assert_equal 9, relay.watcher_status.termsig
      assert_empty pids_running_sleep(mark)
    ensure
      # Only ids stop has not already reaped (a freed id may belong to another process by now).
      if watcher_pid && relay&.watcher_status.nil?
        Process.kill("KILL", watcher_pid) rescue nil
        Process.wait(watcher_pid) rescue nil
      end
      if relay && relay.status.nil?
        Process.kill("KILL", -relay.pid) rescue nil
        Process.wait(relay.pid) rescue nil
      end
    end

    it "stands down on the byte alone, while another process still holds the lifeline open" do
      mark = rand(70_000..99_999)
      relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sleep", mark.to_s], grace_seconds: 0.5)
      # A copy of the write end in a forked child keeps the lifeline from reaching end-of-file.
      holder = fork { sleep 30 }
      started = Time.now
      relay.stop
      assert_operator Time.now - started, :<, 1.0
      assert_equal AmberGameKit::Tooling::OwnedProcessGroup::WATCHER_STOOD_DOWN, relay.watcher_status.exitstatus
    ensure
      if holder
        Process.kill("KILL", holder) rescue nil
        Process.wait(holder) rescue nil
      end
    end

    it "stops the command again, and raises, when the watcher cannot start" do
      mark = rand(70_000..99_999)
      assert_raises(Errno::ENOENT) do
        AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sleep", mark.to_s], watcher_command: ["/nonexistent/ruby"])
      end
      assert_empty pids_running_sleep(mark)
    end
  end

  describe "#wait_or_stop_on" do
    it "on TERM to the tool, ends a TERM-ignoring relay with KILL at the grace and returns" do
      mark = rand(70_000..99_999)
      io = start_owner(term_ignoring_command(mark), 1, "relay.wait_or_stop_on(%w[INT TERM]); puts 'returned'")
      wait_for_sleep(mark)
      started = Time.now
      Process.kill("TERM", io.pid)
      assert_equal "returned", io.gets.to_s.chomp
      Process.wait(io.pid)
      took = Time.now - started
      assert_operator took, :>=, 1.0
      assert_operator took, :<, 2.0
      assert_empty pids_running_sleep(mark)
    ensure
      io&.close
    end
  end
end
