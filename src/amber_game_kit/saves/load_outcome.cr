module AmberGameKit::Saves
  # The answer `_load_save` gives the page, as the number it returns.
  enum LoadOutcome
    Loaded  =  1
    Refused =  0
    Newer   = -1
  end
end
