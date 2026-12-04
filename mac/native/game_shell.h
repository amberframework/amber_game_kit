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

#endif
