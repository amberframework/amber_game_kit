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
# this tool holds open, so it reads end-of-file the moment the tool is gone,
# however it went, and then stops the group. Ruby closes the pipe in every
# other child (close-on-exec), so the relay and Chrome never hold it open.
require "rbconfig"

module AmberGameKit
  module Tooling
    class OwnedProcessGroup
      # Seconds the group gets after TERM before KILL.
      STOP_GRACE_SECONDS = 10

      # Waits for the owner to end (end-of-file on standard input), then
      # stops the group named by ARGV[0]: TERM, up to ARGV[1] seconds, KILL.
      LIFELINE_WATCHER = <<~'RUBY'
        group, grace = Integer(ARGV[0]), Float(ARGV[1])
        trap("INT", "IGNORE")
        trap("HUP", "IGNORE")
        trap("TERM", "IGNORE")
        begin
          STDIN.read
        rescue StandardError
          nil
        end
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
        exit 0 unless alive.call
        Process.kill("TERM", -group) rescue nil
        deadline = Time.now + grace
        sleep 0.1 while alive.call && Time.now < deadline
        Process.kill("KILL", -group) rescue nil
      RUBY

      attr_reader :pid

      def self.start(command, environment: {}, grace_seconds: STOP_GRACE_SECONDS, **spawn_options)
        new(command, environment: environment, grace_seconds: grace_seconds, **spawn_options)
      end

      # spawn_options: Process.spawn's (chdir:, out:, err:); pgroup is always true.
      def initialize(command, environment: {}, grace_seconds: STOP_GRACE_SECONDS, **spawn_options)
        @grace_seconds = grace_seconds
        @pid = Process.spawn(environment, *Array(command), **spawn_options, pgroup: true)
        lifeline_read, @lifeline_write = IO.pipe
        @watcher_pid = Process.spawn(RbConfig.ruby, "-e", LIFELINE_WATCHER, @pid.to_s, grace_seconds.to_s,
                                     in: lifeline_read, out: File::NULL, err: File::NULL, pgroup: true)
        lifeline_read.close
        @is_stopped = false
      end

      # True while the command (the group's leader) runs.
      def running?
        return false if @is_stopped
        Process.wait(@pid, Process::WNOHANG).nil?
      rescue Errno::ECHILD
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
        _, status = Process.wait2(@pid)
        @is_stopped = true
        end_the_group
        status
      end

      private

      def end_the_group
        signal_group("TERM")
        deadline = Time.now + @grace_seconds
        sleep 0.05 while group_alive? && Time.now < deadline
        signal_group("KILL") if group_alive?
        reap(@pid)
        release_the_lifeline
      end

      def signal_group(signal)
        Process.kill(signal, -@pid)
      rescue Errno::ESRCH, Errno::EPERM
        nil
      end

      # True while any process of the group is left (the leader counts until reaped).
      def group_alive?
        Process.wait(@pid, Process::WNOHANG) rescue nil
        Process.kill(0, -@pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      def reap(pid)
        Process.wait(pid)
      rescue Errno::ECHILD
        nil
      end

      # The group is gone; the watcher reads end-of-file, finds nothing left and exits.
      def release_the_lifeline
        @lifeline_write.close unless @lifeline_write.closed?
        reap(@watcher_pid)
      end
    end
  end
end
