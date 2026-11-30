module AmberGameKit
  # Base class for every error the kit raises, so a game can rescue the kit's
  # errors without catching its own.
  class Error < Exception
  end
end
