// The relay slot table, run with no window and no network:
//   clang -std=c11 -Wall -Wextra -Werror -I mac/native mac/native/game_shell_relay_table.c \
//     mac/native/spec/relay_table_spec.c -o build/relay_table_spec && build/relay_table_spec
// Run by kit CI's mac-target job and by tooling/mac_playtest.rb's preflight.
#include "game_shell_relay_table.h"
#include <stdio.h>

static int gFailures = 0;
static int gChecks = 0;

#define CHECK(condition, label)                                    \
  do {                                                             \
    gChecks++;                                                     \
    if (!(condition)) {                                            \
      gFailures++;                                                 \
      fprintf(stderr, "FAIL %s (%s:%d)\n", label, __FILE__, __LINE__); \
    }                                                              \
  } while (0)

static void allocates_four_slots_then_answers_zero(void) {
  GSRelayTable table;
  gs_relay_table_reset(&table);
  int32_t ids[GS_RELAY_SLOT_COUNT];
  for (int32_t index = 0; index < GS_RELAY_SLOT_COUNT; index++) {
    ids[index] = gs_relay_table_allocate(&table);
    CHECK(ids[index] == 1 * GS_RELAY_ID_STRIDE + index + 1, "first generation ids are 9..12");
    CHECK(gs_relay_table_resolve(&table, ids[index]) == index + 1, "a fresh id resolves to its slot");
  }
  CHECK(gs_relay_table_allocate(&table) == 0, "no free slot answers 0");
  CHECK(gs_relay_table_occupied_count(&table) == GS_RELAY_SLOT_COUNT, "all four occupied");
}

static void stale_and_malformed_ids_resolve_to_nothing(void) {
  GSRelayTable table;
  gs_relay_table_reset(&table);
  int32_t first = gs_relay_table_allocate(&table);
  CHECK(gs_relay_table_release(&table, first) == 1, "release frees the current socket");
  CHECK(gs_relay_table_resolve(&table, first) == 0, "a released id is stale");
  int32_t second = gs_relay_table_allocate(&table);
  CHECK(second == 2 * GS_RELAY_ID_STRIDE + 1, "the slot comes back with the next generation");
  CHECK(gs_relay_table_resolve(&table, first) == 0, "the old id stays stale after reuse");
  CHECK(gs_relay_table_release(&table, first) == 0, "a stale release leaves the slot alone");
  CHECK(gs_relay_table_resolve(&table, second) == 1, "the new socket still resolves");
  CHECK(gs_relay_table_resolve(&table, 0) == 0, "0 is no socket");
  CHECK(gs_relay_table_resolve(&table, -9) == 0, "a negative id is no socket");
  CHECK(gs_relay_table_resolve(&table, 2 * GS_RELAY_ID_STRIDE + 6) == 0, "slot 6 does not exist");
  CHECK(gs_relay_table_resolve(&table, 2 * GS_RELAY_ID_STRIDE) == 0, "slot 0 does not exist");
}

static void generation_wraps_to_one(void) {
  GSRelayTable table;
  gs_relay_table_reset(&table);
  table.slots[1].generation = GS_RELAY_MAX_GENERATION - 1;
  int32_t last = gs_relay_table_allocate(&table);
  CHECK(last == GS_RELAY_MAX_GENERATION * GS_RELAY_ID_STRIDE + 1, "the largest generation is used");
  CHECK(last > 0, "the largest id fits an int32_t");
  gs_relay_table_release(&table, last);
  int32_t wrapped = gs_relay_table_allocate(&table);
  CHECK(wrapped == 1 * GS_RELAY_ID_STRIDE + 1, "the generation wraps to 1");
  CHECK(gs_relay_table_resolve(&table, last) == 0, "the pre-wrap id is stale");
}

// Close A, open B, A's completion arrives late: B is untouched and A answers closed.
static void late_completion_of_a_closed_socket_leaves_the_next_alone(void) {
  GSRelayTable table;
  gs_relay_table_reset(&table);
  int32_t socket_a = gs_relay_table_allocate(&table);
  gs_relay_table_mark_abandoned(&table, socket_a, 100.0);
  CHECK(gs_relay_table_resolve(&table, socket_a) == 1, "a close request does not free the slot");
  int32_t socket_b = gs_relay_table_allocate(&table);
  CHECK(socket_b != 0 && gs_relay_table_resolve(&table, socket_b) == 2, "B takes another slot while A closes");
  CHECK(gs_relay_table_release(&table, socket_a) == 1, "A's completion frees A's slot");
  CHECK(gs_relay_table_resolve(&table, socket_a) == 0, "A answers closed");
  CHECK(gs_relay_table_resolve(&table, socket_b) == 2, "B is untouched");
  int32_t socket_c = gs_relay_table_allocate(&table);
  CHECK(socket_c == 2 * GS_RELAY_ID_STRIDE + 1, "C reuses A's slot under a new generation");
  CHECK(gs_relay_table_release(&table, socket_a) == 0, "a second late completion for A is ignored");
  CHECK(gs_relay_table_resolve(&table, socket_c) == 1, "C is untouched by A's late completion");
}

// An abandoned task unfinished 2 s after its close request is due a hard cancel, once.
static void abandoned_tasks_are_cancelled_after_two_seconds(void) {
  GSRelayTable table;
  gs_relay_table_reset(&table);
  int32_t socket_a = gs_relay_table_allocate(&table);
  int32_t socket_b = gs_relay_table_allocate(&table);
  int32_t due[GS_RELAY_SLOT_COUNT];
  gs_relay_table_mark_abandoned(&table, socket_a, 1000.0);
  gs_relay_table_mark_abandoned(&table, socket_a, 2500.0);
  CHECK(gs_relay_table_take_cancels_due(&table, 2999.0, due, GS_RELAY_SLOT_COUNT) == 0, "nothing due before 2 s");
  CHECK(gs_relay_table_take_cancels_due(&table, 3000.0, due, GS_RELAY_SLOT_COUNT) == 1 && due[0] == socket_a,
        "A is due at 2 s from its first close request");
  CHECK(gs_relay_table_take_cancels_due(&table, 9000.0, due, GS_RELAY_SLOT_COUNT) == 0, "A is reported once");
  CHECK(gs_relay_table_resolve(&table, socket_b) == 2, "B, never closed, is not due");
  gs_relay_table_mark_abandoned(&table, socket_b, 5000.0);
  gs_relay_table_release(&table, socket_b);
  CHECK(gs_relay_table_take_cancels_due(&table, 9000.0, due, GS_RELAY_SLOT_COUNT) == 0, "a completed task is never due");
  CHECK(gs_relay_table_mark_abandoned(&table, socket_b, 9000.0) == 0, "a stale id cannot start the clock");
}

// Four abandoned tasks over a dead network all come back within 2 s plus their cancel.
static void slot_exhaustion_recovers_through_cancels(void) {
  GSRelayTable table;
  gs_relay_table_reset(&table);
  int32_t ids[GS_RELAY_SLOT_COUNT];
  for (int32_t index = 0; index < GS_RELAY_SLOT_COUNT; index++) {
    ids[index] = gs_relay_table_allocate(&table);
    gs_relay_table_mark_abandoned(&table, ids[index], 0.0);
  }
  CHECK(gs_relay_table_allocate(&table) == 0, "no slot while four tasks close");
  int32_t due[GS_RELAY_SLOT_COUNT];
  int32_t count = gs_relay_table_take_cancels_due(&table, 2000.0, due, GS_RELAY_SLOT_COUNT);
  CHECK(count == GS_RELAY_SLOT_COUNT, "all four are due their cancel");
  for (int32_t index = 0; index < count; index++) gs_relay_table_release(&table, due[index]); // the cancel completes each task
  CHECK(gs_relay_table_allocate(&table) != 0, "a slot is free again");
}

int main(void) {
  allocates_four_slots_then_answers_zero();
  stale_and_malformed_ids_resolve_to_nothing();
  generation_wraps_to_one();
  late_completion_of_a_closed_socket_leaves_the_next_alone();
  abandoned_tasks_are_cancelled_after_two_seconds();
  slot_exhaustion_recovers_through_cancels();
  printf("relay_table_spec: %d checks, %d failures\n", gChecks, gFailures);
  return gFailures == 0 ? 0 : 1;
}
