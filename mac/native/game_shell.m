// The Mac shell for a kit game (reports/week-relay-2026-11-28/GK8/mac-design.md section 4):
// an AppKit window with a Metal view, keyboard and mouse from AppKit events,
// controllers from the GameController framework, and a frame recorder for
// the scripted playtest. The game's Crystal side draws by submitting
// colored triangles in world units each frame; the HUD is text drawn with
// Core Text into a texture, so it shows in the window and in the recording.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import <GameController/GameController.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include "game_shell.h"
#include <libproc.h>
#include <stdatomic.h>
#include <os/lock.h>
#include <pthread.h>

#define MAX_FRAMES_IN_FLIGHT 3
#define VERTEX_CAPACITY 65536
#define SAMPLE_COUNT 4

static NSString *const kShaderSource =
  @"#include <metal_stdlib>\n"
   "using namespace metal;\n"
   "struct VertexIn { packed_float2 position; packed_float4 color; };\n"
   "struct VertexOut { float4 position [[position]]; float4 color; float2 uv; };\n"
   "vertex VertexOut shape_vertex(const device VertexIn *list [[buffer(0)]], constant float2 &world [[buffer(1)]], uint index [[vertex_id]]) {\n"
   "  VertexIn v = list[index];\n"
   "  VertexOut out;\n"
   "  out.position = float4(v.position.x / world.x * 2.0 - 1.0, 1.0 - v.position.y / world.y * 2.0, 0.0, 1.0);\n"
   "  out.color = v.color; out.uv = float2(0.0);\n"
   "  return out;\n"
   "}\n"
   "fragment float4 shape_fragment(VertexOut in [[stage_in]]) { return in.color; }\n"
   "vertex VertexOut hud_vertex(uint index [[vertex_id]], constant float &top_share [[buffer(0)]]) {\n"
   "  float2 corners[4] = { float2(0,0), float2(1,0), float2(0,1), float2(1,1) };\n"
   "  float2 c = corners[index];\n"
   "  VertexOut out;\n"
   "  out.position = float4(c.x * 2.0 - 1.0, 1.0 - c.y * top_share * 2.0, 0.0, 1.0);\n"
   "  out.color = float4(1.0); out.uv = c;\n"
   "  return out;\n"
   "}\n"
   "fragment float4 hud_fragment(VertexOut in [[stage_in]], texture2d<float> hud [[texture(0)]]) {\n"
   "  constexpr sampler s(filter::linear);\n"
   "  return hud.sample(s, in.uv);\n"
   "}\n"
   "vertex VertexOut invite_vertex(uint index [[vertex_id]], constant float4 &rect [[buffer(0)]], constant float2 &world [[buffer(1)]]) {\n"
   "  float2 corners[4] = { float2(0,0), float2(1,0), float2(0,1), float2(1,1) };\n"
   "  float2 c = corners[index];\n"
   "  float2 p = rect.xy + c * rect.zw;\n"
   "  VertexOut out;\n"
   "  out.position = float4(p.x / world.x * 2.0 - 1.0, 1.0 - p.y / world.y * 2.0, 0.0, 1.0);\n"
   "  out.color = float4(1.0); out.uv = c;\n"
   "  return out;\n"
   "}\n"
   "fragment float4 invite_fragment(VertexOut in [[stage_in]], texture2d<float> invite [[texture(0)]]) {\n"
   "  constexpr sampler s(filter::nearest);\n"
   "  return invite.sample(s, in.uv);\n"
   "}\n";

@class GameShellView;

@interface GameShell : NSObject <NSApplicationDelegate, NSWindowDelegate>
@property(nonatomic) GameShellSettings settings;
@property(nonatomic) GameShellCallbacks callbacks;
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) GameShellView *view;
@property(nonatomic, strong) id<MTLDevice> device;
@property(nonatomic, strong) id<MTLCommandQueue> queue;
@property(nonatomic, strong) id<MTLRenderPipelineState> shapePipeline;
@property(nonatomic, strong) id<MTLRenderPipelineState> hudPipeline;
@property(nonatomic, strong) id<MTLRenderPipelineState> invitePipeline;
@property(nonatomic, strong) id<MTLTexture> inviteTexture;
@property(nonatomic, strong) NSArray<id<MTLBuffer>> *vertexBuffers;
@property(nonatomic, strong) id<MTLTexture> windowSampleTexture;
@property(nonatomic, strong) id<MTLTexture> recordSampleTexture;
@property(nonatomic, strong) id<MTLTexture> hudTexture;
@property(nonatomic, strong) NSMutableArray *controllerSlots; // GCController or NSNull
@property(nonatomic, strong) NSTimer *frameTimer;
@property(nonatomic, strong) AVAssetWriter *writer;
@property(nonatomic, strong) AVAssetWriterInput *writerInput;
@property(nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor *adaptor;
@property(nonatomic) dispatch_queue_t recordQueue;
@property(nonatomic, strong) id<NSObject> activity;
@end

static GameShell *gShell = nil;
static dispatch_semaphore_t gFrameSemaphore;
static int gBufferIndex = 0;
static int32_t gVertexCount = 0;
static GameShellKeyboard gKeyboard;
static GameShellMouse gMouse;
// Written from the main thread, the Metal completion thread and the record
// queue, so every field is atomic; game_shell_counters copies them out.
static struct {
  _Atomic int64_t frames_rendered, frames_recorded, drawables_presented, keys_routed_through_application,
    keys_routed_through_window, frames_dropped_by_recorder, stills_written;
} gCounters;
#define SAMPLE_LIST_CAPACITY 65536
typedef struct { double values[SAMPLE_LIST_CAPACITY]; int32_t count; } SampleList;
static SampleList gGpuSamples, gResponseSamples, gIntervalSamples;
static os_unfair_lock gSampleLock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<NSEvent *> *gPendingKeyEvents = nil;
static CFTimeInterval gOldestUnansweredKeyAt = 0;
static CFTimeInterval gResponseKeyAtThisFrame = 0;
static BOOL gIsFinished = NO;

static void add_sample(SampleList *list, double value) {
  os_unfair_lock_lock(&gSampleLock);
  if (list->count < SAMPLE_LIST_CAPACITY) list->values[list->count++] = value;
  os_unfair_lock_unlock(&gSampleLock);
}

static int32_t copy_samples(SampleList *list, double *out, int32_t capacity) {
  os_unfair_lock_lock(&gSampleLock);
  int32_t count = list->count < capacity ? list->count : capacity;
  memcpy(out, list->values, sizeof(double) * count);
  os_unfair_lock_unlock(&gSampleLock);
  return count;
}
// The invite overlay and the Room menu (main thread only).
#define INVITE_PIXELS_PER_WORLD_UNIT 3.0
#define ROOM_COMMAND_CAPACITY 16
static NSString *gInviteJoinUrl = nil;
static NSString *gInviteCode = nil;
static NSData *gInviteModules = nil;
static int32_t gInviteModuleCount = 0;
static GameShellRect gInvitePanel;
static BOOL gIsInviteShown = NO;
static BOOL gInviteChanged = NO;
static BOOL gIsInviteStillWritten = NO;
static int32_t gRoomCommands[ROOM_COMMAND_CAPACITY];
static int32_t gRoomCommandCount = 0;
static NSData *gJoinText = nil;
static BOOL gIsJoinSheetOpen = NO;
static void queue_room_command(int32_t command) {
  if (gRoomCommandCount < ROOM_COMMAND_CAPACITY) gRoomCommands[gRoomCommandCount++] = command;
}
static NSString *gHudLines[GAME_SHELL_HUD_LINES];
static BOOL gHudChanged = YES;
static CFTimeInterval gLastFrameAt = 0;
static CFTimeInterval gRecordStartedAt = 0;
static CVMetalTextureCacheRef gTextureCache = NULL;
static int gRecordWidth = 0, gRecordHeight = 0;
static BOOL gIsQuitting = NO;
static BOOL gIsQuitRequested = NO;
#define WORK_SAMPLE_CAPACITY 65536
static double gWorkSamples[WORK_SAMPLE_CAPACITY];
static int32_t gWorkSampleCount = 0;
static NSString *gRecordingPath = nil;
static CVPixelBufferRef gLastRecordedFrame = NULL;

// --- Pool diagnostics (build_mac_app.rb --pool-diagnostics) ---
// The GK8/GK8M2 crash is objc_autoreleasePoolPop faulting at 0x10 as the
// frame tick pops its pool. These checks abort with the step that broke the
// tick pool: a reentered tick, a pool token that changed, or the tick pool
// popped from under the tick (its page no longer holds the boundary).
#ifdef GAME_SHELL_POOL_DIAGNOSTICS
#include <execinfo.h>
#include <pthread.h>
void *objc_autoreleasePoolPush(void);
void objc_autoreleasePoolPop(void *token);
static int gTickDepth = 0;
static int64_t gTickNumber = 0;
static const char *gTickStep = "idle";
static void *gTickToken = NULL;
static void pool_diagnostic_fail(const char *what) {
  fprintf(stderr, "game_shell pool diagnostic: %s (tick %lld, step %s, depth %d, token %p)\n", what, (long long)gTickNumber, gTickStep, gTickDepth, gTickToken);
  void *frames[96];
  int count = backtrace(frames, 96);
  backtrace_symbols_fd(frames, count, 2);
  // _exit, not abort: a crash report makes the next launch stop on AppKit's reopen-windows alert.
  _exit(134);
}
// The pool page holding token (objc4 AutoreleasePoolPage: 16-byte magic, then next, then thread).
static BOOL pool_page_holds(void *token) {
  static const uint32_t magic[4] = { 0xA1A1A1A1, 0x4F545541 /* AUTO */, 0x454C4552 /* RELE */, 0x21455341 /* ASE! */ };
  // The smallest page size first: a 16 KiB-aligned base can be another pool page.
  uintptr_t sizes[2] = { 4096, 16384 };
  for (int i = 0; i < 2; i++) {
    uintptr_t base = (uintptr_t)token & ~(sizes[i] - 1);
    if (memcmp((const void *)base, magic, sizeof(magic)) != 0) continue;
    if ((uintptr_t)token < base + 0x38) continue;
    uintptr_t next = *(uintptr_t *)(base + 16);
    pthread_t thread = *(pthread_t *)(base + 24);
    if (thread != pthread_self()) return NO;
    return next > (uintptr_t)token && *(void **)token == NULL;
  }
  return NO;
}
static void pool_check(const char *step) {
  if (gTickDepth == 0) return;
  gTickStep = step;
  if (!pthread_main_np()) pool_diagnostic_fail("the frame is running on a thread other than the main thread");
  if (!pool_page_holds(gTickToken)) pool_diagnostic_fail("the tick pool was popped from under the tick");
}
#define POOL_CHECK(step) pool_check(step)

// A fault while the tick pool pops: name the object being released. In
// AutoreleasePoolPage::releaseUntil the entry being released is in x21 and
// objc_release runs frameless, so x21 still holds it at the fault. With
// MallocStackLogging=1 in the app's environment, malloc_history prints that
// block's allocation and free stacks before the process exits.
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
#include <dlfcn.h>
#include <malloc/malloc.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
extern char **environ;
static void print_symbol(const char *label, uintptr_t address) {
  Dl_info info;
  if (dladdr((void *)address, &info) && info.dli_sname) fprintf(stderr, "  %s 0x%lx %s+%ld (%s)\n", label, (unsigned long)address, info.dli_sname, (long)(address - (uintptr_t)info.dli_saddr), info.dli_fname);
  else fprintf(stderr, "  %s 0x%lx\n", label, (unsigned long)address);
}
static void print_block(const char *label, uintptr_t address) {
  uint64_t words[6] = { 0 };
  mach_vm_size_t got = 0;
  kern_return_t status = mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)address, sizeof(words), (mach_vm_address_t)words, &got);
  fprintf(stderr, "  %s 0x%lx: %s words %016llx %016llx %016llx %016llx %016llx %016llx malloc_size %zu\n", label, (unsigned long)address,
          status == KERN_SUCCESS ? "readable" : "unreadable", words[0], words[1], words[2], words[3], words[4], words[5],
          status == KERN_SUCCESS ? malloc_size((const void *)address) : 0);
}
static void run_malloc_history(uintptr_t address) {
  if (!getenv("MallocStackLogging") || address < 4096) return;
  char pid[32], block[32];
  snprintf(pid, sizeof(pid), "%d", getpid());
  snprintf(block, sizeof(block), "0x%lx", (unsigned long)address);
  char *arguments[] = { "/usr/bin/malloc_history", pid, "-fullStacks", block, NULL };
  pid_t child = 0;
  if (posix_spawn(&child, arguments[0], NULL, NULL, arguments, environ) == 0) { int status = 0; waitpid(child, &status, 0); }
}
static void pool_fault_handler(int signal_number, siginfo_t *info, void *context) {
  ucontext_t *uc = context;
  fprintf(stderr, "game_shell pool diagnostic: signal %d at address %p (tick %lld, step %s, depth %d)\n", signal_number, info->si_addr,
          (long long)gTickNumber, gTickStep, gTickDepth);
  print_symbol("pc", (uintptr_t)uc->uc_mcontext->__ss.__pc);
  print_symbol("lr", (uintptr_t)uc->uc_mcontext->__ss.__lr);
  for (int i = 0; i < 29; i++) fprintf(stderr, "  x%d=0x%llx%s", i, uc->uc_mcontext->__ss.__x[i], i % 4 == 3 ? "\n" : "");
  fprintf(stderr, "\n");
  uintptr_t released = (uintptr_t)uc->uc_mcontext->__ss.__x[21];
  print_block("x21 (entry being released)", released);
  print_block("x0", (uintptr_t)uc->uc_mcontext->__ss.__x[0]);
  void *frames[64];
  int count = backtrace(frames, 64);
  backtrace_symbols_fd(frames, count, 2);
  run_malloc_history(released);
  fflush(stderr);
  _exit(139);
}
static void install_pool_fault_handler(void) {
  struct sigaction action;
  memset(&action, 0, sizeof(action));
  action.sa_sigaction = pool_fault_handler;
  action.sa_flags = SA_SIGINFO | SA_ONSTACK;
  sigemptyset(&action.sa_mask);
  sigaction(SIGSEGV, &action, NULL);
  sigaction(SIGBUS, &action, NULL);
}
#else
#define POOL_CHECK(step) ((void)0)
#endif

@interface GameShell (Letterbox)
- (NSRect)letterboxIn:(NSRect)bounds;
@end

@interface GameShellView : MTKView
@end

@implementation GameShellView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (void)keyDown:(NSEvent *)event {
  if (event.keyCode < GAME_SHELL_KEY_COUNT) gKeyboard.held[event.keyCode] = 1;
}
- (void)keyUp:(NSEvent *)event {
  if (event.keyCode < GAME_SHELL_KEY_COUNT) gKeyboard.held[event.keyCode] = 0;
}
- (void)flagsChanged:(NSEvent *)event {
  // Modifier keys come only as flag changes; a modifier is held while its flag is set.
  NSEventModifierFlags flags = event.modifierFlags;
  uint16_t code = event.keyCode;
  if (code >= GAME_SHELL_KEY_COUNT) return;
  BOOL isHeld = NO;
  switch (code) {
    case 56: case 60: isHeld = (flags & NSEventModifierFlagShift) != 0; break;
    case 59: case 62: isHeld = (flags & NSEventModifierFlagControl) != 0; break;
    case 58: case 61: isHeld = (flags & NSEventModifierFlagOption) != 0; break;
    case 55: case 54: isHeld = (flags & NSEventModifierFlagCommand) != 0; break;
    default: return;
  }
  gKeyboard.held[code] = isHeld ? 1 : 0;
}
- (NSPoint)worldPointFor:(NSEvent *)event {
  NSPoint local = [self convertPoint:event.locationInWindow fromView:nil];
  NSRect content = [gShell letterboxIn:self.bounds];
  float x = (local.x - content.origin.x) / content.size.width * gShell.settings.world_width;
  float y = (1.0 - (local.y - content.origin.y) / content.size.height) * gShell.settings.world_height;
  return NSMakePoint(x, y);
}
- (void)mouseDown:(NSEvent *)event { NSPoint p = [self worldPointFor:event]; gMouse.x = p.x; gMouse.y = p.y; gMouse.is_primary_held = 1; gMouse.click_count += 1; }
- (void)mouseDragged:(NSEvent *)event { NSPoint p = [self worldPointFor:event]; gMouse.x = p.x; gMouse.y = p.y; }
- (void)mouseUp:(NSEvent *)event { NSPoint p = [self worldPointFor:event]; gMouse.x = p.x; gMouse.y = p.y; gMouse.is_primary_held = 0; }
- (void)mouseMoved:(NSEvent *)event { NSPoint p = [self worldPointFor:event]; gMouse.x = p.x; gMouse.y = p.y; }
@end

// Writes one recorded frame as a PNG next to the movie: <movie name>_<label>.png.
static void write_still(CVPixelBufferRef pixelBuffer, NSString *label) {
  if (!gRecordingPath) return;
  NSString *path = [[gRecordingPath stringByDeletingPathExtension] stringByAppendingFormat:@"_%@.png", label];
  CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
  CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef context = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pixelBuffer), CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer),
                                               8, CVPixelBufferGetBytesPerRow(pixelBuffer), space, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
  CGImageRef image = context ? CGBitmapContextCreateImage(context) : NULL;
  CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
  if (image) {
    CGImageDestinationRef destination = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    if (destination) { CGImageDestinationAddImage(destination, image, NULL); if (CGImageDestinationFinalize(destination)) atomic_fetch_add(&gCounters.stills_written, 1); CFRelease(destination); }
    CGImageRelease(image);
  }
  if (context) CGContextRelease(context);
  CGColorSpaceRelease(space);
}

// Sends the keys posted since the last frame: through the application when the
// window is key (application, key window, view), else through the window's own
// sendEvent: (a locked or inactive console session); both end in the view's keyDown:.
static void deliver_pending_keys(void) {
  if (gPendingKeyEvents.count == 0) return;
  NSArray<NSEvent *> *events = [gPendingKeyEvents copy];
  [gPendingKeyEvents removeAllObjects];
  for (NSEvent *event in events) {
    if (gShell.window.isKeyWindow) {
      [NSApp sendEvent:event];
      atomic_fetch_add(&gCounters.keys_routed_through_application, 1);
    } else {
      [gShell.window sendEvent:event];
      atomic_fetch_add(&gCounters.keys_routed_through_window, 1);
    }
  }
}

// A game callback (the frame, will_quit) must come back on the main thread: a Crystal runtime
// that moves fibers between threads would resume it elsewhere (the GK8M2 pool crash). Stop with
// the cause named; _exit, not abort, as the pool diagnostics do, because a crash report makes the
// next launch stop on the AppKit reopen-windows alert and stalls automated playtest runs.
static void stop_unless_on_main_thread(const char *callback) {
  if (pthread_main_np()) return;
  fprintf(stderr, "game_shell: the game's %s returned on a thread other than the main thread; build with tooling/build_mac_app.rb (-Dwithout_mt)\n", callback);
  _exit(134);
}

@implementation GameShell

- (NSRect)letterboxIn:(NSRect)bounds {
  CGFloat aspect = self.settings.world_width / self.settings.world_height;
  CGFloat width = bounds.size.width, height = bounds.size.height;
  if (width / height > aspect) width = height * aspect; else height = width / aspect;
  return NSMakeRect(bounds.origin.x + (bounds.size.width - width) / 2, bounds.origin.y + (bounds.size.height - height) / 2, width, height);
}

- (void)buildMenu {
  NSMenu *bar = [[NSMenu alloc] init];
  NSMenuItem *appItem = [[NSMenuItem alloc] init];
  [bar addItem:appItem];
  NSMenu *appMenu = [[NSMenu alloc] init];
  NSString *title = [NSString stringWithUTF8String:self.settings.title];
  [appMenu addItemWithTitle:[@"Hide " stringByAppendingString:title] action:@selector(hide:) keyEquivalent:@"h"];
  [appMenu addItem:[NSMenuItem separatorItem]];
  [appMenu addItemWithTitle:[@"Quit " stringByAppendingString:title] action:@selector(terminate:) keyEquivalent:@"q"];
  appItem.submenu = appMenu;
  NSMenuItem *windowItem = [[NSMenuItem alloc] init];
  [bar addItem:windowItem];
  NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
  [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
  [windowMenu addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"];
  windowItem.submenu = windowMenu;
  NSMenuItem *roomItem = [[NSMenuItem alloc] init];
  [bar addItem:roomItem];
  NSMenu *roomMenu = [[NSMenu alloc] initWithTitle:@"Room"];
  NSMenuItem *host = [roomMenu addItemWithTitle:@"Host a Room" action:@selector(hostRoom:) keyEquivalent:@"h"];
  host.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
  host.target = self;
  [roomMenu addItemWithTitle:@"Show Invite" action:@selector(toggleInvite:) keyEquivalent:@"i"].target = self;
  [roomMenu addItemWithTitle:@"Join a Room..." action:@selector(joinRoom:) keyEquivalent:@"j"].target = self;
  NSMenuItem *leave = [roomMenu addItemWithTitle:@"Leave Room" action:@selector(leaveRoom:) keyEquivalent:@"l"];
  leave.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
  leave.target = self;
  roomItem.submenu = roomMenu;
  NSApp.mainMenu = bar;
  NSApp.windowsMenu = windowMenu;
}

- (void)hostRoom:(id)sender { queue_room_command(GameShellRoomCommandHost); }
- (void)toggleInvite:(id)sender { queue_room_command(GameShellRoomCommandToggleInvite); }
- (void)leaveRoom:(id)sender { queue_room_command(GameShellRoomCommandLeave); }

// The join sheet: a code or a pasted link. It runs as a sheet, so the frame
// timer keeps running; the game decides whether the text is a room code.
- (void)joinRoom:(id)sender {
  if (gIsJoinSheetOpen || !self.window) return;
  gIsJoinSheetOpen = YES;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = @"Join a Room";
  alert.informativeText = @"Type the room's four-letter code, or paste its invite link.";
  [alert addButtonWithTitle:@"Join"];
  [alert addButtonWithTitle:@"Cancel"];
  NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 280, 24)];
  field.placeholderString = @"BCDF";
  alert.accessoryView = field;
  alert.window.initialFirstResponder = field;
  [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
    gIsJoinSheetOpen = NO;
    if (response != NSAlertFirstButtonReturn) return;
    gJoinText = [field.stringValue dataUsingEncoding:NSUTF8StringEncoding];
    queue_room_command(GameShellRoomCommandJoin);
  }];
}

- (BOOL)buildMetal {
  self.device = MTLCreateSystemDefaultDevice();
  if (!self.device) { fprintf(stderr, "game_shell: no Metal device\n"); return NO; }
  self.queue = [self.device newCommandQueue];
  NSError *error = nil;
  id<MTLLibrary> library = [self.device newLibraryWithSource:kShaderSource options:nil error:&error];
  if (!library) { fprintf(stderr, "game_shell: shader compile failed: %s\n", error.localizedDescription.UTF8String); return NO; }

  MTLRenderPipelineDescriptor *shape = [[MTLRenderPipelineDescriptor alloc] init];
  shape.vertexFunction = [library newFunctionWithName:@"shape_vertex"];
  shape.fragmentFunction = [library newFunctionWithName:@"shape_fragment"];
  shape.rasterSampleCount = SAMPLE_COUNT;
  shape.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
  shape.colorAttachments[0].blendingEnabled = YES;
  shape.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
  shape.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
  shape.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
  shape.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
  self.shapePipeline = [self.device newRenderPipelineStateWithDescriptor:shape error:&error];
  if (!self.shapePipeline) { fprintf(stderr, "game_shell: pipeline failed: %s\n", error.localizedDescription.UTF8String); return NO; }

  MTLRenderPipelineDescriptor *hud = [shape copy];
  hud.vertexFunction = [library newFunctionWithName:@"hud_vertex"];
  hud.fragmentFunction = [library newFunctionWithName:@"hud_fragment"];
  hud.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne; // the HUD bitmap is premultiplied
  self.hudPipeline = [self.device newRenderPipelineStateWithDescriptor:hud error:&error];
  if (!self.hudPipeline) { fprintf(stderr, "game_shell: HUD pipeline failed: %s\n", error.localizedDescription.UTF8String); return NO; }

  MTLRenderPipelineDescriptor *invite = [hud copy];
  invite.vertexFunction = [library newFunctionWithName:@"invite_vertex"];
  invite.fragmentFunction = [library newFunctionWithName:@"invite_fragment"];
  self.invitePipeline = [self.device newRenderPipelineStateWithDescriptor:invite error:&error];
  if (!self.invitePipeline) { fprintf(stderr, "game_shell: invite pipeline failed: %s\n", error.localizedDescription.UTF8String); return NO; }

  NSMutableArray *buffers = [NSMutableArray array];
  for (int i = 0; i < MAX_FRAMES_IN_FLIGHT; i++) {
    [buffers addObject:[self.device newBufferWithLength:sizeof(GameShellVertex) * VERTEX_CAPACITY options:MTLResourceStorageModeShared]];
  }
  self.vertexBuffers = buffers;
  gFrameSemaphore = dispatch_semaphore_create(MAX_FRAMES_IN_FLIGHT);
  return YES;
}

- (id<MTLTexture>)sampleTextureWidth:(NSUInteger)width height:(NSUInteger)height {
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:width height:height mipmapped:NO];
  d.textureType = MTLTextureType2DMultisample;
  d.sampleCount = SAMPLE_COUNT;
  d.usage = MTLTextureUsageRenderTarget;
  d.storageMode = MTLStorageModePrivate;
  return [self.device newTextureWithDescriptor:d];
}

- (void)buildWindow {
  NSRect frame = NSMakeRect(0, 0, self.settings.world_width * self.settings.window_scale, self.settings.world_height * self.settings.window_scale);
  self.window = [[NSWindow alloc] initWithContentRect:frame
                                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                              backing:NSBackingStoreBuffered defer:NO];
  self.window.title = [NSString stringWithUTF8String:self.settings.title];
  self.window.contentMinSize = NSMakeSize(self.settings.world_width * 2, self.settings.world_height * 2);
  self.window.delegate = self;
  self.window.releasedWhenClosed = NO; // ARC owns it; closing must not free it under us
  self.window.acceptsMouseMovedEvents = YES;
  self.view = [[GameShellView alloc] initWithFrame:frame device:self.device];
self.view.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
self.view.colorspace = srgb;
CGColorSpaceRelease(srgb);
  self.view.framebufferOnly = YES;
  self.view.paused = YES;              // the frame timer drives drawing
  self.view.enableSetNeedsDisplay = NO;
  self.view.autoResizeDrawable = YES;
  self.window.contentView = self.view;
  [self.window center];
  [self.window makeKeyAndOrderFront:nil];
  [self.window makeFirstResponder:self.view];
}

// --- Controllers ---

- (int32_t)placeController:(GCController *)controller {
  if (!controller.extendedGamepad) return -1;
  for (NSUInteger i = 0; i < self.controllerSlots.count; i++) if (self.controllerSlots[i] == controller) return (int32_t)i;
  for (NSUInteger i = 0; i < self.controllerSlots.count; i++) {
    if (self.controllerSlots[i] == [NSNull null]) { self.controllerSlots[i] = controller; return (int32_t)i; }
  }
  return -1;
}

- (void)controllerConnected:(NSNotification *)note { [self placeController:note.object]; }
- (void)controllerDisconnected:(NSNotification *)note {
  for (NSUInteger i = 0; i < self.controllerSlots.count; i++) if (self.controllerSlots[i] == note.object) self.controllerSlots[i] = [NSNull null];
}

- (void)watchControllers {
  self.controllerSlots = [NSMutableArray array];
  for (int i = 0; i < GAME_SHELL_CONTROLLER_SLOTS; i++) [self.controllerSlots addObject:[NSNull null]];
  GCController.shouldMonitorBackgroundEvents = NO;
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(controllerConnected:) name:GCControllerDidConnectNotification object:nil];
  [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(controllerDisconnected:) name:GCControllerDidDisconnectNotification object:nil];
  for (GCController *controller in GCController.controllers) [self placeController:controller];
}

// --- Recorder ---

- (void)startRecordingTo:(NSString *)path {
  gRecordWidth = (int)(self.settings.world_width * 3) & ~1;
  gRecordHeight = (int)(self.settings.world_height * 3) & ~1;
  [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
  NSError *error = nil;
  self.writer = [[AVAssetWriter alloc] initWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeMPEG4 error:&error];
  if (!self.writer) { fprintf(stderr, "game_shell: recorder failed: %s\n", error.localizedDescription.UTF8String); return; }
  NSDictionary *output = @{ AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(gRecordWidth), AVVideoHeightKey: @(gRecordHeight),
                            AVVideoCompressionPropertiesKey: @{ AVVideoAverageBitRateKey: @(8000000) },
                            AVVideoColorPropertiesKey: @{ AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                                          AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                                          AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2 } };
  self.writerInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:output];
  self.writerInput.expectsMediaDataInRealTime = YES;
  NSDictionary *pixels = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA), (id)kCVPixelBufferWidthKey: @(gRecordWidth),
                            (id)kCVPixelBufferHeightKey: @(gRecordHeight), (id)kCVPixelBufferMetalCompatibilityKey: @YES,
                            (id)kCVPixelBufferIOSurfacePropertiesKey: @{} };
  self.adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:self.writerInput sourcePixelBufferAttributes:pixels];
  [self.writer addInput:self.writerInput];
  if (![self.writer startWriting]) { fprintf(stderr, "game_shell: recorder could not start: %s\n", self.writer.error.localizedDescription.UTF8String); self.writer = nil; return; }
  [self.writer startSessionAtSourceTime:kCMTimeZero];
  CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, self.device, NULL, &gTextureCache);
  self.recordSampleTexture = [self sampleTextureWidth:gRecordWidth height:gRecordHeight];
  self.recordQueue = dispatch_queue_create("game_shell.recorder", DISPATCH_QUEUE_SERIAL);
  gRecordStartedAt = CACurrentMediaTime();
  gRecordingPath = [path copy];
}

- (void)finishRecording {
  if (!self.writer) return;
dispatch_sync(self.recordQueue, ^{
  if (gLastRecordedFrame) { write_still(gLastRecordedFrame, @"last"); CVPixelBufferRelease(gLastRecordedFrame); gLastRecordedFrame = NULL; }
});
  @try {
    if (self.writer.status == AVAssetWriterStatusWriting) {
      [self.writerInput markAsFinished];
      dispatch_semaphore_t done = dispatch_semaphore_create(0);
      [self.writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
      dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC));
    }
  } @catch (NSException *exception) {
    fprintf(stderr, "game_shell: the recorder failed to finish: %s\n", exception.reason.UTF8String);
  }
  if (self.writer.status != AVAssetWriterStatusCompleted) fprintf(stderr, "game_shell: recording did not finish: %s\n", self.writer.error.localizedDescription.UTF8String);
  self.writer = nil;
}

// --- HUD ---

- (float)hudShare { return self.settings.hud_band_height / self.settings.world_height; }

- (void)redrawHudForWidth:(NSUInteger)width {
  NSUInteger height = (NSUInteger)(width / (self.settings.world_width / self.settings.world_height) * [self hudShare]);
  if (height < 8) height = 8;
  CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, width * 4, space, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
  CGColorSpaceRelease(space);
  CGContextClearRect(context, CGRectMake(0, 0, width, height));
  NSGraphicsContext *previous = NSGraphicsContext.currentContext;
  NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:NO];
  CGFloat fontSize = height * 0.5;
  NSShadow *shadow = [[NSShadow alloc] init];
  shadow.shadowColor = [NSColor colorWithWhite:0 alpha:0.85];
  shadow.shadowOffset = NSMakeSize(0, -fontSize * 0.08);
  shadow.shadowBlurRadius = fontSize * 0.15;
  NSDictionary *attributes = @{ NSFontAttributeName: [NSFont boldSystemFontOfSize:fontSize], NSForegroundColorAttributeName: NSColor.whiteColor, NSShadowAttributeName: shadow };
  NSString *left = gHudLines[0] ?: @"";
  NSString *middle = gHudLines[1] ?: @"";
  NSString *right = gHudLines[2] ?: @"";
  CGFloat y = height * 0.22;
  CGFloat margin = width * 0.02;
  [left drawAtPoint:NSMakePoint(margin, y) withAttributes:attributes];
  NSSize middleSize = [middle sizeWithAttributes:attributes];
  [middle drawAtPoint:NSMakePoint((width - middleSize.width) / 2, y) withAttributes:attributes];
  NSSize rightSize = [right sizeWithAttributes:attributes];
  [right drawAtPoint:NSMakePoint(width - margin - rightSize.width, y) withAttributes:attributes];
  NSGraphicsContext.currentContext = previous;
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:width height:height mipmapped:NO];
  d.usage = MTLTextureUsageShaderRead;
  id<MTLTexture> texture = [self.device newTextureWithDescriptor:d];
  // A bitmap context keeps its top row first in memory, as a Metal texture does.
  [texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:CGBitmapContextGetData(context) bytesPerRow:width * 4];
  CGContextRelease(context);
  self.hudTexture = texture;
}

// --- Invite ---

// The invite bitmap at INVITE_PIXELS_PER_WORLD_UNIT: a dark panel, the QR
// code in a white square on the left (whole pixels per module, a 4-module
// quiet zone), the code on the right and the link under it on two lines.
- (void)redrawInvite {
  self.inviteTexture = nil;
  if (!gIsInviteShown || gInviteModuleCount <= 0 || gInviteModules.length < (NSUInteger)(gInviteModuleCount * gInviteModuleCount)) return;
  NSUInteger width = (NSUInteger)lround(gInvitePanel.width * INVITE_PIXELS_PER_WORLD_UNIT);
  NSUInteger height = (NSUInteger)lround(gInvitePanel.height * INVITE_PIXELS_PER_WORLD_UNIT);
  if (width < 8 || height < 8) return;
  CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, width * 4, space, kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
  CGColorSpaceRelease(space);
  if (!context) return;
  CGContextSetShouldAntialias(context, false);
  CGContextSetRGBFillColor(context, 0.06, 0.07, 0.09, 0.94);
  CGContextFillRect(context, CGRectMake(0, 0, width, height));
  // The QR square: the panel's height, on the left.
  int32_t count = gInviteModuleCount;
  NSUInteger side = height;
  NSUInteger pixelsPerModule = side / (NSUInteger)(count + 8);
  NSUInteger symbol = pixelsPerModule * (NSUInteger)(count + 8);
  CGFloat originX = (CGFloat)(side - symbol) / 2.0, originY = (CGFloat)(height - symbol) / 2.0;
  CGContextSetRGBFillColor(context, 1, 1, 1, 1);
  CGContextFillRect(context, CGRectMake(originX, originY, symbol, symbol));
  CGContextSetRGBFillColor(context, 0, 0, 0, 1);
  const uint8_t *cells = gInviteModules.bytes;
  for (int32_t row = 0; row < count; row++) {
    for (int32_t column = 0; column < count; column++) {
      if (!cells[row * count + column]) continue;
      // Bitmap y runs up; row 0 is the top of the symbol.
      CGFloat x = originX + (CGFloat)((column + 4) * pixelsPerModule);
      CGFloat y = originY + (CGFloat)symbol - (CGFloat)((row + 5) * pixelsPerModule);
      CGContextFillRect(context, CGRectMake(x, y, pixelsPerModule, pixelsPerModule));
    }
  }
  CGContextSetShouldAntialias(context, true);
  NSGraphicsContext *previous = NSGraphicsContext.currentContext;
  NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:context flipped:NO];
  CGFloat scale = INVITE_PIXELS_PER_WORLD_UNIT;
  CGFloat textX = side + 8 * scale;
  NSDictionary *codeAttributes = @{ NSFontAttributeName: [NSFont boldSystemFontOfSize:28 * scale], NSForegroundColorAttributeName: NSColor.whiteColor };
  NSDictionary *linkAttributes = @{ NSFontAttributeName: [NSFont systemFontOfSize:8 * scale], NSForegroundColorAttributeName: [NSColor colorWithWhite:0.86 alpha:1] };
  NSString *code = gInviteCode ?: @"";
  NSSize codeSize = [code sizeWithAttributes:codeAttributes];
  CGFloat codeY = height - 12 * scale - codeSize.height;
  [code drawAtPoint:NSMakePoint(textX, codeY) withAttributes:codeAttributes];
  // The link on two lines: the address without its scheme, then the query.
  NSString *link = gInviteJoinUrl ?: @"";
  NSRange schemeEnd = [link rangeOfString:@"://"];
  if (schemeEnd.location != NSNotFound) link = [link substringFromIndex:NSMaxRange(schemeEnd)];
  NSRange query = [link rangeOfString:@"?"];
  NSString *firstLine = query.location == NSNotFound ? link : [link substringToIndex:query.location];
  NSString *secondLine = query.location == NSNotFound ? @"" : [link substringFromIndex:query.location];
  CGFloat lineHeight = 11 * scale;
  [firstLine drawAtPoint:NSMakePoint(textX, codeY - lineHeight - 2 * scale) withAttributes:linkAttributes];
  [secondLine drawAtPoint:NSMakePoint(textX, codeY - 2 * lineHeight - 2 * scale) withAttributes:linkAttributes];
  NSGraphicsContext.currentContext = previous;
  MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:width height:height mipmapped:NO];
  d.usage = MTLTextureUsageShaderRead;
  id<MTLTexture> texture = [self.device newTextureWithDescriptor:d];
  [texture replaceRegion:MTLRegionMake2D(0, 0, width, height) mipmapLevel:0 withBytes:CGBitmapContextGetData(context) bytesPerRow:width * 4];
  CGContextRelease(context);
  self.inviteTexture = texture;
}

// --- Frames ---

- (void)encodeSceneInto:(id<MTLCommandBuffer>)commands sample:(id<MTLTexture>)sample resolve:(id<MTLTexture>)resolve
               viewport:(MTLViewport)viewport buffer:(id<MTLBuffer>)buffer {
  MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
  pass.colorAttachments[0].texture = sample;
  pass.colorAttachments[0].resolveTexture = resolve;
  pass.colorAttachments[0].loadAction = MTLLoadActionClear;
  pass.colorAttachments[0].storeAction = MTLStoreActionMultisampleResolve;
  pass.colorAttachments[0].clearColor = MTLClearColorMake(self.settings.clear_r, self.settings.clear_g, self.settings.clear_b, 1.0);
  id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
  [encoder setViewport:viewport];
  if (gVertexCount > 0) {
    float world[2] = { self.settings.world_width, self.settings.world_height };
    [encoder setRenderPipelineState:self.shapePipeline];
    [encoder setVertexBuffer:buffer offset:0 atIndex:0];
    [encoder setVertexBytes:world length:sizeof(world) atIndex:1];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:gVertexCount];
  }
  if (self.inviteTexture && gIsInviteShown) {
    float rect[4] = { gInvitePanel.x, gInvitePanel.y, gInvitePanel.width, gInvitePanel.height };
    float world[2] = { self.settings.world_width, self.settings.world_height };
    [encoder setRenderPipelineState:self.invitePipeline];
    [encoder setVertexBytes:rect length:sizeof(rect) atIndex:0];
    [encoder setVertexBytes:world length:sizeof(world) atIndex:1];
    [encoder setFragmentTexture:self.inviteTexture atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
  }
  if (self.hudTexture) {
    float share = [self hudShare];
    [encoder setRenderPipelineState:self.hudPipeline];
    [encoder setVertexBytes:&share length:sizeof(share) atIndex:0];
    [encoder setFragmentTexture:self.hudTexture atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
  }
  [encoder endEncoding];
}

- (void)tick:(NSTimer *)timer {
#ifdef GAME_SHELL_POOL_DIAGNOSTICS
  if (gTickDepth != 0) pool_diagnostic_fail("the frame tick was entered again inside a tick");
  void *token = objc_autoreleasePoolPush();
  gTickToken = token;
  gTickDepth = 1;
  gTickNumber += 1;
  POOL_CHECK("tick start");
  [self tickOnce];
  POOL_CHECK("tick end");
  if (token != gTickToken) pool_diagnostic_fail("the tick pool token changed across the frame");
  gTickDepth = 0;
  gTickStep = "pop";
  objc_autoreleasePoolPop(token);
  gTickStep = "idle";
#else
  @autoreleasepool { [self tickOnce]; }
#endif
}

- (void)tickOnce {
  if (gIsQuitting) return;
  CFTimeInterval now = CACurrentMediaTime();
  double elapsedMs = gLastFrameAt == 0 ? 0.0 : (now - gLastFrameAt) * 1000.0;
  gLastFrameAt = now;
  dispatch_semaphore_wait(gFrameSemaphore, DISPATCH_TIME_FOREVER);
  gBufferIndex = (gBufferIndex + 1) % MAX_FRAMES_IN_FLIGHT;
  gVertexCount = 0;
  CFTimeInterval workStartedAt = CACurrentMediaTime();
  POOL_CHECK("before keys");
  deliver_pending_keys();
  POOL_CHECK("after keys");
  self.callbacks.frame(self.callbacks.data, elapsedMs);
  stop_unless_on_main_thread("frame");
  POOL_CHECK("after the game frame");
  gMouse.click_count = 0;
  [self render];
  POOL_CHECK("after render");
  if (gWorkSampleCount < WORK_SAMPLE_CAPACITY) gWorkSamples[gWorkSampleCount++] = (CACurrentMediaTime() - workStartedAt) * 1000.0;
  // The interval since the last frame, kept here in a fixed buffer so measuring it never grows the game's heap.
  if (elapsedMs > 0.0) add_sample(&gIntervalSamples, elapsedMs);
  if (gIsQuitRequested) [self stopLoop];
}

// Ends [NSApp run] after this frame: stop, then a posted event so run notices at once.
- (void)stopLoop {
  if (gIsQuitting) return;
  gIsQuitting = YES;
  [self.frameTimer invalidate];
  [NSApp stop:nil];
  NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0
                                 windowNumber:0 context:nil subtype:0 data1:0 data2:0];
  [NSApp postEvent:wake atStart:YES];
}

- (void)render {
  id<MTLBuffer> buffer = self.vertexBuffers[gBufferIndex];
  id<MTLCommandBuffer> commands = [self.queue commandBuffer];
  NSUInteger hudWidth = self.writer ? gRecordWidth : (NSUInteger)self.view.drawableSize.width;
  if (gHudChanged || !self.hudTexture) { [self redrawHudForWidth:MAX(hudWidth, 64)]; gHudChanged = NO; }
  if (gInviteChanged) { [self redrawInvite]; gInviteChanged = NO; }
  BOOL isInviteInFrame = gIsInviteShown && self.inviteTexture != nil;

  // The window: drawn only when it is on screen, so a hidden window never waits on a drawable.
  BOOL isVisible = self.window.isVisible && (self.window.occlusionState & NSWindowOcclusionStateVisible);
  id<CAMetalDrawable> drawable = isVisible ? self.view.currentDrawable : nil;
  if (drawable) {
    CGSize size = self.view.drawableSize;
    if (!self.windowSampleTexture || self.windowSampleTexture.width != (NSUInteger)size.width || self.windowSampleTexture.height != (NSUInteger)size.height) {
      self.windowSampleTexture = [self sampleTextureWidth:size.width height:size.height];
    }
    NSRect box = [self letterboxIn:NSMakeRect(0, 0, size.width, size.height)];
    MTLViewport viewport = { box.origin.x, size.height - box.origin.y - box.size.height, box.size.width, box.size.height, 0, 1 };
    [self encodeSceneInto:commands sample:self.windowSampleTexture resolve:drawable.texture viewport:viewport buffer:buffer];
    [commands presentDrawable:drawable];
    atomic_fetch_add(&gCounters.drawables_presented, 1);
  }

  // The recording: every frame into a pixel buffer from the writer's pool.
  CVPixelBufferRef pixelBuffer = NULL;
  CVMetalTextureRef metalTexture = NULL;
  CMTime frameTime = CMTimeMakeWithSeconds(CACurrentMediaTime() - gRecordStartedAt, 600);
  if (self.writer && !(self.adaptor.pixelBufferPool &&
      CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, self.adaptor.pixelBufferPool, &pixelBuffer) == kCVReturnSuccess)) {
    atomic_fetch_add(&gCounters.frames_dropped_by_recorder, 1);
  } else if (self.writer) {
    CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, gTextureCache, pixelBuffer, NULL, MTLPixelFormatBGRA8Unorm, gRecordWidth, gRecordHeight, 0, &metalTexture);
    if (metalTexture) {
      MTLViewport viewport = { 0, 0, gRecordWidth, gRecordHeight, 0, 1 };
      [self encodeSceneInto:commands sample:self.recordSampleTexture resolve:CVMetalTextureGetTexture(metalTexture) viewport:viewport buffer:buffer];
    }
  }
  if (gTextureCache) CVMetalTextureCacheFlush(gTextureCache, 0);
  CFTimeInterval responseKeyAt = gResponseKeyAtThisFrame;
  gResponseKeyAtThisFrame = 0;
  dispatch_queue_t recordQueue = self.recordQueue;
  AVAssetWriterInput *input = self.writerInput;
  AVAssetWriterInputPixelBufferAdaptor *adaptor = self.adaptor;
  [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
    add_sample(&gGpuSamples, (done.GPUEndTime - done.GPUStartTime) * 1000.0);
    if (responseKeyAt > 0) add_sample(&gResponseSamples, (CACurrentMediaTime() - responseKeyAt) * 1000.0);
    if (pixelBuffer && metalTexture) {
      dispatch_async(recordQueue, ^{
        if (input.readyForMoreMediaData && [adaptor appendPixelBuffer:pixelBuffer withPresentationTime:frameTime]) {
          int64_t recorded = atomic_fetch_add(&gCounters.frames_recorded, 1) + 1;
          if (recorded == 120 || recorded == 1200) write_still(pixelBuffer, [NSString stringWithFormat:@"frame_%lld", recorded]);
          if (isInviteInFrame && !gIsInviteStillWritten) { gIsInviteStillWritten = YES; write_still(pixelBuffer, @"invite"); }
          if (gLastRecordedFrame) CVPixelBufferRelease(gLastRecordedFrame);
          gLastRecordedFrame = CVPixelBufferRetain(pixelBuffer);
        } else {
          atomic_fetch_add(&gCounters.frames_dropped_by_recorder, 1);
        }
        CFRelease(metalTexture);
        CVPixelBufferRelease(pixelBuffer);
      });
    } else {
      if (metalTexture) CFRelease(metalTexture);
      if (pixelBuffer) CVPixelBufferRelease(pixelBuffer);
    }
    dispatch_semaphore_signal(gFrameSemaphore);
  }];
  [commands commit];
  atomic_fetch_add(&gCounters.frames_rendered, 1);
}

// --- Application ---

- (void)applicationDidFinishLaunching:(NSNotification *)note {
  // Keeps the app out of App Nap, so the frame timer holds its rate while the window is hidden or the session locked.
  self.activity = [[NSProcessInfo processInfo] beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical reason:@"Game frames"];
  [NSApp activate];
  [self.window makeKeyAndOrderFront:nil];
  NSTimeInterval interval = 1.0 / MAX(self.settings.frames_per_second, 1);
  self.frameTimer = [NSTimer timerWithTimeInterval:interval target:self selector:@selector(tick:) userInfo:nil repeats:YES];
  self.frameTimer.tolerance = interval * 0.1;
  [[NSRunLoop mainRunLoop] addTimer:self.frameTimer forMode:NSRunLoopCommonModes];
}

// Cmd-Q, logout and shutdown finish the frames, the recording and the game's
// will_quit right here, then the app terminates. Closing the window stops the
// loop as game_shell_quit does, so game_shell_run returns.
// Cmd-Q, logout and game_shell_quit all end here: will_quit (the save) runs
// inside the run loop and the process ends with NSTerminateNow, so
// game_shell_run never returns on these paths. Nothing may follow the
// game's perform call in its entry point: it would never run.
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)app {
  gIsQuitting = YES;
  [self.frameTimer invalidate];
  [self finishAfterLoop];
  return NSTerminateNow;
}

- (void)windowWillClose:(NSNotification *)note { gIsQuitRequested = YES; }

- (void)finishAfterLoop {
  if (gIsFinished) return;
  gIsFinished = YES;
  if (self.activity) { [[NSProcessInfo processInfo] endActivity:self.activity]; self.activity = nil; }
  for (int i = 0; i < MAX_FRAMES_IN_FLIGHT; i++) dispatch_semaphore_wait(gFrameSemaphore, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
  [self finishRecording];
  if (self.callbacks.will_quit) {
    self.callbacks.will_quit(self.callbacks.data);
    stop_unless_on_main_thread("will_quit");
  }
}

- (void)windowDidResignKey:(NSNotification *)note {
  memset(gKeyboard.held, 0, sizeof(gKeyboard.held)); // a key held while focus left never sticks
}

@end

// --- The C ABI ---

void game_shell_run(const GameShellSettings *settings, const GameShellCallbacks *callbacks) {
  @autoreleasepool {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    gShell = [[GameShell alloc] init];
    gShell.settings = *settings;
    gShell.callbacks = *callbacks;
#ifdef GAME_SHELL_POOL_DIAGNOSTICS
    install_pool_fault_handler(); // after Crystal installed its own segfault handler
#endif
    if (![gShell buildMetal]) exit(1);
    [gShell buildMenu];
    [gShell buildWindow];
    [gShell watchControllers];
    if (settings->recording_path && settings->recording_path[0]) [gShell startRecordingTo:[NSString stringWithUTF8String:settings->recording_path]];
    NSApp.delegate = gShell;
    [NSApp run];
    [gShell finishAfterLoop];
    [gShell.window orderOut:nil];
  }
}

void game_shell_submit_triangles(const GameShellVertex *list, int32_t count) {
  POOL_CHECK("entering submit_triangles");
  if (count > VERTEX_CAPACITY) count = VERTEX_CAPACITY;
  if (count < 0) count = 0;
  memcpy(gShell.vertexBuffers[gBufferIndex].contents, list, sizeof(GameShellVertex) * count);
  gVertexCount = count;
}

void game_shell_set_hud_text(const char *utf8, int32_t line) {
  POOL_CHECK("entering set_hud_text");
  if (line < 0 || line >= GAME_SHELL_HUD_LINES) return;
  NSString *text = [NSString stringWithUTF8String:utf8 ?: ""];
  if (![text isEqualToString:gHudLines[line]]) { gHudLines[line] = text; gHudChanged = YES; }
}

void game_shell_keyboard_snapshot(GameShellKeyboard *out) {
  POOL_CHECK("entering keyboard_snapshot");
  *out = gKeyboard;
  out->is_window_key = gShell.window.isKeyWindow ? 1 : 0;
}

int32_t game_shell_controller_snapshot(int32_t slot, GameShellController *out) {
  POOL_CHECK("entering controller_snapshot");
  memset(out, 0, sizeof(*out));
  if (slot < 0 || slot >= GAME_SHELL_CONTROLLER_SLOTS) return 0;
  id entry = gShell.controllerSlots[slot];
  if (entry == [NSNull null]) return 0;
  GCController *controller = entry;
  GCExtendedGamepad *pad = controller.extendedGamepad;
  if (!pad) return 0;
  out->is_connected = 1;
  out->is_simulated = controller.isSnapshot ? 1 : 0;
  out->left_x = pad.leftThumbstick.xAxis.value;
  out->left_y = pad.leftThumbstick.yAxis.value;
  out->right_x = pad.rightThumbstick.xAxis.value;
  out->right_y = pad.rightThumbstick.yAxis.value;
  out->left_trigger = pad.leftTrigger.value;
  out->right_trigger = pad.rightTrigger.value;
  out->button_a = pad.buttonA.isPressed;
  out->button_b = pad.buttonB.isPressed;
  out->button_x = pad.buttonX.isPressed;
  out->button_y = pad.buttonY.isPressed;
  out->button_menu = pad.buttonMenu.isPressed;
  out->dpad_up = pad.dpad.up.isPressed;
  out->dpad_down = pad.dpad.down.isPressed;
  out->dpad_left = pad.dpad.left.isPressed;
  out->dpad_right = pad.dpad.right.isPressed;
  return 1;
}

void game_shell_mouse_snapshot(GameShellMouse *out) { *out = gMouse; }
void game_shell_counters(GameShellCounters *out) {
  out->frames_rendered = atomic_load(&gCounters.frames_rendered);
  out->frames_recorded = atomic_load(&gCounters.frames_recorded);
  out->drawables_presented = atomic_load(&gCounters.drawables_presented);
  out->keys_routed_through_application = atomic_load(&gCounters.keys_routed_through_application);
  out->keys_routed_through_window = atomic_load(&gCounters.keys_routed_through_window);
  out->frames_dropped_by_recorder = atomic_load(&gCounters.frames_dropped_by_recorder);
  out->stills_written = atomic_load(&gCounters.stills_written);
}

void game_shell_quit(void) { gIsQuitRequested = YES; }

int64_t game_shell_resident_bytes(void) {
  POOL_CHECK("entering resident_bytes (after GC.collect)");
  struct rusage_info_v4 usage;
  if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0) return -1;
  return (int64_t)usage.ri_phys_footprint;
}

int32_t game_shell_session_locked(void) {
  POOL_CHECK("entering session_locked");
  CFDictionaryRef session = CGSessionCopyCurrentDictionary();
  if (!session) return 0;
  CFBooleanRef locked = CFDictionaryGetValue(session, CFSTR("CGSSessionScreenIsLocked"));
  int32_t answer = (locked && CFBooleanGetValue(locked)) ? 1 : 0;
  CFRelease(session);
  return answer;
}

int32_t game_shell_gpu_time_samples(double *out, int32_t capacity) { return copy_samples(&gGpuSamples, out, capacity); }
int32_t game_shell_response_samples(double *out, int32_t capacity) { return copy_samples(&gResponseSamples, out, capacity); }

int32_t game_shell_frame_interval_samples(double *out, int32_t capacity) { return copy_samples(&gIntervalSamples, out, capacity); }

int32_t game_shell_frame_work_samples(double *out, int32_t capacity) {
  int32_t count = gWorkSampleCount < capacity ? gWorkSampleCount : capacity;
  memcpy(out, gWorkSamples, sizeof(double) * count);
  return count;
}

static void post_key(uint16_t key_code, int32_t is_down, BOOL is_timed) {
  POOL_CHECK("entering post_key");
  NSEvent *event = [NSEvent keyEventWithType:(is_down ? NSEventTypeKeyDown : NSEventTypeKeyUp)
                                    location:NSZeroPoint modifierFlags:0 timestamp:[[NSProcessInfo processInfo] systemUptime]
                                windowNumber:gShell.window.windowNumber context:nil characters:@"" charactersIgnoringModifiers:@""
                                   isARepeat:NO keyCode:key_code];
  if (!gPendingKeyEvents) gPendingKeyEvents = [NSMutableArray array];
  [gPendingKeyEvents addObject:event];
  if (is_timed && gOldestUnansweredKeyAt == 0) gOldestUnansweredKeyAt = CACurrentMediaTime();
}

void game_shell_playtest_post_key(uint16_t key_code, int32_t is_down) { post_key(key_code, is_down, NO); }

void game_shell_playtest_post_timed_key(uint16_t key_code, int32_t is_down) { post_key(key_code, is_down, YES); }

void game_shell_playtest_mark_response(void) {
  if (gOldestUnansweredKeyAt == 0) return;
  gResponseKeyAtThisFrame = gOldestUnansweredKeyAt;
  gOldestUnansweredKeyAt = 0;
}

int32_t game_shell_playtest_add_simulated_controller(void) {
  POOL_CHECK("entering add_simulated_controller");
  GCController *controller = [GCController controllerWithExtendedGamepad];
  return [gShell placeController:controller];
}

void game_shell_playtest_set_simulated_controller(int32_t slot, const GameShellSimulatedControllerValues *values) {
  POOL_CHECK("entering set_simulated_controller");
  if (slot < 0 || slot >= GAME_SHELL_CONTROLLER_SLOTS) return;
  id entry = gShell.controllerSlots[slot];
  if (entry == [NSNull null]) return;
  GCExtendedGamepad *pad = ((GCController *)entry).extendedGamepad;
  [pad.leftThumbstick setValueForXAxis:values->left_x yAxis:values->left_y];
  [pad.rightTrigger setValue:values->right_trigger];
  [pad.buttonA setValue:values->button_a ? 1.0 : 0.0];
  [pad.buttonMenu setValue:values->button_menu ? 1.0 : 0.0];
}

// A simulated controller the playtest unplugs stays referenced until the app
// quits. GK8 kept it on the belief that freeing it caused the pool crash at
// 538701e; GK8M2 found the cause elsewhere (the main fiber moving threads,
// see run_game_shell.cr), and the retain stays as a harmless, bounded hold.
//
// Crash-fix proof harness (GK8 code review 2, MINOR 1): building with
// -DGAME_SHELL_RELEASE_UNPLUGGED_CONTROLLERS_AT_ONCE (build_mac_app.rb
// --release-unplugged-controllers-at-once) leaves the retain out, as at 538701e,
// so an A/B run and an AddressSanitizer run (--address-sanitizer) can show
// whether the early release is the root cause.
static NSMutableArray<GCController *> *gRetiredControllers = nil;

void game_shell_playtest_remove_controller(int32_t slot) {
  POOL_CHECK("entering remove_controller");
  if (slot < 0 || slot >= GAME_SHELL_CONTROLLER_SLOTS) return;
  id entry = gShell.controllerSlots[slot];
  if (entry == [NSNull null]) return;
#ifndef GAME_SHELL_RELEASE_UNPLUGGED_CONTROLLERS_AT_ONCE
  if (!gRetiredControllers) gRetiredControllers = [NSMutableArray array];
  [gRetiredControllers addObject:entry];
#endif
  gShell.controllerSlots[slot] = [NSNull null];
}

// --- Rooms ---

void game_shell_set_invite(const char *join_url_utf8, const char *code_utf8, const uint8_t *modules, int32_t module_count,
                           const GameShellRect *panel, int32_t is_shown) {
  gIsInviteShown = is_shown != 0;
  gInviteJoinUrl = join_url_utf8 ? [NSString stringWithUTF8String:join_url_utf8] : nil;
  gInviteCode = code_utf8 ? [NSString stringWithUTF8String:code_utf8] : nil;
  gInviteModuleCount = (modules && module_count > 0 && module_count <= 177) ? module_count : 0;
  gInviteModules = gInviteModuleCount > 0 ? [NSData dataWithBytes:modules length:(NSUInteger)(module_count * module_count)] : nil;
  if (panel) gInvitePanel = *panel;
  gInviteChanged = YES;
}

int32_t game_shell_take_room_command(void) {
  if (gRoomCommandCount == 0) return GameShellRoomCommandNone;
  int32_t command = gRoomCommands[0];
  memmove(gRoomCommands, gRoomCommands + 1, sizeof(int32_t) * (size_t)(gRoomCommandCount - 1));
  gRoomCommandCount--;
  return command;
}

int32_t game_shell_take_join_text(char *out, int32_t capacity) {
  if (gJoinText == nil) return 0;
  int32_t length = (int32_t)gJoinText.length;
  if (length > capacity) return -length;
  memcpy(out, gJoinText.bytes, (size_t)length);
  gJoinText = nil;
  return length;
}
