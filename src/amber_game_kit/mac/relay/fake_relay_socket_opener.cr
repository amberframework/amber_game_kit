module AmberGameKit::Mac
  # Opens `FakeRelaySocket`s for a spec, answers nil for each open the spec
  # refuses ahead of time, and wakes when the spec says so.
  class FakeRelaySocketOpener < RelaySocketOpener
    getter list_of_sockets = [] of FakeRelaySocket
    getter list_of_opened_urls = [] of String
    getter wake_count : Int64 = 0
    @refusals_left = 0

    def open(url : String) : RelaySocket?
      @list_of_opened_urls << url
      if @refusals_left > 0
        @refusals_left -= 1
        return nil
      end
      socket = FakeRelaySocket.new(url)
      @list_of_sockets << socket
      socket
    end

    # The next *count* opens answer nil (no free slot).
    def refuse_next_opens(count : Int32 = 1) : Nil
      @refusals_left += count
    end

    def wake : Nil
      @wake_count += 1
    end

    def latest_socket : FakeRelaySocket
      @list_of_sockets.last
    end
  end
end
