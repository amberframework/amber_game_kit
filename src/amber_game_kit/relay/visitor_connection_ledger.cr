module AmberGameKit::Relay
  # Counts each visitor's open connections and recent new ones on the TLS
  # listener, so one address cannot hold or churn the listener alone.
  #
  # Cloudflare shares its connections to the origin among visitors, so the
  # ledger counts requests: each request is one new connection while it
  # runs, and a WebSocket stays open until it closes.
  class VisitorConnectionLedger
    enum Verdict
      Admitted
      TooManyOpen
      TooManyNew
      ListenerFull
    end

    RATE_WINDOW = 1.minute

    getter max_open_per_visitor : Int32
    getter max_new_per_visitor_per_minute : Int32
    getter max_open_connections : Int32
    @open_count_by_address = Hash(String, Int32).new(0)
    @list_of_opened_at_by_address = {} of String => Deque(Time::Instant)
    @open_count = 0
    @swept_at : Time::Instant? = nil
    @lock = Mutex.new

    def initialize(@max_open_per_visitor : Int32, @max_new_per_visitor_per_minute : Int32, @max_open_connections : Int32)
    end

    # Admits one new connection from *address* and counts it open, or says
    # which limit turns it away. Every admitted connection needs a `close`.
    def open(address : String, now : Time::Instant = Time.instant) : Verdict
      @lock.synchronize do
        sweep(now)
        list_of_opened_at = @list_of_opened_at_by_address[address] ||= Deque(Time::Instant).new
        while (oldest = list_of_opened_at.first?) && now - oldest >= RATE_WINDOW
          list_of_opened_at.shift
        end
        return Verdict::ListenerFull if @open_count >= max_open_connections
        return Verdict::TooManyOpen if @open_count_by_address[address] >= max_open_per_visitor
        return Verdict::TooManyNew if list_of_opened_at.size >= max_new_per_visitor_per_minute
        list_of_opened_at << now
        @open_count_by_address[address] += 1
        @open_count += 1
        Verdict::Admitted
      end
    end

    def close(address : String) : Nil
      @lock.synchronize do
        count = @open_count_by_address[address]
        next unless count.positive?
        count == 1 ? @open_count_by_address.delete(address) : (@open_count_by_address[address] = count - 1)
        @open_count -= 1
      end
    end

    def open_count : Int32
      @lock.synchronize { @open_count }
    end

    def open_count_for(address : String) : Int32
      @lock.synchronize { @open_count_by_address[address] }
    end

    # Once a minute, forgets addresses with nothing open and nothing recent.
    private def sweep(now : Time::Instant) : Nil
      swept_at = @swept_at
      return if swept_at && now - swept_at < RATE_WINDOW
      @swept_at = now
      @list_of_opened_at_by_address.reject! do |address, list_of_opened_at|
        (list_of_opened_at.empty? || now - list_of_opened_at.last >= RATE_WINDOW) && !@open_count_by_address.has_key?(address)
      end
    end
  end
end
