#import <ApplicationServices/ApplicationServices.h>

#include <Carbon/Carbon.h>
#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#include <unistd.h>

#include "api.h"

static struct {
  int (*main_cid)(void);
  CGError (*disable_update)(int cid);
  CGError (*reenable_update)(int cid);
  CGError (*set_front)(ProcessSerialNumber *psn, uint32_t wid, uint32_t mode);
  CGError (*post_record)(ProcessSerialNumber *psn, uint8_t *bytes);
} sl;

static void sl_load(void) {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    void *h = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
    if (!h) {
      fprintf(stderr, "[harp] SkyLight unavailable, using public APIs\n");
      return;
    }
    sl.main_cid        = dlsym(h, "SLSMainConnectionID");
    sl.disable_update  = dlsym(h, "SLSDisableUpdate");
    sl.reenable_update = dlsym(h, "SLSReenableUpdate");
    sl.set_front       = dlsym(h, "_SLPSSetFrontProcessWithOptions");
    sl.post_record     = dlsym(h, "SLPSPostEventRecordTo");
    if (!sl.main_cid || !sl.disable_update || !sl.reenable_update)
      fprintf(stderr, "[harp] SkyLight update batching unavailable\n");
    if (!sl.set_front || !sl.post_record)
      fprintf(stderr, "[harp] SkyLight focus unavailable, falling back to NSRunningApplication\n");
  });
}

static int sl_freeze(void) {
  sl_load();
  if (!sl.main_cid || !sl.disable_update || !sl.reenable_update) return -1;
  int cid = sl.main_cid();
  sl.disable_update(cid);
  return cid;
}

static void sl_thaw(int cid) {
  if (cid >= 0) sl.reenable_update(cid);
}

#define kCPSUserGenerated 0x200

// Kanagawa palette — defined here so loader and overlay can both use them.
#define KG_BG    [NSColor colorWithRed:0x1a/255.0 green:0x1b/255.0 blue:0x26/255.0 alpha:1.0]
#define KG_HL    [NSColor colorWithRed:0x2d/255.0 green:0x4f/255.0 blue:0x67/255.0 alpha:1.0]
#define KG_FG    [NSColor colorWithRed:0xc0/255.0 green:0xca/255.0 blue:0xf5/255.0 alpha:1.0]
#define KG_DIM   [NSColor colorWithRed:0x56/255.0 green:0x5f/255.0 blue:0x89/255.0 alpha:1.0]
#define KG_ACT   [NSColor colorWithRed:0x7d/255.0 green:0xcf/255.0 blue:0xff/255.0 alpha:1.0]
#define KG_MOV   [NSColor colorWithRed:0xe6/255.0 green:0xc3/255.0 blue:0x84/255.0 alpha:1.0]
#define KG_DEL   [NSColor colorWithRed:0xff/255.0 green:0x5d/255.0 blue:0x62/255.0 alpha:1.0]

static AXUIElementRef find_window(AXUIElementRef ax_app);

int platform_check_accessibility(void) {
  NSDictionary *opts = @{(__bridge id)kAXTrustedCheckOptionPrompt : @NO};
  return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1 : 0;
}

int platform_request_accessibility(void) {
  NSDictionary *opts = @{(__bridge id)kAXTrustedCheckOptionPrompt : @YES};
  return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? 1 : 0;
}

int platform_find_app(const char *bundle_id) {
  NSString *bid = [NSString stringWithUTF8String:bundle_id];
  NSArray<NSRunningApplication *> *apps =
      [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
  if (apps.count == 0)
    return -1;
  return (int)apps.firstObject.processIdentifier;
}

int platform_launch_app(const char *bundle_id) {
  NSString *bid = [NSString stringWithUTF8String:bundle_id];
  NSURL *url =
      [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bid];
  if (!url)
    return -1;

  NSWorkspaceOpenConfiguration *cfg =
      [NSWorkspaceOpenConfiguration configuration];
  cfg.activates = YES;

  dispatch_semaphore_t sem = dispatch_semaphore_create(0);
  __block int pid = -1;

  [[NSWorkspace sharedWorkspace]
      openApplicationAtURL:url
             configuration:cfg
         completionHandler:^(NSRunningApplication *app, NSError *err) {
           if (app)
             pid = (int)app.processIdentifier;
           dispatch_semaphore_signal(sem);
         }];

  dispatch_semaphore_wait(sem,
                          dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
  return pid;
}

// ---------------------------------------------------------------------------
// Loader panel

@interface HarpLoaderView : NSView
@property (nonatomic, strong) NSString      *appName;
@property (nonatomic, strong) NSProgressIndicator *spinner;
@end

@implementation HarpLoaderView

- (instancetype)initWithFrame:(NSRect)frame appName:(NSString *)name {
  self = [super initWithFrame:frame];
  if (self) {
    _appName = name;

    _spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(0, 0, 32, 32)];
    _spinner.style = NSProgressIndicatorStyleSpinning;
    _spinner.controlSize = NSControlSizeRegular;
    [_spinner startAnimation:nil];
    [self addSubview:_spinner];
  }
  return self;
}

- (void)layout {
  [super layout];
  CGFloat cx = self.bounds.size.width  / 2;
  CGFloat cy = self.bounds.size.height / 2;
  _spinner.frame = NSMakeRect(cx - 16, cy + 16, 32, 32);
}

- (void)drawRect:(NSRect)dirtyRect {
  [KG_BG setFill];
  NSRectFill(self.bounds);

  CGFloat cx = self.bounds.size.width  / 2;
  CGFloat cy = self.bounds.size.height / 2;

  NSDictionary *attrs = @{
    NSFontAttributeName:            [NSFont systemFontOfSize:18 weight:NSFontWeightMedium],
    NSForegroundColorAttributeName: KG_DIM,
  };
  NSSize sz = [_appName sizeWithAttributes:attrs];
  [_appName drawAtPoint:NSMakePoint(cx - sz.width / 2, cy - 16) withAttributes:attrs];
}

@end

static NSPanel *g_loader       = nil;
static NSString *g_loading_bid = nil;  // bundle_id currently being loaded, nil if none

static NSRect loader_frame(void) {
  NSPoint mouse = [NSEvent mouseLocation];
  NSScreen *screen = nil;
  for (NSScreen *s in [NSScreen screens]) {
    if (NSMouseInRect(mouse, s.frame, NO)) { screen = s; break; }
  }
  if (!screen) screen = [NSScreen mainScreen];
  return screen.frame;  // full screen, not visibleFrame — covers menubar too
}

void platform_show_loader(const char *bundle_id, const char *app_name) {
  NSString *bid  = [NSString stringWithUTF8String:bundle_id];
  NSString *name = [NSString stringWithUTF8String:app_name];

  dispatch_async(dispatch_get_main_queue(), ^{
    g_loading_bid = bid;

    NSRect frame = loader_frame();

    if (!g_loader) {
      g_loader = [[NSPanel alloc]
          initWithContentRect:frame
                    styleMask:NSWindowStyleMaskNonactivatingPanel | NSWindowStyleMaskBorderless
                      backing:NSBackingStoreBuffered
                        defer:NO];
      g_loader.level             = NSNormalWindowLevel;
      g_loader.backgroundColor   = KG_BG;
      g_loader.opaque            = YES;
      g_loader.hasShadow         = NO;
      g_loader.releasedWhenClosed = NO;
    }

    HarpLoaderView *view = [[HarpLoaderView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)
                                                         appName:name];
    g_loader.contentView = view;
    [g_loader setFrame:frame display:NO];
    [g_loader orderFrontRegardless];
  });
}

void platform_hide_loader(void) {
  dispatch_async(dispatch_get_main_queue(), ^{
    g_loading_bid = nil;
    [g_loader orderOut:nil];
  });
}

// Async launch — fires open on a background queue, polls for a window,
// then on the main queue: fills + hides loader + calls back into Odin.
// cb receives pid (-1 on failure) and the ctx pointer.
// If g_loading_bid no longer matches by the time we land on main, we skip
// fill+hide so a superseding switch isn't disturbed.
void platform_launch_app_async(const char *bundle_id,
                                void (*cb)(int pid, void *ctx),
                                void *ctx) {
  NSString *bid = [NSString stringWithUTF8String:bundle_id];
  NSURL *url = [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bid];
  if (!url) {
    cb(-1, ctx);
    return;
  }

  NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
  cfg.activates = NO;  // we handle focus ourselves via platform_fill_window

  // Capture bid for the staleness check below.
  NSString *launch_bid = bid;

  // Step 1: listen for the process to appear via NSWorkspaceDidLaunchApplicationNotification.
  // This fires the instant the app registers with the workspace — no polling needed.
  __block id launch_observer = nil;

  launch_observer = [[[NSWorkspace sharedWorkspace] notificationCenter]
      addObserverForName:NSWorkspaceDidLaunchApplicationNotification
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification *note) {
                NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
                if (![app.bundleIdentifier isEqualToString:launch_bid]) return;

                // Remove the launch observer — we have our process.
                [[[NSWorkspace sharedWorkspace] notificationCenter]
                    removeObserver:launch_observer];

                int pid = (int)app.processIdentifier;

                // Step 2: check isFinishedLaunching — may already be YES for
                // fast apps. If not, spin at low cost until it flips.
                if (app.isFinishedLaunching) {
                  dispatch_async(dispatch_get_main_queue(), ^{
                    if ([g_loading_bid isEqualToString:launch_bid]) {
                      platform_fill_window(pid);
                      platform_hide_loader();
                    }
                    cb(pid, ctx);
                  });
                  return;
                }

                // Not yet finished — observe until it is.
                // Poll isFinishedLaunching on a background queue at low cost.
                // This is the only remaining poll, and it's bounded by the app's
                // own startup — typically sub-second once the process exists.
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                  while (!app.isFinishedLaunching) {
                    usleep(100000);  // 100ms — checking a bool, near zero cost
                  }
                  dispatch_async(dispatch_get_main_queue(), ^{
                    if ([g_loading_bid isEqualToString:launch_bid]) {
                      platform_fill_window(pid);
                      platform_hide_loader();
                    }
                    cb(pid, ctx);
                  });
                });
              }];

  [[NSWorkspace sharedWorkspace]
      openApplicationAtURL:url
             configuration:cfg
         completionHandler:^(NSRunningApplication *app, NSError *err) {
           // If the launch outright failed, clean up and bail.
           if (!app) {
             [[[NSWorkspace sharedWorkspace] notificationCenter]
                 removeObserver:launch_observer];
             dispatch_async(dispatch_get_main_queue(), ^{
               if ([g_loading_bid isEqualToString:launch_bid]) platform_hide_loader();
               cb(-1, ctx);
             });
           }
         }];
}

CGRect platform_screen_rect(void) {
  NSRect r = [NSScreen mainScreen].visibleFrame;
  return CGRectMake(r.origin.x, r.origin.y, r.size.width, r.size.height);
}

static AXUIElementRef find_window(AXUIElementRef ax_app) {
  AXUIElementRef window = NULL;
  AXError err = AXUIElementCopyAttributeValue(ax_app, kAXFocusedWindowAttribute,
                                              (CFTypeRef *)&window);
  if (err == kAXErrorSuccess && window)
    return window;

  CFArrayRef windows = NULL;
  AXUIElementCopyAttributeValue(ax_app, kAXWindowsAttribute,
                                (CFTypeRef *)&windows);
  if (windows) {
    if (CFArrayGetCount(windows) > 0)
      window = (AXUIElementRef)CFRetain(CFArrayGetValueAtIndex(windows, 0));
    CFRelease(windows);
  }
  return window;
}

const char *platform_frontmost_app(void) {
  NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
  return app.bundleIdentifier.UTF8String;
}

const char *platform_app_name(const char *bundle_id) {
  NSString *bid = [NSString stringWithUTF8String:bundle_id];

  NSArray<NSRunningApplication *> *apps =
      [NSRunningApplication runningApplicationsWithBundleIdentifier:bid];
  if (apps.count > 0)
    return apps.firstObject.localizedName.UTF8String;

  NSURL *url =
      [[NSWorkspace sharedWorkspace] URLForApplicationWithBundleIdentifier:bid];
  if (url) {
    NSBundle *bundle = [NSBundle bundleWithURL:url];
    NSString *name = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"]
                         ?: [bundle objectForInfoDictionaryKey:@"CFBundleName"];
    if (name)
      return name.UTF8String;
  }

  return bundle_id;
}

// ---------------------------------------------------------------------------
// App list

static NSArray<NSURL *> *all_app_urls(void) {
  NSFileManager *fm = [NSFileManager defaultManager];
  NSArray<NSString *> *dirs = @[
    @"/Applications",
    @"/System/Applications",
    [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"],
  ];

  NSMutableArray<NSURL *> *result = [NSMutableArray array];
  for (NSString *dir in dirs) {
    NSArray<NSURL *> *urls = [fm
        contentsOfDirectoryAtURL:[NSURL fileURLWithPath:dir]
        includingPropertiesForKeys:@[NSURLLocalizedNameKey]
        options:NSDirectoryEnumerationSkipsHiddenFiles
        error:nil];
    if (urls) [result addObjectsFromArray:urls];
  }
  return result;
}

int platform_get_app_count(void) {
  // count unique bundle IDs
  NSArray<NSURL *> *urls = all_app_urls();
  NSMutableSet *seen = [NSMutableSet set];
  for (NSURL *url in urls) {
    NSBundle *bundle = [NSBundle bundleWithURL:url];
    if (bundle.bundleIdentifier) [seen addObject:bundle.bundleIdentifier];
  }
  return (int)seen.count;
}

int platform_get_all_apps(const char **names_out, const char **bundle_ids_out, int max_count) {
  NSArray<NSURL *> *urls = all_app_urls();
  NSMutableSet *seen = [NSMutableSet set];
  int count = 0;
  for (NSURL *url in urls) {
    if (count >= max_count) break;
    NSBundle *bundle = [NSBundle bundleWithURL:url];
    if (!bundle) continue;

    NSString *bundle_id = bundle.bundleIdentifier;
    if (!bundle_id || [seen containsObject:bundle_id]) continue;
    [seen addObject:bundle_id];

    NSString *name = [bundle objectForInfoDictionaryKey:@"CFBundleDisplayName"]
                  ?: [bundle objectForInfoDictionaryKey:@"CFBundleName"];
    if (!name) continue;

    names_out[count]      = name.UTF8String;
    bundle_ids_out[count] = bundle_id.UTF8String;
    count++;
  }
  return count;
}

// ---------------------------------------------------------------------------
// Overlay
// ---------------------------------------------------------------------------

// Item states — must match Odin enum order.
#define ITEM_STATE_NONE     0
#define ITEM_STATE_MOVING   1
#define ITEM_STATE_DELETING 2

// Overlay modes
#define HARP_MODE_LIST   0
#define HARP_MODE_SEARCH 1

static NSPanel  *g_overlay        = nil;
static NSArray  *g_overlay_keys   = nil;
static NSArray  *g_overlay_names  = nil;
static NSArray  *g_overlay_states = nil;
static int       g_active         = 0;
static int       g_mode           = HARP_MODE_LIST;
static NSString *g_search_query   = nil;
static NSArray  *g_search_results = nil;
static int       g_search_active  = 0;
static BOOL      g_cursor_visible = YES;
static NSTimer  *g_cursor_timer   = nil;

@interface HarpOverlayView : NSView
@end

@implementation HarpOverlayView

- (void)drawRect:(NSRect)dirtyRect {
  CGFloat w = self.bounds.size.width;
  CGFloat h = self.bounds.size.height;

  // Background
  [KG_BG setFill];
  NSRectFill(self.bounds);

  // Left + right borders
  [KG_HL setFill];
  NSRectFill(NSMakeRect(0, 0, 2, h));
  NSRectFill(NSMakeRect(w - 2, 0, 2, h));

  CGFloat row_h = 42;
  CGFloat pad_x = 20;
  CGFloat pad_y = 14;

  if (g_mode == HARP_MODE_SEARCH) {
    // Search bar — full width, flush to top
    CGFloat bar_h = 46;
    CGFloat bar_y = h - bar_h;
    [KG_BG setFill];
    NSRectFill(NSMakeRect(0, bar_y, w, bar_h));

    NSString *display = g_search_query.length > 0 ? g_search_query : @"";
    NSDictionary *query_attrs = @{
      NSFontAttributeName: [NSFont monospacedSystemFontOfSize:15 weight:NSFontWeightRegular],
      NSForegroundColorAttributeName: KG_FG,
    };
    [display drawAtPoint:NSMakePoint(pad_x, bar_y + 14) withAttributes:query_attrs];

    // Blinking cursor
    if (g_cursor_visible) {
      NSSize text_size = [display sizeWithAttributes:query_attrs];
      NSDictionary *cursor_attrs = @{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:15 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: KG_ACT,
      };
      [@"|" drawAtPoint:NSMakePoint(pad_x + text_size.width, bar_y + 14) withAttributes:cursor_attrs];
    }

    // Results
    NSDictionary *empty_attrs = @{
      NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightRegular],
      NSForegroundColorAttributeName: KG_DIM,
    };
    if (!g_search_results.count) {
      [@"No results" drawAtPoint:NSMakePoint(pad_x, bar_y - row_h + 8) withAttributes:empty_attrs];
      return;
    }
    NSUInteger count = g_search_results.count;
    for (NSUInteger i = 0; i < count; i++) {
      CGFloat y = bar_y - (i + 1) * row_h + 8;
      BOOL cursor = ((int)i == g_search_active);

      if (cursor) {
        [KG_HL setFill];
        NSRectFill(NSMakeRect(2, y - 6, w - 4, row_h - 4));
      }

      NSDictionary *name_attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:15 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: cursor ? KG_ACT : KG_FG,
      };
      [g_search_results[i] drawAtPoint:NSMakePoint(pad_x, y) withAttributes:name_attrs];
    }
    return;
  }

  // List mode
  if (!g_overlay_keys.count) {
    NSDictionary *title_attrs = @{
      NSFontAttributeName: [NSFont systemFontOfSize:15 weight:NSFontWeightBold],
      NSForegroundColorAttributeName: KG_FG,
    };
    NSDictionary *key_attrs = @{
      NSFontAttributeName: [NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightBold],
      NSForegroundColorAttributeName: KG_ACT,
    };
    NSDictionary *desc_attrs = @{
      NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightRegular],
      NSForegroundColorAttributeName: KG_DIM,
    };

    NSString *title = @"No active bindings";
    NSString *k1 = @"Cmd+,";
    NSString *d1 = @"search apps";
    NSString *k2 = @"Cmd+Y";
    NSString *d2 = @"add current app to bindings";

    CGFloat kw = MAX([k1 sizeWithAttributes:key_attrs].width, [k2 sizeWithAttributes:key_attrs].width);

    CGFloat ty = h / 2 + 52;
    [title drawAtPoint:NSMakePoint(pad_x, ty) withAttributes:title_attrs];

    CGFloat cy = ty - 40;
    [k2 drawAtPoint:NSMakePoint(pad_x, cy) withAttributes:key_attrs];
    [d2 drawAtPoint:NSMakePoint(pad_x + kw + 10, cy) withAttributes:desc_attrs];

    cy -= 28;
    [k1 drawAtPoint:NSMakePoint(pad_x, cy) withAttributes:key_attrs];
    [d1 drawAtPoint:NSMakePoint(pad_x + kw + 10, cy) withAttributes:desc_attrs];

    return;
  }
  NSUInteger count = g_overlay_keys.count;

  for (NSUInteger i = 0; i < count; i++) {
    CGFloat y = h - pad_y - (i + 1) * row_h + 8;
    BOOL cursor = ((int)i == g_active);
    int state = g_overlay_states ? [g_overlay_states[i] intValue] : ITEM_STATE_NONE;

    NSColor *item_color;
    switch (state) {
      case ITEM_STATE_MOVING:   item_color = KG_MOV; break;
      case ITEM_STATE_DELETING: item_color = KG_DEL; break;
      default:                  item_color = KG_FG;  break;
    }

    if (cursor) {
      [KG_HL setFill];
      NSRectFill(NSMakeRect(2, y - 6, w - 4, row_h - 4));
    }

    if (state == ITEM_STATE_DELETING) {
      [[NSColor colorWithRed:0.6 green:0.1 blue:0.1 alpha:1.0] setFill];
      NSRectFill(NSMakeRect(2, y - 6, w - 4, row_h - 4));

      NSDictionary *del_attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:15 weight:NSFontWeightRegular],
        NSForegroundColorAttributeName: NSColor.whiteColor,
      };
      [@"Press X again to confirm" drawAtPoint:NSMakePoint(pad_x + 60, y) withAttributes:del_attrs];

      NSDictionary *row_attrs_key = @{
        NSFontAttributeName: [NSFont monospacedSystemFontOfSize:15 weight:NSFontWeightBold],
        NSForegroundColorAttributeName: NSColor.whiteColor,
      };
      [g_overlay_keys[i] drawAtPoint:NSMakePoint(pad_x, y) withAttributes:row_attrs_key];
      continue;
    }

    BOOL is_empty = [g_overlay_names[i] isEqualToString:@"no binding"];
    NSDictionary *row_attrs_key = @{
      NSFontAttributeName: [NSFont monospacedSystemFontOfSize:15 weight:NSFontWeightBold],
      NSForegroundColorAttributeName: is_empty ? KG_DIM : item_color,
    };
    NSDictionary *row_attrs_name = @{
      NSFontAttributeName: [NSFont systemFontOfSize:15 weight:NSFontWeightRegular],
      NSForegroundColorAttributeName: is_empty ? KG_DIM : item_color,
    };

    [g_overlay_keys[i]  drawAtPoint:NSMakePoint(pad_x,      y) withAttributes:row_attrs_key];
    [g_overlay_names[i] drawAtPoint:NSMakePoint(pad_x + 60, y) withAttributes:row_attrs_name];
  }

  // Footer
  NSDictionary *footer_key = @{
    NSFontAttributeName: [NSFont monospacedSystemFontOfSize:13 weight:NSFontWeightBold],
    NSForegroundColorAttributeName: KG_FG,
  };
  NSDictionary *footer_label = @{
    NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightRegular],
    NSForegroundColorAttributeName: KG_DIM,
  };

  CGFloat fy = 8;
  CGFloat fx = pad_x;

  [@"x" drawAtPoint:NSMakePoint(fx, fy) withAttributes:footer_key];
  fx += [@"x" sizeWithAttributes:footer_key].width + 4;
  [@"delete" drawAtPoint:NSMakePoint(fx, fy) withAttributes:footer_label];
  fx += [@"delete" sizeWithAttributes:footer_label].width + 16;

  [@"space" drawAtPoint:NSMakePoint(fx, fy) withAttributes:footer_key];
  fx += [@"space" sizeWithAttributes:footer_key].width + 4;
  [@"swap" drawAtPoint:NSMakePoint(fx, fy) withAttributes:footer_label];
}

- (BOOL)acceptsFirstResponder { return YES; }

- (void)keyDown:(NSEvent *)event {
  if (event.keyCode == 53) { // Escape
    [g_overlay orderOut:nil];
  }
}

@end

static const CGFloat OVERLAY_W = 480;
static const CGFloat OVERLAY_H = 320;

static NSRect overlay_centered_frame(void) {
  NSPoint mouse = [NSEvent mouseLocation];
  NSScreen *screen = nil;
  for (NSScreen *s in [NSScreen screens]) {
    if (NSMouseInRect(mouse, s.frame, NO)) {
      screen = s;
      break;
    }
  }
  if (!screen) screen = [NSScreen mainScreen];
  NSRect r = screen.visibleFrame;
  return NSMakeRect(
    NSMidX(r) - OVERLAY_W / 2,
    NSMidY(r) - OVERLAY_H / 2,
    OVERLAY_W, OVERLAY_H
  );
}

static void ensure_overlay(void) {
  if (g_overlay) return;
  NSRect frame = overlay_centered_frame();
  g_overlay = [[NSPanel alloc]
      initWithContentRect:frame
                styleMask:NSWindowStyleMaskNonactivatingPanel | NSWindowStyleMaskBorderless
                  backing:NSBackingStoreBuffered
                    defer:NO];
  g_overlay.level             = NSFloatingWindowLevel;
  g_overlay.backgroundColor   = KG_BG;
  g_overlay.opaque             = YES;
  g_overlay.hasShadow          = NO;
  g_overlay.releasedWhenClosed = NO;

  HarpOverlayView *view = [[HarpOverlayView alloc] initWithFrame:NSMakeRect(0, 0, OVERLAY_W, OVERLAY_H)];
  g_overlay.contentView = view;
}

void platform_show_overlay(const char **keys, const char **names, const int *states, int count, int active) {
  // Copy before dispatch — caller's stack may be gone by the time block runs.
  NSMutableArray *ks = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray *ns = [NSMutableArray arrayWithCapacity:count];
  NSMutableArray *ss = [NSMutableArray arrayWithCapacity:count];
  for (int i = 0; i < count; i++) {
    [ks addObject:[NSString stringWithUTF8String:keys[i]]];
    [ns addObject:[NSString stringWithUTF8String:names[i]]];
    [ss addObject:@(states[i])];
  }

  dispatch_async(dispatch_get_main_queue(), ^{
    g_overlay_keys   = ks;
    g_overlay_names  = ns;
    g_overlay_states = ss;
    g_active         = active;

    ensure_overlay();
    [g_overlay setFrame:overlay_centered_frame() display:NO];
    [g_overlay.contentView setNeedsDisplay:YES];
    [g_overlay orderFrontRegardless];
    [g_overlay makeFirstResponder:g_overlay.contentView];
  });
}

void platform_show_search(const char *query, const char **results, int count, int active) {
  NSString *q = [NSString stringWithUTF8String:query];
  NSMutableArray *rs = [NSMutableArray arrayWithCapacity:count];
  for (int i = 0; i < count; i++)
    [rs addObject:[NSString stringWithUTF8String:results[i]]];

  dispatch_async(dispatch_get_main_queue(), ^{
    g_search_query   = q;
    g_search_results = rs;
    g_search_active  = active;
    g_mode           = HARP_MODE_SEARCH;
    g_cursor_visible = YES;

    ensure_overlay();
    [g_overlay setFrame:overlay_centered_frame() display:NO];

    if (!g_cursor_timer) {
      g_cursor_timer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                       repeats:YES
                                                         block:^(NSTimer *t) {
        g_cursor_visible = !g_cursor_visible;
        [g_overlay.contentView setNeedsDisplay:YES];
      }];
    }

    [g_overlay.contentView setNeedsDisplay:YES];
    [g_overlay orderFrontRegardless];
    [g_overlay makeFirstResponder:g_overlay.contentView];
  });
}

void platform_hide_search(void) {
  dispatch_async(dispatch_get_main_queue(), ^{
    [g_cursor_timer invalidate];
    g_cursor_timer   = nil;
    g_cursor_visible = YES;
    g_mode           = HARP_MODE_LIST;
    g_search_query   = nil;
    g_search_results = nil;
    g_search_active  = 0;
    [g_overlay orderOut:nil];
  });
}

void platform_hide_overlay(void) {
  dispatch_async(dispatch_get_main_queue(), ^{
    g_mode = HARP_MODE_LIST;
    [g_overlay orderOut:nil];
  });
}

// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// Screen helpers

// Returns the screen best matching the given window frame (max intersection).
// Falls back to mainScreen if no intersection found.
static CGRect to_ax_rect(NSRect r) {
  CGFloat primary_h = NSScreen.screens.firstObject.frame.size.height;
  return CGRectMake(r.origin.x, primary_h - r.origin.y - r.size.height, r.size.width, r.size.height);
}

static NSScreen *screen_for_window(AXUIElementRef window) {
  CGRect win_frame = CGRectZero;
  AXValueRef frame_val = NULL;
  AXUIElementCopyAttributeValue(window, CFSTR("AXFrame"), (CFTypeRef *)&frame_val);
  if (frame_val) {
    AXValueGetValue(frame_val, kAXValueCGRectType, &win_frame);
    CFRelease(frame_val);
  }

  NSScreen *target = nil;
  CGFloat best_area = -1;
  for (NSScreen *s in [NSScreen screens]) {
    CGRect intersection = CGRectIntersection(to_ax_rect(s.frame), win_frame);
    CGFloat area = intersection.size.width * intersection.size.height;
    if (area > best_area) {
      best_area = area;
      target = s;
    }
  }
  return target ?: [NSScreen mainScreen];
}

// Snap position + size of window to its current screen's visibleFrame.
// No focus, no raise — geometry only.
static void snap_window_geometry(AXUIElementRef window) {
  CGRect r = to_ax_rect(screen_for_window(window).frame);
  CGPoint origin = CGPointMake(r.origin.x, r.origin.y);
  CGSize  size   = CGSizeMake(r.size.width, r.size.height);

  AXValueRef pos_val  = AXValueCreate(kAXValueCGPointType, &origin);
  AXValueRef size_val = AXValueCreate(kAXValueCGSizeType,  &size);

  int cid = sl_freeze();
  AXUIElementSetAttributeValue(window, kAXPositionAttribute, pos_val);
  AXUIElementSetAttributeValue(window, kAXSizeAttribute,     size_val);
  sl_thaw(cid);

  CFRelease(pos_val);
  CFRelease(size_val);
}

// ---------------------------------------------------------------------------
// Screen-change notification

typedef void (*screen_change_cb)(void *ctx);
static screen_change_cb g_screen_cb  = NULL;
static void             *g_screen_ctx = NULL;

static uint64_t g_screen_gen = 0;

static void on_display_reconfig(CGDirectDisplayID display, CGDisplayChangeSummaryFlags flags, void *info) {
  (void)display;
  (void)info;
  if (flags & kCGDisplayBeginConfigurationFlag) return;
  uint64_t gen = ++g_screen_gen;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
    if (gen != g_screen_gen) return;
    if (g_screen_cb) g_screen_cb(g_screen_ctx);
  });
}

void platform_register_screen_change_handler(screen_change_cb cb, void *ctx) {
  g_screen_cb  = cb;
  g_screen_ctx = ctx;
  [NSApplication sharedApplication];
  CGDisplayRegisterReconfigurationCallback(on_display_reconfig, NULL);
}

void platform_snap_window(int pid) {
  AXUIElementRef ax_app = AXUIElementCreateApplication((pid_t)pid);
  AXUIElementRef window = find_window(ax_app);
  if (window) {
    snap_window_geometry(window);
    CFRelease(window);
  }
  CFRelease(ax_app);
}

// ---------------------------------------------------------------------------

static BOOL is_native_fullscreen(AXUIElementRef window) {
  CFBooleanRef fs = NULL;
  if (AXUIElementCopyAttributeValue(window, CFSTR("AXFullScreen"), (CFTypeRef *)&fs) != kAXErrorSuccess || !fs)
    return NO;
  BOOL on = CFBooleanGetValue(fs);
  CFRelease(fs);
  return on;
}

static void exit_native_fullscreen(AXUIElementRef window) {
  if (!is_native_fullscreen(window)) return;
  AXUIElementSetAttributeValue(window, CFSTR("AXFullScreen"), kCFBooleanFalse);
  for (int i = 0; i < 30 && is_native_fullscreen(window); i++) usleep(50000);
  usleep(150000);
}

static void fill_window_on_main(int pid, AXUIElementRef window) {
  // Must be called on main queue.
  // Hide loader atomically with the window snap.
  if (g_loader) [g_loader orderOut:nil];

  NSPoint mouse = [NSEvent mouseLocation];
  NSScreen *target_screen = nil;
  for (NSScreen *s in [NSScreen screens]) {
    if (NSMouseInRect(mouse, s.frame, NO)) { target_screen = s; break; }
  }
  if (!target_screen) target_screen = [NSScreen mainScreen];

  CGRect r = to_ax_rect(target_screen.frame);
  CGPoint origin = CGPointMake(r.origin.x, r.origin.y);
  CGSize size = CGSizeMake(r.size.width, r.size.height);

  ProcessSerialNumber psn = {0, 0};
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  OSStatus psn_err = GetProcessForPID((pid_t)pid, &psn);
#pragma clang diagnostic pop

  AXValueRef pos_val  = AXValueCreate(kAXValueCGPointType, &origin);
  AXValueRef size_val = AXValueCreate(kAXValueCGSizeType, &size);

  int cid = sl_freeze();

  AXUIElementSetAttributeValue(window, kAXPositionAttribute, pos_val);
  AXUIElementSetAttributeValue(window, kAXSizeAttribute, size_val);

  if (psn_err == 0 && sl.set_front && sl.post_record) {
    sl.set_front(&psn, 0, kCPSUserGenerated);
    uint8_t bytes[0xf8] = {0};
    bytes[0x04] = 0xf8;
    bytes[0x3a] = 0x10;
    memset(bytes + 0x20, 0xff, 0x10);
    bytes[0x08] = 0x01;
    sl.post_record(&psn, bytes);
    bytes[0x08] = 0x02;
    sl.post_record(&psn, bytes);
  } else {
    [[NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid]
        activateWithOptions:NSApplicationActivateAllWindows];
  }

  AXUIElementPerformAction(window, kAXRaiseAction);

  sl_thaw(cid);

  CFRelease(pos_val);
  CFRelease(size_val);
  CFRelease(window);
}

void platform_fill_window(int pid) {
  // Do all slow work (find window, reopen if red-buttoned) on a background
  // queue so main is never blocked. Only the AX set + SkyLight calls land
  // on main, and they're microseconds.
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    AXUIElementRef ax_app = AXUIElementCreateApplication((pid_t)pid);
    AXUIElementRef window = find_window(ax_app);
    CFRelease(ax_app);

    // App is running but has no windows (red-buttoned). Tell it to reopen.
    if (!window) {
      NSRunningApplication *app =
          [NSRunningApplication runningApplicationWithProcessIdentifier:(pid_t)pid];
      if (app) {
        dispatch_async(dispatch_get_main_queue(), ^{
          NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
          cfg.activates = YES;
          [[NSWorkspace sharedWorkspace]
              openApplicationAtURL:app.bundleURL
                     configuration:cfg
                 completionHandler:nil];
        });
      }
      // Poll for window off main — does not block anything.
      ax_app = AXUIElementCreateApplication((pid_t)pid);
      for (int i = 0; i < 20 && !window; i++) {
        usleep(100000);
        window = find_window(ax_app);
      }
      CFRelease(ax_app);
    }

    if (!window) return;

    exit_native_fullscreen(window);

    dispatch_async(dispatch_get_main_queue(), ^{
      fill_window_on_main(pid, window);  // releases window
    });
  });
}
