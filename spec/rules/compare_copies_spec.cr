require "../spec_helper"

private def relation_of(first, second) : AmberGameKit::Saves::CopyRelation
  AmberGameKit::Saves::CompareCopies.new(first, second).perform
end

private def stint(stint_identifier, first_change_count)
  AmberGameKit::SpecSupport.stint(stint_identifier, first_change_count)
end

private def copy(change_count, list_of_hosting_stints, world_identifier = "w1")
  AmberGameKit::SpecSupport.envelope(world_identifier: world_identifier, change_count: change_count.to_i64,
    list_of_hosting_stints: list_of_hosting_stints)
end

describe AmberGameKit::Saves::CompareCopies do
  describe "#perform" do
    it "answers Same for equal stints and counts" do
      relation_of(copy(4, [stint("a", 0)]), copy(4, [stint("a", 0)])).should eq(AmberGameKit::Saves::CopyRelation::Same)
    end

    it "answers DifferentWorld for different world identifiers" do
      relation_of(copy(4, [stint("a", 0)], "w1"), copy(4, [stint("a", 0)], "w2")).should eq(AmberGameKit::Saves::CopyRelation::DifferentWorld)
    end

    it "answers Ancestor when the first is an earlier point of the same stint" do
      relation_of(copy(3, [stint("a", 0)]), copy(9, [stint("a", 0)])).should eq(AmberGameKit::Saves::CopyRelation::Ancestor)
    end

    it "answers Ancestor when the second played on under a new host after the first stopped" do
      first = copy(5, [stint("a", 0)])
      second = copy(12, [stint("a", 0), stint("b", 5)])
      relation_of(first, second).should eq(AmberGameKit::Saves::CopyRelation::Ancestor)
    end

    it "answers Descendant when the second is an earlier point of the first" do
      first = copy(12, [stint("a", 0), stint("b", 5)])
      second = copy(2, [stint("a", 0)])
      relation_of(first, second).should eq(AmberGameKit::Saves::CopyRelation::Descendant)
    end

    it "answers Branch when the first played past where its stint ended in the second" do
      first = copy(8, [stint("a", 0)])
      second = copy(12, [stint("a", 0), stint("b", 5)])
      relation_of(first, second).should eq(AmberGameKit::Saves::CopyRelation::Branch)
    end

    it "answers Branch when both started new stints from a shared point" do
      first = copy(9, [stint("a", 0), stint("b", 5)])
      second = copy(7, [stint("a", 0), stint("c", 5)])
      relation_of(first, second).should eq(AmberGameKit::Saves::CopyRelation::Branch)
    end
  end
end
