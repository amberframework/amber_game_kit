// See game_shell_relay_table.h.
#include "game_shell_relay_table.h"

void gs_relay_table_reset(GSRelayTable *table) {
  for (int32_t slot = 0; slot <= GS_RELAY_SLOT_COUNT; slot++) {
    table->slots[slot].generation = 0;
    table->slots[slot].is_occupied = 0;
    table->slots[slot].abandoned_at_ms = -1.0;
    table->slots[slot].is_cancel_due_sent = 0;
  }
}

int32_t gs_relay_table_allocate(GSRelayTable *table) {
  for (int32_t slot = 1; slot <= GS_RELAY_SLOT_COUNT; slot++) {
    GSRelaySlot *entry = &table->slots[slot];
    if (entry->is_occupied) continue;
    entry->generation = entry->generation >= GS_RELAY_MAX_GENERATION ? 1 : entry->generation + 1;
    entry->is_occupied = 1;
    entry->abandoned_at_ms = -1.0;
    entry->is_cancel_due_sent = 0;
    return entry->generation * GS_RELAY_ID_STRIDE + slot;
  }
  return 0;
}

int32_t gs_relay_table_resolve(const GSRelayTable *table, int32_t socket_id) {
  if (socket_id <= 0) return 0;
  int32_t slot = socket_id % GS_RELAY_ID_STRIDE;
  int32_t generation = socket_id / GS_RELAY_ID_STRIDE;
  if (slot < 1 || slot > GS_RELAY_SLOT_COUNT) return 0;
  const GSRelaySlot *entry = &table->slots[slot];
  if (!entry->is_occupied || entry->generation != generation) return 0;
  return slot;
}

int32_t gs_relay_table_release(GSRelayTable *table, int32_t socket_id) {
  int32_t slot = gs_relay_table_resolve(table, socket_id);
  if (slot == 0) return 0;
  GSRelaySlot *entry = &table->slots[slot];
  entry->is_occupied = 0;
  entry->abandoned_at_ms = -1.0;
  entry->is_cancel_due_sent = 0;
  return 1;
}

int32_t gs_relay_table_mark_abandoned(GSRelayTable *table, int32_t socket_id, double now_ms) {
  int32_t slot = gs_relay_table_resolve(table, socket_id);
  if (slot == 0) return 0;
  GSRelaySlot *entry = &table->slots[slot];
  if (entry->abandoned_at_ms < 0) entry->abandoned_at_ms = now_ms;
  return 1;
}

int32_t gs_relay_table_take_cancels_due(GSRelayTable *table, double now_ms, int32_t *out_ids, int32_t capacity) {
  int32_t count = 0;
  for (int32_t slot = 1; slot <= GS_RELAY_SLOT_COUNT && count < capacity; slot++) {
    GSRelaySlot *entry = &table->slots[slot];
    if (!entry->is_occupied || entry->abandoned_at_ms < 0 || entry->is_cancel_due_sent) continue;
    if (now_ms - entry->abandoned_at_ms < GS_RELAY_CANCEL_AFTER_MS) continue;
    entry->is_cancel_due_sent = 1;
    out_ids[count++] = entry->generation * GS_RELAY_ID_STRIDE + slot;
  }
  return count;
}

int32_t gs_relay_table_occupied_count(const GSRelayTable *table) {
  int32_t count = 0;
  for (int32_t slot = 1; slot <= GS_RELAY_SLOT_COUNT; slot++) count += table->slots[slot].is_occupied ? 1 : 0;
  return count;
}
