module AmberGameKit::Rules
  # What a world answers when it applies an action. An accepted action counts
  # as one change in the save's history.
  module ActionResult
    abstract def accepted? : Bool
  end
end
