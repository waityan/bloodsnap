// See ScrollCaptureShim.h. Compile:
//   clang -fobjc-arc -c ScrollCaptureShim.m
// Link: -framework ScreenCaptureKit -framework CoreGraphics
//       -framework AppKit -framework ApplicationServices

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <dispatch/dispatch.h>

#include "ScrollCaptureShim.h"
#import "bs_transient.h"
#include <math.h>
#include <unistd.h>

struct SCSContext {
    CGRect rect; // global display points
    // Cached capture filter (CFRetain'ed SCContentFilter) + the
    // transient-window snapshot it was built from. Rebuilt only when
    // the snapshot changes: follow polling grabs a frame every ~33ms
    // and enumerating shareable content per frame would be wasteful.
    // The filter excludes only transient windows (region overlay,
    // toast, follow border/toolbar); ordinary own windows (panel,
    // settings, annotate, pins) stay in frame like still captures.
    void *filter;
    void *filter_snapshot; // CFRetain'ed NSDictionary
    CGRect display_frame;  // global frame of the filter's display
    double scale;
};

int scs_permission_status(void) {
    int status = 0;
    if (CGPreflightScreenCaptureAccess()) {
        status |= SCS_PERM_SCREEN_RECORDING;
    }
    if (AXIsProcessTrusted()) {
        status |= SCS_PERM_ACCESSIBILITY;
    }
    return status;
}

int scs_prompt_permissions(void) {
    // USER ACTION ONLY: these raise TCC prompts / open Settings.
    CGRequestScreenCaptureAccess();
    NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    return scs_permission_status();
}

SCSContext *scs_create(double x, double y, double width, double height) {
    if (width <= 0 || height <= 0) {
        return NULL;
    }
    SCSContext *ctx = calloc(1, sizeof(SCSContext));
    if (ctx) {
        ctx->rect = CGRectMake(x, y, width, height);
    }
    return ctx;
}

void scs_destroy(SCSContext *ctx) {
    if (!ctx) return;
    if (ctx->filter) CFRelease(ctx->filter);
    if (ctx->filter_snapshot) CFRelease(ctx->filter_snapshot);
    free(ctx);
}

double scs_backing_scale(SCSContext *ctx) {
    if (!ctx) {
        return 1.0;
    }
    CGPoint center = CGPointMake(CGRectGetMidX(ctx->rect), CGRectGetMidY(ctx->rect));
    for (NSScreen *screen in [NSScreen screens]) {
        // NSScreen frame origin is bottom-left; convert center Y.
        CGFloat mainHeight = NSMaxY([[NSScreen screens] firstObject].frame);
        NSPoint p = NSMakePoint(center.x, mainHeight - center.y);
        if (NSPointInRect(p, screen.frame)) {
            return screen.backingScaleFactor;
        }
    }
    return [NSScreen mainScreen].backingScaleFactor;
}

int scs_capture(SCSContext *ctx, uint8_t *out_rgba, uint32_t cap,
                uint32_t *out_w, uint32_t *out_h) {
    if (!ctx || !out_w || !out_h) {
        return SCS_ERR_ARGUMENT;
    }
    if (!CGPreflightScreenCaptureAccess()) {
        return SCS_ERR_NO_PERMISSION;
    }
    // Filtered capture (was captureImageInRect with no filter):
    // exclude only transient windows so the follow border/toolbar
    // (and overlay/toast) never enter a frame even when clamped over
    // the rect, while ordinary own windows inside the rect are kept,
    // matching still captures. Filter cached per context, rebuilt
    // when the transient registry snapshot changes.
    NSDictionary<NSNumber *, NSString *> *snapshot =
        bs_transient_snapshot();
    NSDictionary *cachedSnapshot =
        (__bridge NSDictionary *)ctx->filter_snapshot;
    if (!ctx->filter || ![snapshot isEqualToDictionary:cachedSnapshot]) {
        __block SCContentFilter *filter = nil;
        __block CGRect displayFrame = CGRectZero;
        __block NSError *contentError = nil;
        dispatch_semaphore_t contentSem = dispatch_semaphore_create(0);
        CGPoint center = CGPointMake(CGRectGetMidX(ctx->rect),
                                     CGRectGetMidY(ctx->rect));
        [SCShareableContent getShareableContentWithCompletionHandler:
            ^(SCShareableContent *content, NSError *err) {
                if (content && !err) {
                    SCDisplay *display = nil;
                    for (SCDisplay *d in content.displays) {
                        if (CGRectContainsPoint(d.frame, center)) {
                            display = d;
                            break;
                        }
                    }
                    if (!display) display = content.displays.firstObject;
                    if (display) {
                        displayFrame = display.frame;
                        filter = bs_capture_filter(content, display,
                                                   snapshot, @"scroll",
                                                   NO);
                    }
                }
                contentError = err;
                dispatch_semaphore_signal(contentSem);
            }];
        if (dispatch_semaphore_wait(
                contentSem,
                dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) {
            return SCS_ERR_TIMEOUT;
        }
        if (!filter || contentError) {
            return SCS_ERR_CAPTURE_FAILED;
        }
        if (ctx->filter) CFRelease(ctx->filter);
        if (ctx->filter_snapshot) CFRelease(ctx->filter_snapshot);
        ctx->filter = (__bridge_retained void *)filter;
        ctx->filter_snapshot = (__bridge_retained void *)snapshot;
        ctx->display_frame = displayFrame;
        ctx->scale = scs_backing_scale(ctx);
    }
    SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
    // sourceRect is display-local points; ctx->rect is global.
    config.sourceRect = CGRectMake(
        ctx->rect.origin.x - ctx->display_frame.origin.x,
        ctx->rect.origin.y - ctx->display_frame.origin.y,
        ctx->rect.size.width, ctx->rect.size.height);
    config.width = (size_t)lround(ctx->rect.size.width * ctx->scale);
    config.height = (size_t)lround(ctx->rect.size.height * ctx->scale);
    config.showsCursor = NO;
    __block CGImageRef image = NULL;
    __block NSError *error = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [SCScreenshotManager captureImageWithFilter:
                             (__bridge SCContentFilter *)ctx->filter
                                  configuration:config
                              completionHandler:
        ^(CGImageRef img, NSError *err) {
            if (img) {
                image = CGImageRetain(img);
            }
            error = err;
            dispatch_semaphore_signal(sem);
        }];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) {
        return SCS_ERR_TIMEOUT;
    }
    if (!image || error) {
        if (image) {
            CGImageRelease(image);
        }
        return SCS_ERR_CAPTURE_FAILED;
    }
    size_t w = CGImageGetWidth(image);
    size_t h = CGImageGetHeight(image);
    *out_w = (uint32_t)w;
    *out_h = (uint32_t)h;
    if (!out_rgba || cap < w * h * 4) {
        CGImageRelease(image);
        return SCS_ERR_BUFFER_TOO_SMALL;
    }
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef cg = CGBitmapContextCreate(
        out_rgba, w, h, 8, w * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!cg) {
        CGImageRelease(image);
        return SCS_ERR_CAPTURE_FAILED;
    }
    // Bitmap-context memory is top-down: drawing the image upright
    // puts its top row first, which is what the stitch core expects.
    // (Verify once against a known rect at first real capture.)
    CGContextDrawImage(cg, CGRectMake(0, 0, w, h), image);
    CGContextRelease(cg);
    CGImageRelease(image);
    return SCS_OK;
}

int scs_natural_scrolling(void) {
    CFPropertyListRef v = CFPreferencesCopyAppValue(
        CFSTR("com.apple.swipescrolldirection"),
        kCFPreferencesAnyApplication);
    if (!v) {
        return -1;
    }
    int on = 1;
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
        on = CFBooleanGetValue((CFBooleanRef)v) ? 1 : 0;
    } else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        int n = 1;
        CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &n);
        on = n != 0 ? 1 : 0;
    }
    CFRelease(v);
    return on;
}

int32_t scs_posted_delta(double dy, int unit, int natural, int flip) {
    (void)unit;
    // dy > 0 = reveal content below. Posted sign: natural ON (or
    // unset=default on) -> positive; natural OFF -> negative.
    double signed_dy = (natural == 0) ? -dy : dy;
    if (flip) {
        signed_dy = -signed_dy;
    }
    int32_t d = (int32_t)lround(signed_dy);
    if (d == 0 && dy != 0) {
        d = signed_dy > 0 ? 1 : -1;
    }
    return d;
}

static int32_t g_last_posted_delta = 0;
int32_t scs_last_posted_delta(void) { return g_last_posted_delta; }

void scs_cursor_pos(double *x, double *y) {
    CGEventRef e = CGEventCreate(NULL);
    CGPoint p = e ? CGEventGetLocation(e) : CGPointZero;
    if (e) CFRelease(e);
    if (x) *x = p.x;
    if (y) *y = p.y;
}

int scs_warp_cursor(double x, double y) {
    CGError err = CGWarpMouseCursorPosition(CGPointMake(x, y));
    CGAssociateMouseAndMouseCursorPosition(true);
    return err == kCGErrorSuccess ? SCS_OK : SCS_ERR_EVENT_FAILED;
}

int scs_scroll2(SCSContext *ctx, double dy, int unit, int flip) {
    if (!ctx) {
        return SCS_ERR_ARGUMENT;
    }
    if (!AXIsProcessTrusted()) {
        return SCS_ERR_NO_PERMISSION;
    }
    CGPoint center = CGPointMake(CGRectGetMidX(ctx->rect), CGRectGetMidY(ctx->rect));
    // Warp the real cursor: scroll delivery follows the window under
    // the cursor, and a synthetic mouseMoved alone does not reliably
    // move the hardware cursor position WindowServer routes by.
    scs_warp_cursor(center.x, center.y);
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef move = CGEventCreateMouseEvent(src, kCGEventMouseMoved, center, kCGMouseButtonLeft);
    if (move) {
        CGEventSetFlags(move, 0);
        CGEventPost(kCGHIDEventTap, move);
        CFRelease(move);
    }
    int32_t total = scs_posted_delta(dy, unit, scs_natural_scrolling(), flip);
    g_last_posted_delta = total;
    // Split large pixel deltas into a trackpad-like stream.
    int32_t remaining = total;
    while (remaining != 0) {
        int32_t chunk = remaining;
        if (unit == 0) {
            if (chunk > 100) chunk = 100;
            if (chunk < -100) chunk = -100;
        }
        CGEventRef scroll = CGEventCreateScrollWheelEvent(
            src, unit == 1 ? kCGScrollEventUnitLine : kCGScrollEventUnitPixel,
            1, chunk);
        if (!scroll) {
            if (src) CFRelease(src);
            return SCS_ERR_EVENT_FAILED;
        }
        CGEventSetLocation(scroll, center);
        CGEventSetFlags(scroll, 0);
        CGEventPost(kCGHIDEventTap, scroll);
        CFRelease(scroll);
        remaining -= chunk;
        if (remaining != 0) {
            usleep(12000);
        }
    }
    if (src) CFRelease(src);
    return SCS_OK;
}

int scs_scroll(SCSContext *ctx, double dy_points) {
    return scs_scroll2(ctx, dy_points, 0, 0);
}
