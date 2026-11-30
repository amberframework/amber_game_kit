// A JavaScript stand-in for the rules export `_compare_copies`, for page
// specs only (no Crystal rules are built in a page spec). It mirrors
// AmberGameKit::Saves::CompareCopies (gk2/rules src/amber_game_kit/saves/compare_copies.cr)
// line for line. Pages always compare through the rules.

function sameStints(listA, listB) {
  return listA.length === listB.length && listA.every((stint, index) =>
    stint.stint_identifier === listB[index].stint_identifier && stint.first_change_count === listB[index].first_change_count);
}

// True when every stint of `earlier` opens `later`'s list in the same order
// and `earlier` stopped no later than where its last stint ends in `later`.
function isEarlierPoint(earlier, later) {
  const earlierStints = earlier.list_of_hosting_stints;
  const laterStints = later.list_of_hosting_stints;
  if (earlierStints.length === 0 || earlierStints.length > laterStints.length) return false;
  if (!sameStints(laterStints.slice(0, earlierStints.length), earlierStints)) return false;
  const nextStint = laterStints[earlierStints.length];
  const lastStintEndsAt = nextStint ? nextStint.first_change_count : later.change_count;
  return earlier.change_count <= lastStintEndsAt;
}

export function compareCopiesForSpecs(first, second) {
  if (first.world_identifier !== second.world_identifier) return "different_world";
  if (sameStints(first.list_of_hosting_stints, second.list_of_hosting_stints) && first.change_count === second.change_count) return "same";
  if (isEarlierPoint(first, second)) return "ancestor";
  if (isEarlierPoint(second, first)) return "descendant";
  return "branch";
}
