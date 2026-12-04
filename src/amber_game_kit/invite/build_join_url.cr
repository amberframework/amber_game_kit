module AmberGameKit::Invite
  # The join link for a room, byte for byte the page's `joinUrl`
  # (web/kit/invite.js): the game's public URL (origin and base path, e.g.
  # `https://agentc.consulting/rally/`) followed by `?join=CODE`.
  class BuildJoinUrl
    def initialize(@public_url : String, @code : String)
    end

    def perform : String
      "#{@public_url}?join=#{@code}"
    end
  end
end
