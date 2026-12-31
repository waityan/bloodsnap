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

/* ================= Streaming PNG encoder =================
 * See ScrollCaptureShim.h. zlib deflate fed row-segment by row-
 * segment; IDAT chunks spool to a temp file. Only one segment, one
 * previous row, one filtered row and a 64KB deflate buffer are
 * resident, regardless of final height. */
#include <zlib.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct SCSPngEncoder {
    uint32_t width;
    uint64_t rows_written;
    uint64_t spool_bytes;
    FILE *spool;
    char *spool_path;
    z_stream zs;
    BOOL zs_live;
    uint8_t *prev_row;   // width*4, zero before first row
    uint8_t *filt_row;   // width*4 + 1 (filter byte + data)
    uint8_t *deflate_buf; // 64KB
    BOOL failed;
};

#define SCS_PNG_DEFLATE_BUF (64 * 1024)

static BOOL scs_png_write_raw(SCSPngEncoder *enc, const void *data,
                              size_t len) {
    if (len && fwrite(data, 1, len, enc->spool) != len) return NO;
    enc->spool_bytes += len;
    return YES;
}

static BOOL scs_png_write_chunk(SCSPngEncoder *enc, const char *type,
                                const uint8_t *data, uint32_t len) {
    uint8_t header[8];
    header[0] = (uint8_t)(len >> 24);
    header[1] = (uint8_t)(len >> 16);
    header[2] = (uint8_t)(len >> 8);
    header[3] = (uint8_t)len;
    memcpy(header + 4, type, 4);
    uLong crc = crc32(0, (const Bytef *)type, 4);
    if (len) crc = crc32(crc, data, len);
    uint8_t trailer[4] = {(uint8_t)(crc >> 24), (uint8_t)(crc >> 16),
                          (uint8_t)(crc >> 8), (uint8_t)crc};
    return scs_png_write_raw(enc, header, 8) &&
           scs_png_write_raw(enc, data, len) &&
           scs_png_write_raw(enc, trailer, 4);
}

SCSPngEncoder *scs_png_begin(uint32_t width) {
    if (width == 0) return NULL;
    SCSPngEncoder *enc = calloc(1, sizeof(SCSPngEncoder));
    if (!enc) return NULL;
    enc->width = width;
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !*tmp) tmp = "/tmp";
    size_t path_len = strlen(tmp) + 32;
    enc->spool_path = malloc(path_len);
    if (!enc->spool_path) { free(enc); return NULL; }
    snprintf(enc->spool_path, path_len, "%s/bloodsnap-png-XXXXXX", tmp);
    int fd = mkstemp(enc->spool_path);
    if (fd < 0) { scs_png_abort(enc); return NULL; }
    enc->spool = fdopen(fd, "w+b");
    if (!enc->spool) { close(fd); scs_png_abort(enc); return NULL; }
    enc->prev_row = calloc(1, (size_t)width * 4);
    enc->filt_row = malloc((size_t)width * 4 + 1);
    enc->deflate_buf = malloc(SCS_PNG_DEFLATE_BUF);
    if (!enc->prev_row || !enc->filt_row || !enc->deflate_buf) {
        scs_png_abort(enc);
        return NULL;
    }
    static const uint8_t sig[8] = {137, 80, 78, 71, 13, 10, 26, 10};
    // IHDR with placeholder height=1; patched in scs_png_finish.
    uint8_t ihdr[13] = {0};
    ihdr[0] = (uint8_t)(width >> 24);
    ihdr[1] = (uint8_t)(width >> 16);
    ihdr[2] = (uint8_t)(width >> 8);
    ihdr[3] = (uint8_t)width;
    ihdr[7] = 1; // height placeholder (bytes 4..7)
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // color type RGBA
    if (!scs_png_write_raw(enc, sig, 8) ||
        !scs_png_write_chunk(enc, "IHDR", ihdr, 13)) {
        scs_png_abort(enc);
        return NULL;
    }
    if (deflateInit2(&enc->zs, 6, Z_DEFLATED, 15, 8,
                     Z_DEFAULT_STRATEGY) != Z_OK) {
        scs_png_abort(enc);
        return NULL;
    }
    enc->zs_live = YES;
    return enc;
}

static uint8_t scs_paeth(int a, int b, int c) {
    int p = a + b - c;
    int pa = abs(p - a), pb = abs(p - b), pc = abs(p - c);
    if (pa <= pb && pa <= pc) return (uint8_t)a;
    if (pb <= pc) return (uint8_t)b;
    return (uint8_t)c;
}

/* Filtered byte at position i (bpp=4) for filter type 1/2/4. */
static uint8_t scs_filter_byte(int type, const uint8_t *cur,
                               const uint8_t *prev, size_t i) {
    int left = i >= 4 ? cur[i - 4] : 0;
    int up = prev[i];
    int up_left = i >= 4 ? prev[i - 4] : 0;
    int pred = type == 1 ? left
               : type == 2 ? up
                           : scs_paeth(left, up, up_left);
    return (uint8_t)(cur[i] - pred);
}

int scs_png_write_rows(SCSPngEncoder *enc, const uint8_t *rgba,
                       uint64_t rgba_len, uint32_t rows) {
    if (!enc || enc->failed) return SCS_ERR_ARGUMENT;
    size_t row_bytes = (size_t)enc->width * 4;
    if (!rgba || rgba_len < (uint64_t)rows * row_bytes)
        return SCS_ERR_ARGUMENT;
    for (uint32_t r = 0; r < rows; r++) {
        const uint8_t *cur = rgba + (size_t)r * row_bytes;
        // Pick Sub/Up/Paeth by sampled sum of |signed filtered byte|
        // (every 8th byte; first row has zero prev, Sub usually wins).
        static const int types[3] = {1, 2, 4};
        int best_type = 4;
        uint64_t best_score = UINT64_MAX;
        for (int t = 0; t < 3; t++) {
            uint64_t score = 0;
            for (size_t i = 0; i < row_bytes; i += 8) {
                int8_t v = (int8_t)scs_filter_byte(types[t], cur,
                                                   enc->prev_row, i);
                score += v < 0 ? -(int)v : v;
                if (score >= best_score) break;
            }
            if (score < best_score) {
                best_score = score;
                best_type = types[t];
            }
        }
        enc->filt_row[0] = (uint8_t)best_type;
        for (size_t i = 0; i < row_bytes; i++)
            enc->filt_row[1 + i] =
                scs_filter_byte(best_type, cur, enc->prev_row, i);
        memcpy(enc->prev_row, cur, row_bytes);
        enc->zs.next_in = enc->filt_row;
        enc->zs.avail_in = (uInt)(row_bytes + 1);
        while (enc->zs.avail_in > 0) {
            enc->zs.next_out = enc->deflate_buf;
            enc->zs.avail_out = SCS_PNG_DEFLATE_BUF;
            if (deflate(&enc->zs, Z_NO_FLUSH) != Z_OK) {
                enc->failed = YES;
                return SCS_ERR_IO;
            }
            size_t produced = SCS_PNG_DEFLATE_BUF - enc->zs.avail_out;
            if (produced &&
                !scs_png_write_chunk(enc, "IDAT", enc->deflate_buf,
                                     (uint32_t)produced)) {
                enc->failed = YES;
                return SCS_ERR_IO;
            }
        }
        enc->rows_written++;
    }
    return SCS_OK;
}

uint64_t scs_png_rows_written(SCSPngEncoder *enc) {
    return enc ? enc->rows_written : 0;
}

uint64_t scs_png_spool_bytes(SCSPngEncoder *enc) {
    return enc ? enc->spool_bytes : 0;
}

int scs_png_finish(SCSPngEncoder *enc, uint32_t height, uint8_t *out,
                   uint64_t cap, uint32_t *out_len) {
    if (!enc || !out_len || height == 0 ||
        enc->rows_written != height)
        return SCS_ERR_ARGUMENT;
    if (enc->failed) return SCS_ERR_IO;
    if (enc->zs_live) {
        // Flush deflate tail into final IDAT chunk(s), then IEND.
        enc->zs.next_in = NULL;
        enc->zs.avail_in = 0;
        int zrc;
        do {
            enc->zs.next_out = enc->deflate_buf;
            enc->zs.avail_out = SCS_PNG_DEFLATE_BUF;
            zrc = deflate(&enc->zs, Z_FINISH);
            size_t produced = SCS_PNG_DEFLATE_BUF - enc->zs.avail_out;
            if (produced &&
                !scs_png_write_chunk(enc, "IDAT", enc->deflate_buf,
                                     (uint32_t)produced)) {
                enc->failed = YES;
                return SCS_ERR_IO;
            }
        } while (zrc == Z_OK);
        deflateEnd(&enc->zs);
        enc->zs_live = NO;
        if (zrc != Z_STREAM_END ||
            !scs_png_write_chunk(enc, "IEND", NULL, 0)) {
            enc->failed = YES;
            return SCS_ERR_IO;
        }
        // Patch IHDR height (offset 20) + CRC (offset 29).
        uint8_t ihdr[13] = {0};
        ihdr[0] = (uint8_t)(enc->width >> 24);
        ihdr[1] = (uint8_t)(enc->width >> 16);
        ihdr[2] = (uint8_t)(enc->width >> 8);
        ihdr[3] = (uint8_t)enc->width;
        ihdr[4] = (uint8_t)(height >> 24);
        ihdr[5] = (uint8_t)(height >> 16);
        ihdr[6] = (uint8_t)(height >> 8);
        ihdr[7] = (uint8_t)height;
        ihdr[8] = 8;
        ihdr[9] = 6;
        uLong crc = crc32(0, (const Bytef *)"IHDR", 4);
        crc = crc32(crc, ihdr, 13);
        uint8_t crc_bytes[4] = {(uint8_t)(crc >> 24),
                                (uint8_t)(crc >> 16),
                                (uint8_t)(crc >> 8), (uint8_t)crc};
        if (fseek(enc->spool, 16, SEEK_SET) != 0 ||
            fwrite(ihdr, 1, 13, enc->spool) != 13 ||
            fwrite(crc_bytes, 1, 4, enc->spool) != 4 ||
            fflush(enc->spool) != 0) {
            enc->failed = YES;
            return SCS_ERR_IO;
        }
    }
    if (fseek(enc->spool, 0, SEEK_END) != 0) return SCS_ERR_IO;
    long size = ftell(enc->spool);
    if (size <= 0) return SCS_ERR_IO;
    *out_len = (uint32_t)size;
    if (!out || cap < (uint64_t)size) return SCS_ERR_BUFFER_TOO_SMALL;
    if (fseek(enc->spool, 0, SEEK_SET) != 0 ||
        fread(out, 1, (size_t)size, enc->spool) != (size_t)size)
        return SCS_ERR_IO;
    scs_png_abort(enc);
    return SCS_OK;
}

void scs_png_abort(SCSPngEncoder *enc) {
    if (!enc) return;
    if (enc->zs_live) deflateEnd(&enc->zs);
    if (enc->spool) fclose(enc->spool);
    if (enc->spool_path) {
        unlink(enc->spool_path);
        free(enc->spool_path);
    }
    free(enc->prev_row);
    free(enc->filt_row);
    free(enc->deflate_buf);
    free(enc);
}
