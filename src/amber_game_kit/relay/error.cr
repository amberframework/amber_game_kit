module AmberGameKit::Relay
  # The base of every error the relay base raises, so a game can rescue the
  # kit's errors apart from its own.
  class Error < Exception
  end

  # Raised at boot when the settings cannot carry the game's messages, such as
  # a WebSocket message limit too small for a `party_copy`.
  class SettingsRefused < Error
  end
end
