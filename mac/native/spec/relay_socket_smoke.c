// A live check of the relay socket shim, with no window: opens a TLS 1.3
// WebSocket to a relay, sends a well-formed join for a room that does not
// exist, expects `no_room`, closes cleanly (1000) and reads the negotiated
// TLS version. Read-only toward the relay: it opens no room and takes no seat.
//   clang -fobjc-arc -O2 -Wall -Wextra -Werror -Wno-unused-parameter -I mac/native \
//     mac/native/game_shell_relay.m mac/native/game_shell_relay_table.c mac/native/spec/relay_socket_smoke.c \
//     -framework Foundation -framework AppKit -framework Security -o build/relay_socket_smoke
//   build/relay_socket_smoke wss://HOST/PATH/ws      (a relay you may send one wrong code to)
//   build/relay_socket_smoke --offline               (CI: URL refusal and TLS floor only)
#include "game_shell.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static double now_ms(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1.0e6; }

static int wait_for_state(int32_t socket, int32_t state, double timeout_ms, GameShellRelayStatus *status) {
  double deadline = now_ms() + timeout_ms;
  while (now_ms() < deadline) {
    game_shell_relay_status(socket, status);
    if (status->state == state) return 1;
    usleep(10000);
  }
  return 0;
}

int main(int argc, char **argv) {
  if (argc < 2) {
    fprintf(stderr, "usage: relay_socket_smoke wss://HOST/PATH/ws   (or --offline: checks only the URL refusal and the TLS floor)\n");
    return 2;
  }
  const char *url = argv[1];
  GameShellRelayCounters counters;
  game_shell_relay_counters(&counters);
  printf("tls_minimum_version 0x%04x\n", counters.tls_minimum_version);
  if (game_shell_relay_open("ws://example.test/game/ws") != 0) { fprintf(stderr, "FAIL a ws:// URL opened\n"); return 1; }
  if (counters.tls_minimum_version != 0x0304) { fprintf(stderr, "FAIL the TLS floor is not 1.3\n"); return 1; }
  if (strcmp(url, "--offline") == 0) { printf("PASS (offline)\n"); return 0; }

  int32_t socket = game_shell_relay_open(url);
  if (socket == 0) { fprintf(stderr, "FAIL open refused\n"); return 1; }
  GameShellRelayStatus status;
  if (!wait_for_state(socket, GameShellRelayOpen, 10000, &status)) {
    fprintf(stderr, "FAIL not open: state %d error %d\n", status.state, status.error_code);
    return 1;
  }
  printf("open as socket %d\n", socket);

  // A code no room holds right now: letters the relay accepts, picked at random.
  const char *alphabet = "BCDFGHJKLMNPQRSTVWXZ";
  char code[5];
  char player_id[23] = "m-";
  arc4random_buf(code, 4);
  for (int index = 0; index < 4; index++) code[index] = alphabet[(unsigned char)code[index] % 20];
  code[4] = '\0';
  for (int index = 0; index < 20; index++) player_id[2 + index] = "0123456789abcdef"[arc4random_uniform(16)];
  player_id[22] = '\0';
  char join[160];
  int length = snprintf(join, sizeof join, "{\"kind\":\"join\",\"code\":\"%s\",\"player_id\":\"%s\"}", code, player_id);
  if (game_shell_relay_send(socket, join, length) != 1) { fprintf(stderr, "FAIL send refused\n"); return 1; }
  printf("sent %s\n", join);

  int has_no_room = 0;
  char buffer[65536];
  double deadline = now_ms() + 10000;
  while (!has_no_room && now_ms() < deadline) {
    int32_t received = game_shell_relay_poll(socket, buffer, (int32_t)sizeof buffer - 1);
    if (received > 0) {
      buffer[received] = '\0';
      printf("received %s\n", buffer);
      if (strstr(buffer, "\"kind\":\"no_room\"") != NULL) has_no_room = 1;
    } else {
      usleep(10000);
    }
  }
  if (!has_no_room) { fprintf(stderr, "FAIL no `no_room` within 10 s\n"); return 1; }

  game_shell_relay_close(socket, 1000);
  if (!wait_for_state(socket, GameShellRelayClosed, 5000, &status)) {
    fprintf(stderr, "FAIL the task did not complete after close: state %d\n", status.state);
    return 1;
  }
  usleep(200000); // metrics arrive with completion; give the delegate queue a beat
  game_shell_relay_status(socket, &status);
  game_shell_relay_counters(&counters);
  printf("closed: close_code %d error_code %d negotiated_tls_version 0x%04x\n", status.close_code, status.error_code,
         status.negotiated_tls_version);
  printf("counters: opens_started %lld opens_succeeded %lld opens_failed %lld sent %lld received %lld late_callbacks_ignored %lld\n",
         counters.opens_started, counters.opens_succeeded, counters.opens_failed, counters.messages_sent,
         counters.messages_received, counters.late_callbacks_ignored);
  if (game_shell_relay_send(socket, join, length) != 0) { fprintf(stderr, "FAIL a finished id accepted a send\n"); return 1; }
  if (status.negotiated_tls_version != 0x0304) { fprintf(stderr, "FAIL TLS version is not 1.3\n"); return 1; }
  printf("PASS\n");
  return 0;
}
