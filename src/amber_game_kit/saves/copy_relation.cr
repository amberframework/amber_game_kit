module AmberGameKit::Saves
  # How the first of two saved copies relates to the second.
  enum CopyRelation
    # Same world, same stints, same change count.
    Same
    # The first is an earlier point of the second's history.
    Ancestor
    # The second is an earlier point of the first's history.
    Descendant
    # Both played on separately from a shared point.
    Branch
    # Different worlds altogether.
    DifferentWorld
  end
end
