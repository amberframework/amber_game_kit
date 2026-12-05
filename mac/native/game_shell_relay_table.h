// The relay socket slot table, in plain C so a spec can run it with no
// window and no network (mac/native/spec/relay_table_spec.c).
//
// A socket id is generation * 8 + slot (slot 1..GAME_SHELL_RELAY_SOCKET_SLOTS).
// Each slot's generation counts up every time the slot is taken, so an id
// from a socket that already finished never resolves to the slot's next
// socket. A slot frees only when its own task completes
// (gs_relay_table_release with that task's id), never when a close is
// requested. A close request starts the abandon clock: a task still
// unfinished GS_RELAY_CANCEL_AFTER_MS later is due for a hard cancel.
//
// The table holds no lock itself: game_shell_relay.m guards every call with
// its one os_unfair_lock.
#ifndef GAME_SHELL_RELAY_TABLE_H
#define GAME_SHELL_RELAY_TABLE_H

#include <stdint.h>

#define GS_RELAY_SLOT_COUNT 4
#define GS_RELAY_ID_STRIDE 8
#define GS_RELAY_CANCEL_AFTER_MS 2000.0
// The largest generation whose ids still fit an int32_t; the next one wraps to 1.
#define GS_RELAY_MAX_GENERATION ((int32_t)(INT32_MAX / GS_RELAY_ID_STRIDE) - 1)

typedef struct {
  int32_t generation;     // of the socket holding the slot, or of the last one
  int32_t is_occupied;
  double abandoned_at_ms; // < 0: no close requested
  int32_t is_cancel_due_sent;
} GSRelaySlot;

typedef struct {
  GSRelaySlot slots[GS_RELAY_SLOT_COUNT + 1]; // index 0 unused
} GSRelayTable;

void gs_relay_table_reset(GSRelayTable *table);
// Takes a free slot: the new socket id, or 0 when every slot is held.
int32_t gs_relay_table_allocate(GSRelayTable *table);
// The slot an id names while that socket holds it; 0 for a stale, freed or malformed id.
int32_t gs_relay_table_resolve(const GSRelayTable *table, int32_t socket_id);
// The socket's task completed: frees its slot. 1 when freed; 0 for a stale id (the slot is untouched).
int32_t gs_relay_table_release(GSRelayTable *table, int32_t socket_id);
// A close was requested at now_ms: starts the abandon clock once. 1 when the id is current.
int32_t gs_relay_table_mark_abandoned(GSRelayTable *table, int32_t socket_id, double now_ms);
// Copies the ids abandoned at least GS_RELAY_CANCEL_AFTER_MS before now_ms and
// still unfinished, each reported once; answers how many.
int32_t gs_relay_table_take_cancels_due(GSRelayTable *table, double now_ms, int32_t *out_ids, int32_t capacity);
int32_t gs_relay_table_occupied_count(const GSRelayTable *table);

#endif
