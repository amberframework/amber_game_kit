# A server a tool starts for itself (a game's relay, a stub) and owns until it
# ends: the command runs in a process group of its own, #stop ends that whole
# group (TERM, a grace for it to leave, then KILL), and a lifeline ends the
# group too when the tool dies without reaching its own cleanup (KILL, a
# crash, a cluster-pool job stopped from outside). So the group never outlives
# the tool that started it, on any exit path.
#
#   relay = AmberGameKit::Tooling::OwnedProcessGroup.start(["/bin/sh", "-c", "cd relay && exec ./bin/relay"], chdir: root)
#   ...
#   relay.stop
#
# The lifeline is a small watcher process: its standard input is a pipe only
# this tool holds open. When the tool ends the group itself, it first writes a
# stand-down byte, and the watcher leaves without signaling anything. When the
# tool is gone without doing that, however it went, the watcher reads
# end-of-file and stops the group. Ruby closes the pipe in every other child
# (close-on-exec), so the relay and Chrome never hold it open.
require "rbconfig"

module AmberGameKit
  module Tooling
    class OwnedProcessGroup
      # Seconds the group gets after TERM before KILL, unless the caller gives its own.
      STOP_GRACE_SECONDS = 10
      # How often it looks again while the group leaves.
      POLL_SECONDS = 0.05
      # Seconds the watcher has to say it is ready before start fails.
      WATCHER_START_SECONDS = 5
      # The byte that tells the watcher its owner ended the group itself.
      STAND_DOWN = "S"
      # Seconds stop waits for the watcher to exit after the stand-down byte.
      WATCHER_STOP_SECONDS = 2
      # The watcher's exit statuses: stood down by its owner; found its owner gone
      # and the group already ended; found its owner gone and ended the group.
      WATCHER_STOOD_DOWN = 0
      WATCHER_FOUND_THE_GROUP_GONE = 4
      WATCHER_ENDED_THE_GROUP = 3

      # Says it is ready, waits for one byte from its owner (standard input), then,
      # unless that byte is the stand-down byte, stops the group named by ARGV[0]:
      # TERM, up to ARGV[1] seconds, KILL.
      LIFELINE_WATCHER = <<~RUBY
        group, grace = Integer(ARGV[0]), Float(ARGV[1])
        trap("INT", "IGNORE")
        trap("HUP", "IGNORE")
        trap("TERM", "IGNORE")
        STDOUT.write("R")
        STDOUT.close
        received = begin
          STDIN.read(1)
        rescue StandardError
          nil
        end
        exit #{WATCHER_STOOD_DOWN} if received == "#{STAND_DOWN}"
        alive = lambda do
          begin
            Process.kill(0, -group)
            true
          rescue Errno::ESRCH
            false
          rescue Errno::EPERM
            true
          end
        end
        exit #{WATCHER_FOUND_THE_GROUP_GONE} unless alive.call
        Process.kill("TERM", -group) rescue nil
        deadline = Time.now + grace
        sleep 0.05 while alive.call && Time.now < deadline
        Process.kill("KILL", -group) rescue nil
        exit #{WATCHER_ENDED_THE_GROUP}
      RUBY

      attr_reader :pid, :grace_seconds
      # The command's Process::Status once it has been reaped, else nil.
      attr_reader :status
      # The watcher's Process::Status once stop has reaped it, else nil.
      attr_reader :watcher_status

      def self.start(command, environment: {}, grace_seconds: STOP_GRACE_SECONDS, **spawn_options)
        new(command, environment: environment, grace_seconds: grace_seconds, **spawn_options)
      end

      # Raises ArgumentError unless grace_seconds is a positive, finite number.
      def self.check_grace_seconds(grace_seconds)
        unless grace_seconds.is_a?(Numeric) && grace_seconds.positive? && grace_seconds.to_f.finite?
          raise ArgumentError, "grace_seconds must be a positive number of seconds, got #{grace_seconds.inspect}"
        end
        grace_seconds
      end

      # spawn_options: Process.spawn's (chdir:, out:, err:); pgroup is always true.
      # watcher_command: the Ruby that runs the lifeline watcher (a spec may name
      # one that cannot start). If the lifeline cannot be set up, the command is
      # stopped again and the error raised, so nothing runs unowned.
      def initialize(command, environment: {}, grace_seconds: STOP_GRACE_SECONDS,
                     watcher_command: [RbConfig.ruby, "--disable-gems"], **spawn_options)
        @grace_seconds = OwnedProcessGroup.check_grace_seconds(grace_seconds)
        @is_stopped = false
        @status = nil
        @pid = Process.spawn(environment, *Array(command), **spawn_options, pgroup: true)
        begin
          start_the_watcher(Array(watcher_command))
        rescue Exception
          Process.kill("KILL", -@pid) rescue nil
          reap_the_leader
          @is_stopped = true
          raise
        end
      end

      # True while the command (the group's leader) runs. Once it has ended,
      # whatever is left of its group is ended too and the watcher stood down.
      def running?
        return false if @is_stopped
        return true if Process.wait(@pid, Process::WNOHANG).nil?

        @status = $?
        stop
        false
      rescue Errno::ECHILD
        stop
        false
      end

      # Ends the whole group: TERM, up to the grace for every member to leave,
      # then KILL. Safe to call more than once.
      def stop
        return if @is_stopped
        @is_stopped = true
        end_the_group
      end

      # Waits for the command to end by itself, then ends whatever of its group
      # is left the same way. Returns its Process::Status.
      def wait
        _, @status = Process.wait2(@pid)
        stop
        @status
      end

      # Waits for the command to end, or for one of `list_of_signal_names` to
      # reach this tool: then ends the group (TERM, the grace, KILL) and returns.
      # The traps only note the signal; the stop runs here, so it is bounded.
      # Returns the command's Process::Status (nil when it was not reaped).
      def wait_or_stop_on(list_of_signal_names = %w[INT TERM])
        stop_requests = Queue.new
        list_of_previous = list_of_signal_names.map { |name| [name, trap(name) { stop_requests << name }] }
        until @is_stopped
          if stop_requests.empty?
            running?
            sleep POLL_SECONDS unless @is_stopped
          else
            stop
          end
        end
        @status
      ensure
        list_of_previous&.each { |name, previous| trap(name, previous || "DEFAULT") }
      end

      private

      def start_the_watcher(watcher_command)
        lifeline_read, @lifeline_write = IO.pipe
        ready_read, ready_write = IO.pipe
        begin
          @watcher_pid = Process.spawn({}, *watcher_command, "-e", LIFELINE_WATCHER, @pid.to_s, @grace_seconds.to_f.to_s,
                                       in: lifeline_read, out: ready_write, err: File::NULL, pgroup: true,
                                       unsetenv_others: true)
        ensure
          lifeline_read.close
          ready_write.close
        end
        ready_byte = IO.select([ready_read], nil, nil, WATCHER_START_SECONDS) && ready_read.read(1)
        ready_read.close
        return if ready_byte == "R"

        Process.kill("KILL", @watcher_pid) rescue nil
        Process.wait(@watcher_pid) rescue nil
        @lifeline_write.close
        raise IOError, "the lifeline watcher did not start within #{WATCHER_START_SECONDS} s"
      end

      def end_the_group
        signal_group("TERM")
        deadline = Time.now + @grace_seconds
        sleep POLL_SECONDS while group_alive? && Time.now < deadline
        signal_group("KILL") if group_alive?
        # The watcher stands down before the group's id is given up.
        stand_down_the_watcher
        reap_the_leader
      end

      def signal_group(signal)
        Process.kill(signal, -@pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      # True while any process of the group is left (the leader counts until reaped).
      def group_alive?
        if @status.nil?
          reaped_pid = Process.wait(@pid, Process::WNOHANG) rescue nil
          @status = $? if reaped_pid
        end
        Process.kill(0, -@pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      def reap_the_leader
        return unless @status.nil?
        _, @status = Process.wait2(@pid)
      rescue Errno::ECHILD
        nil
      end

      def stand_down_the_watcher
        return if @lifeline_write.nil? || @lifeline_write.closed?
        @lifeline_write.write(STAND_DOWN) rescue nil
        @lifeline_write.close
        deadline = Time.now + WATCHER_STOP_SECONDS
        until (@watcher_status = reap_the_watcher) || Time.now >= deadline
          sleep POLL_SECONDS
        end
        return if @watcher_status

        Process.kill("KILL", @watcher_pid) rescue nil
        @watcher_status = (Process.wait2(@watcher_pid).last rescue nil)
      end

      def reap_the_watcher
        reaped_pid, status = Process.wait2(@watcher_pid, Process::WNOHANG)
        reaped_pid && status
      rescue Errno::ECHILD
        nil
      end
    end
  end
end
