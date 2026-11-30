module AmberGameKit::Saves
  # When two copies of a save meet (a guest ahead of the host, a returning
  # host), then their histories say whether they are the same, one is an
  # earlier point of the other, or they branched. The page runs the same rule
  # through the bridge, so phones and specs agree.
  struct CompareCopies
    def initialize(@first_envelope : SaveEnvelope, @second_envelope : SaveEnvelope)
    end

    def perform : CopyRelation
      return CopyRelation::DifferentWorld unless @first_envelope.world_identifier == @second_envelope.world_identifier
      return CopyRelation::Same if same_history?
      return CopyRelation::Ancestor if earlier_point?(@first_envelope, @second_envelope)
      return CopyRelation::Descendant if earlier_point?(@second_envelope, @first_envelope)
      CopyRelation::Branch
    end

    private def same_history? : Bool
      @first_envelope.list_of_hosting_stints == @second_envelope.list_of_hosting_stints &&
        @first_envelope.change_count == @second_envelope.change_count
    end

    # True when every stint of *earlier* opens *later*'s list in the same
    # order and *earlier* stopped no later than where its last stint ends in
    # *later* (the next stint's first change, or *later*'s change count).
    private def earlier_point?(earlier : SaveEnvelope, later : SaveEnvelope) : Bool
      list_of_earlier_stints = earlier.list_of_hosting_stints
      list_of_later_stints = later.list_of_hosting_stints
      return false if list_of_earlier_stints.empty?
      return false if list_of_earlier_stints.size > list_of_later_stints.size
      return false unless list_of_later_stints.first(list_of_earlier_stints.size) == list_of_earlier_stints

      next_stint = list_of_later_stints[list_of_earlier_stints.size]?
      last_stint_ends_at = next_stint ? next_stint.first_change_count : later.change_count
      earlier.change_count <= last_stint_ends_at
    end
  end
end
