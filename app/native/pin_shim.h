/* pin_shim.h — C API for pin-to-top windows (AppKit implementation).
 * This is the exact surface the Blood side binds via extern service,
 * and the surface the integration岗 calls from the capture module.
 * All calls must be on the main thread (AppKit rule).
 */
#ifndef BS_PIN_SHIM_H
#define BS_PIN_SHIM_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Create a pin from encoded image bytes (PNG/JPEG/TIFF — anything
 * NSImage decodes). x,y = desired origin in screen points (bottom-left,
 * AppKit coords); pass x<0 to centre on the main screen.
 * scale = points per image pixel (1.0 = 100%; on Retina a 2x screenshot
 * pinned at scale 0.5 shows at capture size — caller decides).
 * Returns pin id > 0, or 0 on decode failure / registry full (64). */
int bs_pin_create_image(const unsigned char *data, size_t len,
                        double x, double y, double scale);

/* Create a pin from the general pasteboard image. 0 if none. */
int bs_pin_create_from_clipboard(double x, double y, double scale);

/* Copy a pin's original image back to the pasteboard (PNG). */
bool bs_pin_copy_to_clipboard(int id);

bool bs_pin_close(int id);          /* false if id already dead */
/* Esc 出口：关最上层一张贴图（key 的优先，其次窗口序最前，
   再其次最近创建），返回被关 id，无贴图返回 0。 */
int bs_pin_close_topmost(void);
int  bs_pin_close_all(void);        /* returns how many were closed */
int  bs_pin_count(void);
bool bs_pin_set_alpha(int id, double alpha);  /* clamped 0.20..1.00 */
bool bs_pin_set_scale(int id, double scale);  /* clamped, centre-anchored */

/* Optional close notification (user clicked ✕ / pressed Esc).
 * cb runs on main thread after the window is gone. Pass NULL to clear. */
typedef void (*BSPinClosedCallback)(int id, void *ctx);
void bs_pin_set_closed_callback(BSPinClosedCallback cb, void *ctx);

/* Debug/evidence only: render a synthetic pin (hover state, close button
 * visible) to a PNG file without showing any window. Used by harness. */
bool bs_pin_debug_render_png(const char *path);

#ifdef __cplusplus
}
#endif
#endif

