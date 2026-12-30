/* pin_shim.m — AppKit pin-to-top windows.
 *
 * Window recipe (PixPin-style):
 *   NSPanel, borderless + non-activating, so pinning never steals focus
 *   from the app the user is screenshotting.
 *   level = NSFloatingWindowLevel: above normal windows, below system
 *   alerts/menus — a pin must not cover permission dialogs.
 *   collectionBehavior = canJoinAllSpaces | fullScreenAuxiliary:
 *   visible on every Space and over full-screen apps.
 *   hidesOnDeactivate = NO, releasedWhenClosed = NO (registry owns life).
 *   hasShadow = YES, opaque = NO, background clear; the view draws the
 *   image with a 1pt border + rounded corners so white screenshots stay
 *   distinguishable from white pages underneath.
 *
 * Interactions (also in README):
 *   drag anywhere            move
 *   scroll wheel             zoom around centre (x1.10 / notch)
 *   Option + scroll          opacity -/+ 5% per notch (floor 20%)
 *   drag bottom-right corner resize, aspect locked, top-left anchored
 *   double-click             copy image back to clipboard (PNG)
 *   hover                    ✕ button appears top-left; click closes
 *   Esc                      exit topmost state (central bs_esc;
 *                            pin is last priority, key or not)
 *   Cmd+W (when key)         close this pin
 *   +/- keys (when key)      zoom;  [ ] keys opacity
 */
#import <AppKit/AppKit.h>
#include "bs_i18n.h"
#include "pin_logic.h"
#include "pin_shim.h"
#include "bs_esc.h"
#include "bs_capture.h" /* bs_mem_relief */

@class BSPinWindow;

@interface BSPinView : NSView
@property (nonatomic, assign) int pinId;
@property (nonatomic, strong) NSImage *image;
@property (nonatomic, assign) BOOL hovering;
@end

@interface BSPinWindow : NSPanel
@property (nonatomic, assign) int pinId;
@end

static BSPinRegistry gRegistry;
static NSMutableDictionary<NSNumber *, BSPinWindow *> *gWindows;
static NSMutableArray<NSNumber *> *gOrder; /* 创建序，Esc 关最上层兜底 */
static BSPinClosedCallback gClosedCb;
static void *gClosedCtx;
static BOOL gInit = NO;

static void bs_pin_ensure_init(void) {
    if (gInit) return;
    bs_pin_registry_init(&gRegistry);
    gWindows = [NSMutableDictionary dictionary];
    gOrder = [NSMutableArray array];
    gInit = YES;
}

static void bs_pin_apply_state(int id) {
    BSPinState *s = bs_pin_registry_get(&gRegistry, id);
    BSPinWindow *w = gWindows[@(id)];
    if (!s || !w) return;
    [w setFrame:NSMakeRect(s->x, s->y, s->w, s->h) display:YES];
    w.alphaValue = s->alpha;
}

@implementation BSPinView

- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)mouseDownCanMoveWindow { return NO; } /* we drag manually (corner resize) */

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    for (NSTrackingArea *ta in [self.trackingAreas copy])
        [self removeTrackingArea:ta];
    [self addTrackingArea:[[NSTrackingArea alloc]
        initWithRect:self.bounds
             options:NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
               owner:self userInfo:nil]];
}
- (void)mouseEntered:(NSEvent *)event { self.hovering = YES;  [self setNeedsDisplay:YES]; }
- (void)mouseExited:(NSEvent *)event  { self.hovering = NO;   [self setNeedsDisplay:YES]; }

- (NSRect)closeButtonRect {
    return NSMakeRect(6, self.bounds.size.height - 26, 20, 20);
}
- (BOOL)inResizeCorner:(NSPoint)p {
    return p.x > self.bounds.size.width - 18 && p.y < 18;
}

- (void)drawRect:(NSRect)dirty {
    NSRect b = self.bounds;
    NSBezierPath *clip = [NSBezierPath bezierPathWithRoundedRect:b xRadius:6 yRadius:6];
    [NSGraphicsContext saveGraphicsState];
    [clip addClip];
    [[NSColor whiteColor] setFill];
    NSRectFill(b);
    [self.image drawInRect:b
                  fromRect:NSZeroRect
                 operation:NSCompositingOperationCopy
                  fraction:1.0];
    [NSGraphicsContext restoreGraphicsState];
    [[NSColor colorWithWhite:0.45 alpha:1.0] setStroke]; /* 实色边框 */
    clip.lineWidth = 1.0;
    [clip stroke];
    if (self.hovering) {
        NSRect r = [self closeButtonRect];
        [[NSColor colorWithWhite:0.11 alpha:1.0] setFill]; /* 实色关闭钮 */
        NSBezierPath *closePath = [NSBezierPath bezierPathWithOvalInRect:r];
        [closePath fill];
        [[NSColor whiteColor] setStroke];
        closePath.lineWidth = 1.0;
        [closePath stroke];
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:12 weight:NSFontWeightBold],
            NSForegroundColorAttributeName: [NSColor whiteColor]};
        NSAttributedString *x = [[NSAttributedString alloc] initWithString:@"✕" attributes:attrs];
        NSSize sz = x.size;
        [x drawAtPoint:NSMakePoint(NSMidX(r) - sz.width / 2, NSMidY(r) - sz.height / 2)];
    }
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (self.hovering && NSPointInRect(p, [self closeButtonRect])) {
        bs_pin_close(self.pinId);
        return;
    }
    if (event.clickCount == 2) {
        bs_pin_copy_to_clipboard(self.pinId);
        return;
    }
    BSPinState *s = bs_pin_registry_get(&gRegistry, self.pinId);
    if (!s) return;
    BOOL resizing = [self inResizeCorner:p];
    NSPoint startMouse = [NSEvent mouseLocation];
    double startX = s->x, startY = s->y;
    /* manual tracking loop: keeps drag smooth without activating app */
    while (YES) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskLeftMouseDragged |
                                                  NSEventMaskLeftMouseUp
                                        untilDate:[NSDate distantFuture]
                                           inMode:NSEventTrackingRunLoopMode
                                          dequeue:YES];
        if (e.type == NSEventTypeLeftMouseUp) break;
        NSPoint now = [NSEvent mouseLocation];
        BSPinState *st = bs_pin_registry_get(&gRegistry, self.pinId);
        if (!st) break;
        if (resizing) {
            bs_pin_resize_corner(st, now.x, now.y);
        } else {
            st->x = startX + (now.x - startMouse.x);
            st->y = startY + (now.y - startMouse.y);
        }
        bs_pin_apply_state(self.pinId);
    }
}

- (void)scrollWheel:(NSEvent *)event {
    BSPinState *s = bs_pin_registry_get(&gRegistry, self.pinId);
    if (!s) return;
    double dy = event.scrollingDeltaY;
    if (dy == 0) return;
    if (event.modifierFlags & NSEventModifierFlagOption) {
        bs_pin_step_alpha(s, dy > 0 ? 1 : -1);
    } else {
        /* trackpads send many small deltas: scale continuously;
         * wheel notches (|dy|>=1 line) step by BS_PIN_ZOOM_STEP */
        double factor = event.hasPreciseScrollingDeltas
            ? pow(BS_PIN_ZOOM_STEP, dy / 10.0)
            : pow(BS_PIN_ZOOM_STEP, dy > 0 ? 1 : -1);
        bs_pin_zoom(s, factor);
    }
    bs_pin_apply_state(self.pinId);
}

- (void)keyDown:(NSEvent *)event {
    BSPinState *s = bs_pin_registry_get(&gRegistry, self.pinId);
    if (!s) return;
    NSString *chars = event.charactersIgnoringModifiers;
    unichar c = chars.length ? [chars characterAtIndex:0] : 0;
    if (c == 27) {
        /* Esc 汇中央出口：按优先级只退最上层一个状态（贴图最末，
           面板等开着时先退它们），本地+轮询闩锁防双关。 */
        bs_esc_exit_topmost("key");
    } else if ((event.modifierFlags & NSEventModifierFlagCommand) && c == 'w') {
        bs_pin_close(self.pinId);
    } else if (c == '+' || c == '=') {
        bs_pin_zoom(s, BS_PIN_ZOOM_STEP); bs_pin_apply_state(self.pinId);
    } else if (c == '-') {
        bs_pin_zoom(s, 1.0 / BS_PIN_ZOOM_STEP); bs_pin_apply_state(self.pinId);
    } else if (c == '[') {
        bs_pin_step_alpha(s, -1); bs_pin_apply_state(self.pinId);
    } else if (c == ']') {
        bs_pin_step_alpha(s, 1); bs_pin_apply_state(self.pinId);
    } else if ((event.modifierFlags & NSEventModifierFlagCommand) && c == 'c') {
        bs_pin_copy_to_clipboard(self.pinId);
    } else {
        [super keyDown:event];
    }
}
@end

@implementation BSPinWindow
- (BOOL)canBecomeKeyWindow { return YES; }  /* for Esc/Cmd+W; non-activating */
- (BOOL)canBecomeMainWindow { return NO; }
@end

static int bs_pin_create_nsimage(NSImage *image, double x, double y, double scale) {
    bs_pin_ensure_init();
    if (!image) return 0;
    /* pixel size from the largest representation, not point size */
    NSSize px = NSZeroSize;
    for (NSImageRep *rep in image.representations) {
        if (rep.pixelsWide > px.width) px = NSMakeSize(rep.pixelsWide, rep.pixelsHigh);
    }
    if (px.width <= 0) px = image.size;
    if (px.width <= 0 || px.height <= 0) return 0;

    NSScreen *screen = [NSScreen mainScreen];
    NSRect vis = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
    double maxW = vis.size.width * 0.9, maxH = vis.size.height * 0.9;

    int id = bs_pin_registry_add(&gRegistry, px.width, px.height,
                                 scale > 0 ? scale : 1.0, maxW, maxH, 0, 0);
    if (!id) return 0;
    BSPinState *s = bs_pin_registry_get(&gRegistry, id);
    if (x < 0) { /* centre on main screen */
        s->x = NSMidX(vis) - s->w / 2;
        s->y = NSMidY(vis) - s->h / 2;
    } else {
        s->x = x; s->y = y;
    }
    /* cascade offset so stacked pins don't perfectly overlap */
    double off = (gRegistry.count - 1) * 24.0;
    if (off > 0 && x < 0) { s->x += off; s->y -= off; }

    BSPinWindow *win = [[BSPinWindow alloc]
        initWithContentRect:NSMakeRect(s->x, s->y, s->w, s->h)
                  styleMask:NSWindowStyleMaskBorderless |
                            NSWindowStyleMaskNonactivatingPanel
                    backing:NSBackingStoreBuffered
                      defer:NO];
    win.pinId = id;
    win.title = bs_lang_is_zh() ? @"BloodSnap 贴图" : @"BloodSnap Pin";
    win.level = NSFloatingWindowLevel;
    win.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                             NSWindowCollectionBehaviorFullScreenAuxiliary;
    win.hidesOnDeactivate = NO;
    win.releasedWhenClosed = NO;
    win.opaque = NO;
    win.backgroundColor = [NSColor clearColor];
    win.hasShadow = YES;
    win.movable = NO; /* view handles dragging */
    win.alphaValue = s->alpha;

    BSPinView *view = [[BSPinView alloc] initWithFrame:NSMakeRect(0, 0, s->w, s->h)];
    view.pinId = id;
    view.image = image;
    view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    win.contentView = view;
    gWindows[@(id)] = win;
    [gOrder addObject:@(id)];
    [win orderFrontRegardless]; /* show without activating our app */
    bs_esc_state_changed(); /* 有贴图状态：启动 Esc 轮询 */
    return id;
}

int bs_pin_create_image(const unsigned char *data, size_t len,
                        double x, double y, double scale) {
    if (!data || len == 0) return 0;
    NSData *d = [NSData dataWithBytes:data length:len];
    NSImage *image = [[NSImage alloc] initWithData:d];
    return bs_pin_create_nsimage(image, x, y, scale);
}

int bs_pin_create_from_clipboard(double x, double y, double scale) {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    NSImage *image = [[NSImage alloc] initWithPasteboard:pb];
    return bs_pin_create_nsimage(image, x, y, scale);
}

bool bs_pin_copy_to_clipboard(int id) {
    bs_pin_ensure_init();
    BSPinWindow *w = gWindows[@(id)];
    if (!w) return false;
    BSPinView *view = (BSPinView *)w.contentView;
    NSImage *image = view.image;
    if (!image) return false;
    NSData *tiff = [image TIFFRepresentation];
    NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:tiff];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    if (!png) return false;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    return [pb setData:png forType:NSPasteboardTypePNG];
}

bool bs_pin_close(int id) {
    bs_pin_ensure_init();
    BSPinWindow *w = gWindows[@(id)];
    if (!bs_pin_registry_close(&gRegistry, id)) return false;
    [w orderOut:nil];
    w.contentView = nil; /* 释放贴图图像/backing（内存优化） */
    [w close];
    [gWindows removeObjectForKey:@(id)];
    bs_mem_relief("pin-closed");
    [gOrder removeObject:@(id)];
    if (gClosedCb) gClosedCb(id, gClosedCtx);
    bs_esc_state_changed(); /* 无状态则停 Esc 轮询 */
    return true;
}

int bs_pin_close_topmost(void) {
    bs_pin_ensure_init();
    if (gWindows.count == 0) return 0;
    /* key 的贴图优先（用户刚点过的那张） */
    for (NSNumber *k in gOrder) {
        BSPinWindow *w = gWindows[k];
        if (w && w.isVisible && w.isKeyWindow) {
            int id = k.intValue;
            return bs_pin_close(id) ? id : 0;
        }
    }
    /* 其次窗口序最前（orderedWindows 前到后） */
    for (NSWindow *w in [NSApp orderedWindows]) {
        if (![w isKindOfClass:[BSPinWindow class]] || !w.isVisible)
            continue;
        int id = ((BSPinWindow *)w).pinId;
        if (gWindows[@(id)]) return bs_pin_close(id) ? id : 0;
    }
    /* 兜底：最近创建的一张（被长截图清场隐藏时 orderedWindows 无） */
    for (NSNumber *k in gOrder.reverseObjectEnumerator) {
        if (gWindows[k]) {
            int id = k.intValue;
            return bs_pin_close(id) ? id : 0;
        }
    }
    return 0;
}

int bs_pin_close_all(void) {
    bs_pin_ensure_init();
    NSArray<NSNumber *> *ids = [gWindows.allKeys copy];
    int n = 0;
    for (NSNumber *k in ids) if (bs_pin_close(k.intValue)) n++;
    return n;
}

int bs_pin_count(void) {
    bs_pin_ensure_init();
    return gRegistry.count;
}

bool bs_pin_set_alpha(int id, double alpha) {
    bs_pin_ensure_init();
    BSPinState *s = bs_pin_registry_get(&gRegistry, id);
    if (!s) return false;
    bs_pin_state_set_alpha(s, alpha);
    bs_pin_apply_state(id);
    return true;
}

bool bs_pin_set_scale(int id, double scale) {
    bs_pin_ensure_init();
    BSPinState *s = bs_pin_registry_get(&gRegistry, id);
    if (!s) return false;
    bs_pin_state_set_scale(s, scale);
    bs_pin_apply_state(id);
    return true;
}

void bs_pin_set_closed_callback(BSPinClosedCallback cb, void *ctx) {
    gClosedCb = cb;
    gClosedCtx = ctx;
}

bool bs_pin_debug_render_png(const char *path) {
    if (!path) return false;
    /* synthetic "screenshot": gradient + text lines + red box */
    NSSize sz = NSMakeSize(480, 320);
    NSImage *img = [[NSImage alloc] initWithSize:sz];
    [img lockFocus];
    [[NSColor colorWithCalibratedRed:0.93 green:0.95 blue:0.98 alpha:1] setFill];
    NSRectFill(NSMakeRect(0, 0, sz.width, sz.height));
    [[NSColor colorWithCalibratedRed:0.15 green:0.35 blue:0.75 alpha:1] setFill];
    NSRectFill(NSMakeRect(0, sz.height - 44, sz.width, 44));
    NSDictionary *title = @{NSFontAttributeName: [NSFont boldSystemFontOfSize:16],
                            NSForegroundColorAttributeName: [NSColor whiteColor]};
    [@"Pinned screenshot 480x320" drawAtPoint:NSMakePoint(16, sz.height - 32)
                              withAttributes:title];
    NSDictionary *body = @{NSFontAttributeName: [NSFont systemFontOfSize:13],
                           NSForegroundColorAttributeName: [NSColor darkGrayColor]};
    for (int i = 0; i < 6; i++) {
        NSString *line = [NSString stringWithFormat:@"line %d — drag / scroll zoom / Option+scroll opacity", i + 1];
        [line drawAtPoint:NSMakePoint(16, sz.height - 80 - i * 26) withAttributes:body];
    }
    [[NSColor redColor] setStroke];
    NSBezierPath *box = [NSBezierPath bezierPathWithRect:NSMakeRect(300, 40, 140, 90)];
    box.lineWidth = 3;
    [box stroke];
    [img unlockFocus];

    BSPinView *view = [[BSPinView alloc] initWithFrame:NSMakeRect(0, 0, sz.width, sz.height)];
    view.image = img;
    view.hovering = YES;
    NSBitmapImageRep *rep = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    if (!png) return false;
    return [png writeToFile:[NSString stringWithUTF8String:path] atomically:YES];
}
