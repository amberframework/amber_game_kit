// Relay sockets for a kit game on the Mac
// (reports/week-relay-2026-11-28/GK8M2/mac-relay-design.md section 1).
//
// One ephemeral NSURLSession with a TLS 1.3 floor runs every socket on its
// own serial delegate queue. Each task has one GSRelayConnection, found by
// the task's identifier, never by slot, so a late callback from a finished
// task only ever touches that task's object. Text frames are copied into the
// connection's queue; the game drains them once per frame on the main
// thread. gRelayLock (one os_unfair_lock) guards the slot table, every field
// of every connection, both lookups and the counters. It is never held
// across a call into NSURLSession.
#import <AppKit/AppKit.h>
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include "game_shell.h"
#include "game_shell_relay_table.h"
#include <os/lock.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define QUEUE_BYTE_LIMIT (4 * 1024 * 1024)
#define CLOSE_CODE_OVERFLOW 4900

static double now_ms(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1.0e6; }

@interface GSRelayConnection : NSObject
@property(nonatomic) int32_t socketId;
@property(nonatomic, strong) NSURLSessionWebSocketTask *task;
@property(nonatomic) int32_t state;
@property(nonatomic) int32_t closeCode;
@property(nonatomic) int32_t errorCode;
@property(nonatomic) int32_t negotiatedTlsVersion;
@property(nonatomic) double lastPongAtMs; // < 0 before the first pong
@property(nonatomic) int32_t pongsReceived;
@property(nonatomic, strong) NSMutableArray<NSData *> *queue;
@property(nonatomic) int64_t queuedBytes;
@property(nonatomic) BOOL isAbandoned;
@property(nonatomic) BOOL hasOpened;
@end

@implementation GSRelayConnection
@end

@interface GSRelaySessionDelegate : NSObject <NSURLSessionWebSocketDelegate>
@end

static os_unfair_lock gRelayLock = OS_UNFAIR_LOCK_INIT;
static GSRelayTable gRelayTable;
static NSURLSession *gRelaySession = nil;
static GSRelaySessionDelegate *gRelayDelegate = nil;
static NSMutableDictionary<NSNumber *, GSRelayConnection *> *gConnectionByTaskIdentifier = nil;
static GSRelayConnection *gConnectionBySlot[GS_RELAY_SLOT_COUNT + 1];
static GameShellRelayCounters gRelayCounters;
static id gWakeObserver = nil;
static SecCertificateRef gRelayTrustAnchor = NULL; // playtest only; NULL keeps the system trust
static int64_t gSendsInFlight = 0;

// The Crystal side (lib LibGameShell) mirrors these layouts; spec/mac/relay/lib_game_shell_layout_spec.cr checks the same sizes.
_Static_assert(sizeof(GameShellRelayStatus) == 32, "GameShellRelayStatus layout changed: update LibGameShell::RelayStatus");
_Static_assert(sizeof(GameShellRelayCounters) == 120, "GameShellRelayCounters layout changed: update LibGameShell::RelayCounters");
_Static_assert(sizeof(GameShellRect) == 16, "GameShellRect layout changed: update LibGameShell::Rect");

// Under gRelayLock: the connection a socket id names while it holds its slot.
static GSRelayConnection *connection_for_socket(int32_t socket) {
  int32_t slot = gs_relay_table_resolve(&gRelayTable, socket);
  if (slot == 0) return nil;
  GSRelayConnection *connection = gConnectionBySlot[slot];
  return connection.socketId == socket ? connection : nil;
}

// Under gRelayLock: the connection a socket id last named, live or finished,
// as long as its slot has not been taken again and it was not abandoned. A
// socket the relay closed keeps its queue readable this way, so a text sent
// just before the close (seat_moved) is still read.
static GSRelayConnection *readable_connection_for_socket(int32_t socket) {
  int32_t slot = socket > 0 ? socket % GS_RELAY_ID_STRIDE : 0;
  if (slot < 1 || slot > GS_RELAY_SLOT_COUNT) return nil;
  GSRelayConnection *connection = gConnectionBySlot[slot];
  if (connection == nil || connection.socketId != socket || connection.isAbandoned) return nil;
  return connection;
}

// Under gRelayLock: the connection behind a delegate callback, or nil (counted) for a task already gone.
static GSRelayConnection *connection_for_task(NSURLSessionTask *task) {
  GSRelayConnection *connection = gConnectionByTaskIdentifier[@(task.taskIdentifier)];
  if (connection == nil) gRelayCounters.late_callbacks_ignored++;
  return connection;
}

static void cancel_overdue_abandoned_tasks(void) {
  int32_t due[GS_RELAY_SLOT_COUNT];
  NSMutableArray<NSURLSessionWebSocketTask *> *list_of_tasks = [NSMutableArray array];
  os_unfair_lock_lock(&gRelayLock);
  int32_t count = gs_relay_table_take_cancels_due(&gRelayTable, now_ms(), due, GS_RELAY_SLOT_COUNT);
  for (int32_t index = 0; index < count; index++) {
    GSRelayConnection *connection = connection_for_socket(due[index]);
    if (connection.task) [list_of_tasks addObject:connection.task];
  }
  gRelayCounters.abandoned_tasks_cancelled += (int64_t)list_of_tasks.count;
  os_unfair_lock_unlock(&gRelayLock);
  for (NSURLSessionWebSocketTask *task in list_of_tasks) [task cancel];
}

// Outside gRelayLock: asks the task to close and checks back once the 2 s allowance has passed.
static void request_close(NSURLSessionWebSocketTask *task, int32_t close_code) {
  [task cancelWithCloseCode:(NSURLSessionWebSocketCloseCode)close_code reason:nil];
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((GS_RELAY_CANCEL_AFTER_MS + 50.0) * NSEC_PER_MSEC)),
                 dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ cancel_overdue_abandoned_tasks(); });
}

static void receive_next(GSRelayConnection *connection, NSURLSessionWebSocketTask *task) {
  [task receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *message, NSError *error) {
    if (error != nil || message == nil) return; // didCompleteWithError: records the end
    BOOL is_overflowing = NO;
    BOOL is_live = NO;
    os_unfair_lock_lock(&gRelayLock);
    if (connection.isAbandoned || connection.state == GameShellRelayClosed) {
      // An abandoned socket is never read again.
    } else if (message.type == NSURLSessionWebSocketMessageTypeString) {
      NSData *bytes = [message.string dataUsingEncoding:NSUTF8StringEncoding];
      gRelayCounters.messages_received++;
      gRelayCounters.bytes_received += (int64_t)bytes.length;
      if (bytes == nil) {
        gRelayCounters.binary_frames_dropped++;
        is_live = YES;
      } else if (connection.queuedBytes + (int64_t)bytes.length > QUEUE_BYTE_LIMIT) {
        is_overflowing = YES;
        connection.isAbandoned = YES;
        connection.state = GameShellRelayClosing;
        [connection.queue removeAllObjects];
        connection.queuedBytes = 0;
        gRelayCounters.overflow_closes++;
        gs_relay_table_mark_abandoned(&gRelayTable, connection.socketId, now_ms());
      } else {
        [connection.queue addObject:bytes];
        connection.queuedBytes += (int64_t)bytes.length;
        is_live = YES;
      }
    } else {
      gRelayCounters.binary_frames_dropped++;
      is_live = YES;
    }
    os_unfair_lock_unlock(&gRelayLock);
    if (is_overflowing) request_close(task, CLOSE_CODE_OVERFLOW);
    else if (is_live) receive_next(connection, task);
  }];
}

@implementation GSRelaySessionDelegate

// Server trust: the system decides, unless a playtest named an authority
// (game_shell_relay_trust_anchor). Then that authority is the only anchor,
// the system's usual evaluation runs (host name, dates, key usage), and the
// handshake goes on only when it passes. The TLS 1.3 floor is unchanged.
- (void)URLSession:(NSURLSession *)session didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
  completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
  SecTrustRef trust = challenge.protectionSpace.serverTrust;
  if (![challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] || trust == NULL) {
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
    return;
  }
  os_unfair_lock_lock(&gRelayLock);
  SecCertificateRef anchor = gRelayTrustAnchor;
  if (anchor != NULL) CFRetain(anchor);
  os_unfair_lock_unlock(&gRelayLock);
  if (anchor == NULL) {
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
    return;
  }
  NSArray *list_of_anchors = @[ (__bridge id)anchor ];
  OSStatus status = SecTrustSetAnchorCertificates(trust, (__bridge CFArrayRef)list_of_anchors);
  if (status == errSecSuccess) status = SecTrustSetAnchorCertificatesOnly(trust, true);
  CFErrorRef error = NULL;
  BOOL is_trusted = status == errSecSuccess && SecTrustEvaluateWithError(trust, &error);
  if (error != NULL) CFRelease(error);
  CFRelease(anchor);
  if (is_trusted) {
    completionHandler(NSURLSessionAuthChallengeUseCredential, [NSURLCredential credentialForTrust:trust]);
    return;
  }
  os_unfair_lock_lock(&gRelayLock);
  gRelayCounters.server_trust_refusals++;
  os_unfair_lock_unlock(&gRelayLock);
  completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
}

- (void)URLSession:(NSURLSession *)session webSocketTask:(NSURLSessionWebSocketTask *)webSocketTask didOpenWithProtocol:(NSString *)protocol {
  os_unfair_lock_lock(&gRelayLock);
  GSRelayConnection *connection = connection_for_task(webSocketTask);
  BOOL is_live = connection != nil && !connection.isAbandoned;
  if (connection) {
    connection.hasOpened = YES;
    gRelayCounters.opens_succeeded++;
    if (is_live) connection.state = GameShellRelayOpen;
  }
  os_unfair_lock_unlock(&gRelayLock);
  if (is_live) receive_next(connection, webSocketTask);
}

- (void)URLSession:(NSURLSession *)session webSocketTask:(NSURLSessionWebSocketTask *)webSocketTask
    didCloseWithCode:(NSURLSessionWebSocketCloseCode)closeCode reason:(NSData *)reason {
  os_unfair_lock_lock(&gRelayLock);
  GSRelayConnection *connection = connection_for_task(webSocketTask);
  if (connection) {
    connection.closeCode = (int32_t)closeCode;
    if (connection.state != GameShellRelayClosed) connection.state = GameShellRelayClosing;
  }
  os_unfair_lock_unlock(&gRelayLock);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didFinishCollectingMetrics:(NSURLSessionTaskMetrics *)metrics {
  NSNumber *version = nil;
  for (NSURLSessionTaskTransactionMetrics *transaction in metrics.transactionMetrics) {
    if (transaction.negotiatedTLSProtocolVersion != nil) version = transaction.negotiatedTLSProtocolVersion;
  }
  os_unfair_lock_lock(&gRelayLock);
  GSRelayConnection *connection = connection_for_task(task);
  if (connection && version != nil) connection.negotiatedTlsVersion = (int32_t)version.unsignedShortValue;
  os_unfair_lock_unlock(&gRelayLock);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
  os_unfair_lock_lock(&gRelayLock);
  GSRelayConnection *connection = connection_for_task(task);
  if (connection) {
    if (!connection.hasOpened) gRelayCounters.opens_failed++;
    if (error != nil && [error.domain isEqualToString:NSURLErrorDomain]) connection.errorCode = (int32_t)error.code;
    else if (error != nil) connection.errorCode = -1;
    if (connection.closeCode == 0 && [task isKindOfClass:[NSURLSessionWebSocketTask class]]) {
      connection.closeCode = (int32_t)((NSURLSessionWebSocketTask *)task).closeCode;
    }
    connection.state = GameShellRelayClosed;
    connection.task = nil;
    [gConnectionByTaskIdentifier removeObjectForKey:@(task.taskIdentifier)];
    // The slot frees here, and only for this task's own id. The connection
    // stays in gConnectionBySlot until the slot is taken again, so status on
    // the finished id still reads its close code and TLS version (state Closed).
    gs_relay_table_release(&gRelayTable, connection.socketId);
  }
  os_unfair_lock_unlock(&gRelayLock);
}

@end

static void start_session_once(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    gs_relay_table_reset(&gRelayTable);
    memset(&gRelayCounters, 0, sizeof(gRelayCounters));
    gConnectionByTaskIdentifier = [NSMutableDictionary dictionary];
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.TLSMinimumSupportedProtocolVersion = tls_protocol_version_TLSv13;
    configuration.waitsForConnectivity = NO; // the game's frame clock owns timeouts
    gRelayCounters.tls_minimum_version = (int32_t)configuration.TLSMinimumSupportedProtocolVersion;
    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    queue.maxConcurrentOperationCount = 1;
    queue.name = @"game_shell.relay";
    gRelayDelegate = [[GSRelaySessionDelegate alloc] init];
    gRelaySession = [NSURLSession sessionWithConfiguration:configuration delegate:gRelayDelegate delegateQueue:queue];
    gWakeObserver = [[[NSWorkspace sharedWorkspace] notificationCenter]
      addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        os_unfair_lock_lock(&gRelayLock);
        gRelayCounters.wakes++;
        os_unfair_lock_unlock(&gRelayLock);
      }];
  });
}

int32_t game_shell_relay_open(const char *url_utf8) {
  start_session_once();
  if (url_utf8 == NULL) return 0;
  NSURL *url = [NSURL URLWithString:[NSString stringWithUTF8String:url_utf8]];
  if (url == nil || ![url.scheme isEqualToString:@"wss"] || url.host.length == 0) {
    os_unfair_lock_lock(&gRelayLock);
    gRelayCounters.opens_failed++;
    os_unfair_lock_unlock(&gRelayLock);
    return 0;
  }
  NSURLSessionWebSocketTask *task = [gRelaySession webSocketTaskWithURL:url];
  task.maximumMessageSize = GAME_SHELL_RELAY_MAX_MESSAGE_BYTES;
  os_unfair_lock_lock(&gRelayLock);
  gRelayCounters.opens_started++;
  int32_t socket = gs_relay_table_allocate(&gRelayTable);
  if (socket == 0) {
    gRelayCounters.opens_failed++;
    os_unfair_lock_unlock(&gRelayLock);
    return 0;
  }
  GSRelayConnection *connection = [[GSRelayConnection alloc] init];
  connection.socketId = socket;
  connection.task = task;
  connection.state = GameShellRelayConnecting;
  connection.lastPongAtMs = -1.0;
  connection.queue = [NSMutableArray array];
  gConnectionBySlot[socket % GS_RELAY_ID_STRIDE] = connection;
  gConnectionByTaskIdentifier[@(task.taskIdentifier)] = connection;
  os_unfair_lock_unlock(&gRelayLock);
  [task resume];
  return socket;
}

int32_t game_shell_relay_send(int32_t socket, const char *utf8, int32_t byte_count) {
  if (utf8 == NULL || byte_count < 0) return 0;
  os_unfair_lock_lock(&gRelayLock);
  GSRelayConnection *connection = connection_for_socket(socket);
  NSURLSessionWebSocketTask *task = (connection && connection.state == GameShellRelayOpen && !connection.isAbandoned) ? connection.task : nil;
  if (task == nil) {
    gRelayCounters.sends_refused++;
    os_unfair_lock_unlock(&gRelayLock);
    return 0;
  }
  os_unfair_lock_unlock(&gRelayLock);
  NSString *text = [[NSString alloc] initWithBytes:utf8 length:(NSUInteger)byte_count encoding:NSUTF8StringEncoding];
  os_unfair_lock_lock(&gRelayLock);
  if (text == nil) gRelayCounters.sends_refused++;
  else { gRelayCounters.messages_sent++; gRelayCounters.bytes_sent += byte_count; gSendsInFlight++; }
  os_unfair_lock_unlock(&gRelayLock);
  if (text == nil) return 0;
  NSURLSessionWebSocketMessage *message = [[NSURLSessionWebSocketMessage alloc] initWithString:text];
  [task sendMessage:message completionHandler:^(NSError *error) {
    (void)error; // a failed send ends the task, which the link sees
    os_unfair_lock_lock(&gRelayLock);
    gSendsInFlight--;
    os_unfair_lock_unlock(&gRelayLock);
  }];
  return 1;
}

int32_t game_shell_relay_poll(int32_t socket, char *out, int32_t capacity) {
  os_unfair_lock_lock(&gRelayLock);
  GSRelayConnection *connection = readable_connection_for_socket(socket);
  NSData *oldest = connection.queue.firstObject;
  int32_t answer = 0;
  if (oldest != nil) {
    int32_t length = (int32_t)oldest.length;
    if (length > capacity) {
      answer = -length;
    } else {
      memcpy(out, oldest.bytes, (size_t)length);
      [connection.queue removeObjectAtIndex:0];
      connection.queuedBytes -= length;
      answer = length;
    }
  }
  os_unfair_lock_unlock(&gRelayLock);
  return answer;
}

void game_shell_relay_status(int32_t socket, GameShellRelayStatus *out) {
  memset(out, 0, sizeof(*out));
  out->last_pong_age_ms = -1;
  os_unfair_lock_lock(&gRelayLock);
  // A finished socket keeps its last record in its slot until the slot is
  // taken again, so its close code and TLS version stay readable; its state is Closed.
  int32_t slot = (socket > 0) ? socket % GS_RELAY_ID_STRIDE : 0;
  GSRelayConnection *connection = (slot >= 1 && slot <= GS_RELAY_SLOT_COUNT) ? gConnectionBySlot[slot] : nil;
  if (connection != nil && connection.socketId == socket) {
    out->state = connection.state;
    out->close_code = connection.closeCode;
    out->error_code = connection.errorCode;
    out->negotiated_tls_version = connection.negotiatedTlsVersion;
    out->queued_message_count = (int32_t)connection.queue.count;
    out->pongs_received = connection.pongsReceived;
    out->has_opened = connection.hasOpened ? 1 : 0;
    if (connection.lastPongAtMs >= 0) out->last_pong_age_ms = (int32_t)(now_ms() - connection.lastPongAtMs);
  }
  os_unfair_lock_unlock(&gRelayLock);
}

void game_shell_relay_ping(int32_t socket) {
  os_unfair_lock_lock(&gRelayLock);
  GSRelayConnection *connection = connection_for_socket(socket);
  NSURLSessionWebSocketTask *task = (connection && connection.state == GameShellRelayOpen && !connection.isAbandoned) ? connection.task : nil;
  os_unfair_lock_unlock(&gRelayLock);
  if (task == nil) return;
  [task sendPingWithPongReceiveHandler:^(NSError *error) {
    if (error != nil) return;
    os_unfair_lock_lock(&gRelayLock);
    connection.lastPongAtMs = now_ms();
    connection.pongsReceived++;
    os_unfair_lock_unlock(&gRelayLock);
  }];
}

void game_shell_relay_close(int32_t socket, int32_t close_code) {
  os_unfair_lock_lock(&gRelayLock);
  GSRelayConnection *connection = connection_for_socket(socket);
  NSURLSessionWebSocketTask *task = nil;
  if (connection && !connection.isAbandoned) {
    connection.isAbandoned = YES;
    if (connection.state != GameShellRelayClosed) connection.state = GameShellRelayClosing;
    [connection.queue removeAllObjects];
    connection.queuedBytes = 0;
    gs_relay_table_mark_abandoned(&gRelayTable, socket, now_ms());
    task = connection.task;
  }
  os_unfair_lock_unlock(&gRelayLock);
  if (task) request_close(task, close_code);
}

void game_shell_relay_counters(GameShellRelayCounters *out) {
  start_session_once();
  os_unfair_lock_lock(&gRelayLock);
  *out = gRelayCounters;
  os_unfair_lock_unlock(&gRelayLock);
}

// A DER certificate, or the first certificate in a PEM file.
static SecCertificateRef read_certificate(NSData *bytes) {
  SecCertificateRef certificate = SecCertificateCreateWithData(NULL, (__bridge CFDataRef)bytes);
  if (certificate != NULL) return certificate;
  NSString *text = [[NSString alloc] initWithData:bytes encoding:NSASCIIStringEncoding];
  NSRange begin = [text rangeOfString:@"-----BEGIN CERTIFICATE-----"];
  if (text == nil || begin.location == NSNotFound) return NULL;
  NSUInteger body_start = NSMaxRange(begin);
  NSRange end = [text rangeOfString:@"-----END CERTIFICATE-----" options:0 range:NSMakeRange(body_start, text.length - body_start)];
  if (end.location == NSNotFound) return NULL;
  NSString *body = [text substringWithRange:NSMakeRange(body_start, end.location - body_start)];
  NSData *der = [[NSData alloc] initWithBase64EncodedString:body options:NSDataBase64DecodingIgnoreUnknownCharacters];
  return der.length > 0 ? SecCertificateCreateWithData(NULL, (__bridge CFDataRef)der) : NULL;
}

int32_t game_shell_relay_trust_anchor(const char *certificate_path_utf8) {
  start_session_once();
  if (certificate_path_utf8 == NULL) return 0;
  NSData *bytes = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:certificate_path_utf8]];
  SecCertificateRef certificate = bytes.length > 0 ? read_certificate(bytes) : NULL;
  if (certificate == NULL) return 0;
  os_unfair_lock_lock(&gRelayLock);
  SecCertificateRef previous = gRelayTrustAnchor;
  gRelayTrustAnchor = certificate;
  gRelayCounters.is_trusting_anchor = 1;
  os_unfair_lock_unlock(&gRelayLock);
  if (previous != NULL) CFRelease(previous);
  return 1;
}

int32_t game_shell_relay_wait_for_sends(int32_t timeout_ms) {
  double deadline_ms = now_ms() + (double)(timeout_ms > 0 ? timeout_ms : 0);
  while (true) {
    os_unfair_lock_lock(&gRelayLock);
    int64_t in_flight = gSendsInFlight;
    os_unfair_lock_unlock(&gRelayLock);
    if (in_flight <= 0) return 1;
    if (now_ms() >= deadline_ms) return 0;
    usleep(5000);
  }
}
