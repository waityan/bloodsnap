// ScrollCaptureShim: thin Objective-C layer between the Blood stitch
// core and macOS. Plain C ABI so Blood can bind it via `extern service`
// (see capture_service.blood.txt). No stitching logic lives here.
//
// Threading: call from one thread (the capture loop). scs_capture
// blocks that thread until ScreenCaptureKit answers or times out.
//
// Permissions (TCC): screen recording for capture, accessibility for
// synthetic scroll events. scs_permission_status only *checks*
// (preflight, never prompts). scs_prompt_permissions triggers the
// system prompts and must only be called from an explicit user action.

#ifndef SCROLL_CAPTURE_SHIM_H
#define SCROLL_CAPTURE_SHIM_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Bitmask returned by scs_permission_status / scs_prompt_permissions.
enum {
    SCS_PERM_SCREEN_RECORDING = 1 << 0,
    SCS_PERM_ACCESSIBILITY    = 1 << 1,
};

// Error codes (0 = ok).
enum {
    SCS_OK = 0,
    SCS_ERR_ARGUMENT = 1,
    SCS_ERR_NO_PERMISSION = 2,
    SCS_ERR_CAPTURE_FAILED = 3,
    SCS_ERR_TIMEOUT = 4,
    SCS_ERR_BUFFER_TOO_SMALL = 5,
    SCS_ERR_EVENT_FAILED = 6,
    SCS_ERR_IO = 7,
};

typedef struct SCSContext SCSContext;

// Check permissions without prompting. Safe to call anytime.
int scs_permission_status(void);

// Trigger TCC prompts (screen recording + accessibility settings).
// USER ACTION ONLY. Returns the status bitmask after prompting.
int scs_prompt_permissions(void);

// Create a capture context for a rect in global display points
// (origin top-left of the main display, AppKit flipped coordinates
// as used by SCScreenshotManager captureImageInRect).
SCSContext *scs_create(double x, double y, double width, double height);
void scs_destroy(SCSContext *ctx);

// Backing scale of the display containing the rect center (1.0/2.0).
// Pixel dimensions = point size * scale. Hint pixels for the stitch
// core = injected scroll points * scale.
double scs_backing_scale(SCSContext *ctx);

// Capture the rect as RGBA8, row-major, top-down, no row padding.
// out_w/out_h receive pixel dimensions. If cap is too small returns
// SCS_ERR_BUFFER_TOO_SMALL and still fills out_w/out_h.
int scs_capture(SCSContext *ctx, uint8_t *out_rgba, uint32_t cap,
                uint32_t *out_w, uint32_t *out_h);

// Move the cursor to the rect center and inject a pixel-unit scroll.
// Positive dy_points means "reveal content below" (scroll down the
// page). The posted CGEvent delta sign depends on the user's natural
// scrolling preference because events posted at kCGHIDEventTap are
// sign-flipped by WindowServer when natural scrolling is ON
// (com.apple.swipescrolldirection=1, the macOS default): with natural
// ON a positive posted delta reveals content below, with natural OFF
// a negative one does. scs_scroll accounts for the preference; the
// caller still verifies against the stitch core's recovered shift
// and can retry flipped via scs_scroll2 if shift stays 0.
int scs_scroll(SCSContext *ctx, double dy_points);

// Natural scrolling preference: 1 = on, 0 = off, -1 = unset (macOS
// default is on; treated as on for sign purposes).
int scs_natural_scrolling(void);

// Pure sign/unit computation (unit-testable, no posting).
// unit: 0 = pixel (dy in points), 1 = line (dy in lines).
// flip: 0 = normal direction, 1 = reversed (retry strategy).
// Returns the signed delta to put in the CGEvent.
int32_t scs_posted_delta(double dy, int unit, int natural, int flip);

// Scroll with explicit unit/flip. Warps the real cursor to the rect
// center first (CGWarpMouseCursorPosition + mouseMoved event), sets
// the scroll event location to the center, posts at HID tap.
// Pixel deltas are split into <=100pt chunks (trackpad-like stream;
// a single 500pt event is clamped/ignored by some apps).
int scs_scroll2(SCSContext *ctx, double dy, int unit, int flip);

// Delta posted by the most recent scs_scroll/scs_scroll2 (diagnostics).
int32_t scs_last_posted_delta(void);

// Cursor position in global display points (top-left origin), and
// warp to a position (for save/restore around a capture session).
void scs_cursor_pos(double *x, double *y);
int scs_warp_cursor(double x, double y);

#ifdef __cplusplus
}
#endif

#endif

/* ---- Streaming PNG encoder for long captures (2026-12-31) ----
 * The stitched RGBA image is fed in row segments as the stitcher
 * drains them; compressed IDAT data spools to a temp file, so peak
 * memory is one segment + filter/deflate buffers + the final PNG
 * bytes, never the whole tall RGBA image (1024x26000 RGBA alone is
 * ~106MB; the old path also held a same-size PNG buffer and an
 * NSBitmapImageRep copy). Total height is unknown while capturing,
 * so IHDR starts with a placeholder height that scs_png_finish
 * patches (with CRC) before any reader sees the file; the spool is
 * private to this process and deleted on finish/abort.
 * Filter per row: sampled-score choice among Sub/Up/Paeth.
 * Alpha is kept (RGBA, color type 6) like the old encoder. */
typedef struct SCSPngEncoder SCSPngEncoder;

// Begin streaming a width-px-wide PNG. NULL on failure (caller may
// fall back to resident encoding before draining anything).
SCSPngEncoder *scs_png_begin(uint32_t width);

// Append rows of RGBA8 (rgba_len must be >= rows * width * 4).
// Returns SCS_OK or an SCS_ERR_* code; on error the encoder is
// unusable and should be aborted.
int scs_png_write_rows(SCSPngEncoder *enc, const uint8_t *rgba,
                       uint64_t rgba_len, uint32_t rows);

uint64_t scs_png_rows_written(SCSPngEncoder *enc);
uint64_t scs_png_spool_bytes(SCSPngEncoder *enc);

// Finish: height must equal rows written. Copies the PNG into out
// (cap bytes); if cap is too small returns SCS_ERR_BUFFER_TOO_SMALL,
// sets *out_len to the needed size and keeps the encoder alive for
// a retry. On success the encoder is destroyed and spool deleted.
int scs_png_finish(SCSPngEncoder *enc, uint32_t height, uint8_t *out,
                   uint64_t cap, uint32_t *out_len);

// Abort and delete the spool. NULL-safe; do not call after a
// successful scs_png_finish.
void scs_png_abort(SCSPngEncoder *enc);
