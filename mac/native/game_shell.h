// The C ABI between a kit game's Crystal side and its Mac shell
// (reports/week-relay-2026-11-28/GK8/mac-design.md section 4).
// Every function runs on the main thread.
#ifndef GAME_SHELL_H
#define GAME_SHELL_H

#include <stdint.h>

#define GAME_SHELL_KEY_COUNT 128
#define GAME_SHELL_CONTROLLER_SLOTS 4
#define GAME_SHELL_HUD_LINES 3

typedef struct {
  float x, y;        // world units
  float r, g, b, a;  // 0..1
} GameShellVertex;

typedef void (*GameShellFrameCallback)(void *data, double elapsed_ms);
typedef void (*GameShellQuitCallback)(void *data);

typedef struct {
  const char *title;
  float world_width;
  float world_height;
  float window_scale;        // points per world unit
  int32_t frames_per_second;
  int32_t is_playtest;       // 1: the scripted run drives input
  const char *recording_path; // NULL or "": no recording
  float clear_r, clear_g, clear_b;
  float hud_band_height;      // world units the HUD band covers at the top
} GameShellSettings;

typedef struct {
  GameShellFrameCallback frame;
  GameShellQuitCallback will_quit;
  void *data;
} GameShellCallbacks;

typedef struct {
  uint8_t held[GAME_SHELL_KEY_COUNT]; // by macOS virtual key code
  int32_t is_window_key;
} GameShellKeyboard;

typedef struct {
  int32_t is_connected;
  int32_t is_simulated;
  float left_x, left_y, right_x, right_y; // +y up, as GameController reports it
  float left_trigger, right_trigger;
  int32_t button_a, button_b, button_x, button_y, button_menu;
  int32_t dpad_up, dpad_down, dpad_left, dpad_right;
} GameShellController;

typedef struct {
  float x, y; // world units
  int32_t is_primary_held;
  int32_t click_count; // since the last frame
} GameShellMouse;

typedef struct {
  float left_x, left_y, right_trigger;
  int32_t button_a, button_menu;
} GameShellSimulatedControllerValues;

typedef struct {
  int64_t frames_rendered;
  int64_t frames_recorded;
  int64_t drawables_presented;
  // Posted keys the frame tick handed to [NSApp sendEvent:] (the window was key).
  int64_t keys_routed_through_application;
  // Posted keys handed to the window's own sendEvent: (the window was not key).
  int64_t keys_routed_through_window;
  int64_t frames_dropped_by_recorder;
  int64_t stills_written;
} GameShellCounters;

void game_shell_run(const GameShellSettings *settings, const GameShellCallbacks *callbacks);
void game_shell_submit_triangles(const GameShellVertex *list, int32_t count);
void game_shell_set_hud_text(const char *utf8, int32_t line);
void game_shell_keyboard_snapshot(GameShellKeyboard *out);
int32_t game_shell_controller_snapshot(int32_t slot, GameShellController *out);
void game_shell_mouse_snapshot(GameShellMouse *out);
void game_shell_counters(GameShellCounters *out);
// Stops the loop after the current frame; game_shell_run then finishes the
// recording, calls will_quit and returns.
void game_shell_quit(void);
// The interval between frame starts in ms, oldest first (a fixed C buffer).
int32_t game_shell_frame_interval_samples(double *out, int32_t capacity);
// Frame work times in ms (frame callback start to command-buffer commit), oldest first.
int32_t game_shell_frame_work_samples(double *out, int32_t capacity);
// This process's physical footprint in bytes, read without a child process.
int64_t game_shell_resident_bytes(void);
// 1 when the console session's screen is locked.
int32_t game_shell_session_locked(void);

// GPU time per frame in ms (command buffer GPU start to end), oldest first.
int32_t game_shell_gpu_time_samples(double *out, int32_t capacity);
// Wall-clock ms from a playtest key post to the end of the GPU work of the
// frame the game marked as showing it, oldest first.
int32_t game_shell_response_samples(double *out, int32_t capacity);

// Playtest only: these reach the same handlers a real key or pad reaches.
// A posted key is held until the start of the next frame, as a key pressed
// between frames is, then sent through the application (key window) or,
// when the window is not key, through the window's own sendEvent:.
void game_shell_playtest_post_key(uint16_t key_code, int32_t is_down);
// The same, and the input-to-rendered clock starts at this post (when no
// timed post is waiting for its answer). Only the posts the playtest tracks
// to a visible change are timed, so no sample starts from an unrelated key.
void game_shell_playtest_post_timed_key(uint16_t key_code, int32_t is_down);
// The current frame shows the effect of the oldest timed key post not yet answered.
void game_shell_playtest_mark_response(void);
int32_t game_shell_playtest_add_simulated_controller(void);
void game_shell_playtest_set_simulated_controller(int32_t slot, const GameShellSimulatedControllerValues *values);
void game_shell_playtest_remove_controller(int32_t slot);

// --- Relay sockets (reports/week-relay-2026-11-28/GK8M2/mac-relay-design.md section 1) ---
// A TLS 1.3 WebSocket per socket id, run by NSURLSession on its own serial
// queue. Received text is queued under the shim's one os_unfair_lock and
// drained by the game each frame with game_shell_relay_poll. That one lock
// guards the slot table, every field of every connection, the task
// dictionary and the counters; it is never held across a call into
// NSURLSession. A socket id is generation * 8 + slot; an id whose socket has
// finished is stale: status answers Closed, send and poll answer 0, ping and
// close do nothing. A slot frees only when its own task completes; a task
// still unfinished 2 s after its close request is cancelled outright, so a
// slot always comes back.
#define GAME_SHELL_RELAY_SOCKET_SLOTS 4
#define GAME_SHELL_RELAY_MAX_MESSAGE_BYTES (1024 * 1024)
typedef enum {
  GameShellRelayClosed = 0,
  GameShellRelayConnecting = 1,
  GameShellRelayOpen = 2,
  GameShellRelayClosing = 3
} GameShellRelayState;
typedef struct {
  int32_t state;                  // GameShellRelayState; Closed for a stale id
  int32_t close_code;             // WebSocket close code once closed; 0 before
  int32_t error_code;             // NSURLErrorDomain code of a failed open or a dropped task; 0 when none
  int32_t negotiated_tls_version; // tls_protocol_version_t from the task metrics (0x0304 = TLS 1.3); 0 until the task completes
  int32_t queued_message_count;
  int32_t last_pong_age_ms;       // -1 before the first pong
  int32_t pongs_received;         // pongs answered on this socket; a ping is answered when this rises
  int32_t has_opened;             // 1 once the socket opened, even when it closed again before the game looked
} GameShellRelayStatus;
typedef struct {
  int32_t tls_minimum_version;    // the session configuration's floor: 0x0304
  int32_t is_trusting_anchor;     // 1 after game_shell_relay_trust_anchor loaded a playtest authority
  int64_t opens_started, opens_succeeded, opens_failed;
  int64_t messages_sent, messages_received, bytes_sent, bytes_received;
  int64_t sends_refused;
  int64_t binary_frames_dropped; // binary frames, and text frames that could not be read as UTF-8
  int64_t overflow_closes, late_callbacks_ignored, wakes;
  int64_t abandoned_tasks_cancelled;
  int64_t server_trust_refusals; // servers the playtest authority did not vouch for
} GameShellRelayCounters;

// Opens a wss:// URL: the socket id; 0 for a refused URL or no free slot.
int32_t game_shell_relay_open(const char *url_utf8);
// 1 when the text was handed to the task; 0 when the socket is not open or stale.
int32_t game_shell_relay_send(int32_t socket, const char *utf8, int32_t byte_count);
// >0: bytes of the oldest message copied to out and removed; 0: none, or a
// stale id; -n: capacity < n, the message is kept (grow to n and poll again).
// A socket the relay closed stays readable until its slot is taken again, so
// a text the relay sent just before closing (seat_moved) is never lost; an
// abandoned socket is never read.
int32_t game_shell_relay_poll(int32_t socket, char *out, int32_t capacity);
void game_shell_relay_status(int32_t socket, GameShellRelayStatus *out);
void game_shell_relay_ping(int32_t socket);
// Abandons the socket now (queue emptied, never read again); the slot frees on task completion.
void game_shell_relay_close(int32_t socket, int32_t close_code);
void game_shell_relay_counters(GameShellRelayCounters *out);
// Playtest only (the game honors --relay-trust-anchor only with --playtest):
// every later TLS handshake trusts this one authority (a DER or PEM
// certificate) and nothing else; a server it does not vouch for is refused
// and counted in server_trust_refusals. Without it the system trust decides,
// as always. 1 when the certificate was read; 0 (nothing changes) otherwise.
int32_t game_shell_relay_trust_anchor(const char *certificate_path_utf8);
// Waits up to timeout_ms on the calling thread for every text handed to a
// task to be written or to fail: 1 when none is left in flight, 0 at the
// deadline. A game calls it from will_quit after its final party copy.
int32_t game_shell_relay_wait_for_sends(int32_t timeout_ms);

// --- Rooms: the invite overlay, the Room menu and the join sheet
// (reports/week-relay-2026-11-28/GK8M2/mac-relay-design.md section 4) ---
typedef struct { float x, y, width, height; } GameShellRect; // world units
typedef enum {
  GameShellRoomCommandNone = 0,
  GameShellRoomCommandHost = 1,
  GameShellRoomCommandToggleInvite = 2,
  GameShellRoomCommandJoin = 3,   // the join sheet was confirmed; its text waits in game_shell_take_join_text
  GameShellRoomCommandLeave = 4
} GameShellRoomCommand;

// The invite panel: modules row-major, 1 dark, module_count per side. The
// shim draws an sRGB bitmap at 3 pixels per world unit (the recording's
// scale): a white square on the left with the modules in black at a whole
// number of pixels per module and a 4-module quiet zone, the code in large
// system bold on the right, and the link under it on two lines. It is
// drawn through the HUD's premultiplied pipeline with nearest sampling, in
// the window and in the recording. On the first recorded frame that shows
// it, the recorder writes <recording without extension>_invite.png.
void game_shell_set_invite(const char *join_url_utf8, const char *code_utf8, const uint8_t *modules, int32_t module_count,
                           const GameShellRect *panel, int32_t is_shown);
// The oldest Room menu choice not yet taken (GameShellRoomCommand); 0 when none.
int32_t game_shell_take_room_command(void);
// The text the join sheet took (a code or a pasted link): bytes copied, 0 when none, -n when capacity < n (kept).
int32_t game_shell_take_join_text(char *out, int32_t capacity);

#endif
