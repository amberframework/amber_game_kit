module AmberGameKit::Mac
  # When this Mac first plays co-op, then it gets a player identifier: `m-`
  # and 20 lowercase hex digits from Random::Secure (22 characters, inside the
  # relay's 1 to 32 of `[a-z0-9-]`). The keyboard player is the identifier
  # itself; pad slot n is `<identifier>.p<n + 1>` (DeviceSeat::PAD_PLAYER_SEPARATOR).
  struct MakePlayerIdentifier
    PREFIX = "m-"

    def perform : String
      "#{PREFIX}#{Random::Secure.hex(10)}"
    end
  end
end
