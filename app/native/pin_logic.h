/* pin_logic.h — pure state logic for pin-to-top windows.
 * No AppKit dependency: unit/property tested standalone, and the same
 * rules drive the ObjC shim. Blood side may re-implement or call via FFI.
 */
#ifndef BS_PIN_LOGIC_H
#define BS_PIN_LOGIC_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ---- constants (single source of truth for shim + tests) ---- */
#define BS_PIN_MIN_SCALE   0.10   /* 10% of original pixel size (points) */
#define BS_PIN_MAX_SCALE   4.00   /* 400%; min-size floor may exceed it
                                     for extreme-aspect tiny images */
#define BS_PIN_MIN_ALPHA   0.20   /* never fully invisible: user must find it */
#define BS_PIN_MAX_ALPHA   1.00
#define BS_PIN_ALPHA_STEP  0.05   /* per Option+scroll notch / key press */
#define BS_PIN_ZOOM_STEP   1.10   /* multiplicative per scroll notch */
#define BS_PIN_MIN_W       48.0   /* points; below this the close btn is unusable */
#define BS_PIN_MIN_H       32.0
#define BS_PIN_MAX_PINS    64

typedef struct {
    double x, y;        /* window origin, screen points (bottom-left) */
    double w, h;        /* window size, points; aspect == image aspect */
    double img_w, img_h;/* original image size, pixels */
    double scale;       /* w / img_w (points per pixel), clamped */
    double alpha;       /* 0.20 .. 1.00 */
    bool   alive;
} BSPinState;

double bs_clamp(double v, double lo, double hi);
double bs_pin_clamp_scale(double scale);
double bs_pin_clamp_alpha(double alpha);

/* Initial state: fit image at `scale` (clamped), but never larger than
 * max_w x max_h points (e.g. 90% of screen); aspect preserved.
 * Returns false on non-positive image size. */
bool bs_pin_init(BSPinState *s, double img_w, double img_h,
                 double scale, double max_w, double max_h,
                 double origin_x, double origin_y);

/* Zoom by multiplicative factor around window centre; centre stays put.
 * Scale clamped to [MIN,MAX] and size floored at MIN_W/MIN_H (aspect kept,
 * so effective min scale may be higher for tiny images). */
void bs_pin_zoom(BSPinState *s, double factor);

/* Set absolute scale (clamped), centre anchored. */
void bs_pin_state_set_scale(BSPinState *s, double scale);

/* Resize by dragging bottom-right corner to (px,py) in screen points
 * (AppKit coords, y up). Aspect preserved; width drives, height follows.
 * Top-left corner stays anchored. */
void bs_pin_resize_corner(BSPinState *s, double px, double py);

/* Opacity: set absolute (clamped) / step by notches (+1 = more opaque). */
void bs_pin_state_set_alpha(BSPinState *s, double alpha);
void bs_pin_step_alpha(BSPinState *s, int notches);

/* Drag: move origin by delta. No clamping (user may park partly offscreen,
 * same as PixPin); returns new origin via state. */
void bs_pin_drag(BSPinState *s, double dx, double dy);

/* ---- multi-pin registry (ids are stable slots, 0 = invalid) ---- */
typedef struct {
    BSPinState pins[BS_PIN_MAX_PINS];
    int count;          /* alive pins */
    int next_slot;      /* round-robin hint */
} BSPinRegistry;

void bs_pin_registry_init(BSPinRegistry *r);
/* Returns id in 1..BS_PIN_MAX_PINS, or 0 when full / bad image size. */
int  bs_pin_registry_add(BSPinRegistry *r, double img_w, double img_h,
                         double scale, double max_w, double max_h,
                         double origin_x, double origin_y);
BSPinState *bs_pin_registry_get(BSPinRegistry *r, int id); /* NULL if dead */
bool bs_pin_registry_close(BSPinRegistry *r, int id);       /* false if already dead */
int  bs_pin_registry_close_all(BSPinRegistry *r);           /* returns closed count */

#ifdef __cplusplus
}
#endif
#endif
