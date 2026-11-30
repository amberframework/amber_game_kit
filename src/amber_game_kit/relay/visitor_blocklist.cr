module AmberGameKit::Relay
  # The visitors fail2ban has banned, read from the snippet the Caddy jails'
  # action renders (`/etc/caddy/agentc-blocklist.caddy` on the host, written
  # by agentc_caddy_blocklist.rb on every ban and unban, mode 0644). The
  # relay reads its one matcher line,
  #
  #     @agentc_banned client_ip 192.0.2.1 203.0.113.7 ...
  #
  # and checks the file's modification time at most every `check_every`, so
  # a new ban reaches the TLS listener within seconds, as it reaches Caddy.
  # A missing or unreadable file bans nobody (and is logged once a change).
  class VisitorBlocklist
    Log = ::Log.for(self)

    MATCHER_LINE = /\A\s*@agentc_banned\s+client_ip\s+(.+?)\s*\z/

    getter path : String
    getter check_every : Time::Span
    @list_of_banned_ranges = [] of AddressRange
    @modified_at : Time? = nil
    @checked_at : Time::Instant? = nil
    @lock = Mutex.new

    def initialize(@path : String, @check_every : Time::Span = 2.seconds)
    end

    # True when *address* is banned.
    def banned?(address : String, now : Time::Instant = Time.instant) : Bool
      @lock.synchronize do
        reload_if_changed(now)
        @list_of_banned_ranges.any?(&.includes?(address))
      end
    end

    def banned_count : Int32
      @lock.synchronize { @list_of_banned_ranges.size }
    end

    private def reload_if_changed(now : Time::Instant) : Nil
      return if path.empty?
      checked_at = @checked_at
      return if checked_at && now - checked_at < check_every
      @checked_at = now
      info = File.info?(path)
      modified_at = info.try(&.modification_time)
      return if modified_at == @modified_at
      @modified_at = modified_at
      @list_of_banned_ranges = info ? read_banned_ranges : [] of AddressRange
      Log.info { "block list #{path}: #{@list_of_banned_ranges.size} entries#{info ? "" : " (file missing)"}" }
    rescue ex : IO::Error | File::Error
      Log.warn { "block list #{path} unreadable: #{ex.message}" }
    end

    private def read_banned_ranges : Array(AddressRange)
      list_of_ranges = [] of AddressRange
      File.each_line(path) do |line|
        if match = MATCHER_LINE.match(line)
          match[1].split.each do |text|
            list_of_ranges << AddressRange.parse(text)
          rescue AddressRange::Unreadable
            Log.warn { "block list #{path}: skipped #{text.inspect}" }
          end
        end
      end
      list_of_ranges
    end
  end
end
