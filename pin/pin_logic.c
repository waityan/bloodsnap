#include "pin_logic.h"
#include <math.h>
#include <string.h>

double bs_clamp(double v, double lo, double hi) {
    if (!(v >= lo)) return lo; /* also catches NaN */
    if (v > hi) return hi;
    return v;
}
double bs_pin_clamp_scale(double scale) {
    return bs_clamp(scale, BS_PIN_MIN_SCALE, BS_PIN_MAX_SCALE);
}
double bs_pin_clamp_alpha(double alpha) {
    return bs_clamp(alpha, BS_PIN_MIN_ALPHA, BS_PIN_MAX_ALPHA);
}

/* Effective scale floor so the window never drops below MIN_W x MIN_H. */
static double scale_floor(const BSPinState *s) {
    double f = BS_PIN_MIN_SCALE;
    double fw = BS_PIN_MIN_W / s->img_w;
    double fh = BS_PIN_MIN_H / s->img_h;
    if (fw > f) f = fw;
    if (fh > f) f = fh;
    /* floor may exceed BS_PIN_MAX_SCALE for extreme-aspect tiny images
     * (e.g. 8x6000): operable min size wins over the zoom cap. */
    return f;
}

static double scale_ceil(const BSPinState *s) {
    double f = scale_floor(s);
    return f > BS_PIN_MAX_SCALE ? f : BS_PIN_MAX_SCALE;
}

static void apply_scale_centre(BSPinState *s, double scale) {
    double cx = s->x + s->w / 2.0;
    double cy = s->y + s->h / 2.0;
    s->scale = bs_clamp(scale, scale_floor(s), scale_ceil(s));
    s->w = s->img_w * s->scale;
    s->h = s->img_h * s->scale;
    s->x = cx - s->w / 2.0;
    s->y = cy - s->h / 2.0;
}

bool bs_pin_init(BSPinState *s, double img_w, double img_h,
                 double scale, double max_w, double max_h,
                 double origin_x, double origin_y) {
    if (!s || !(img_w > 0) || !(img_h > 0)) return false;
    memset(s, 0, sizeof(*s));
    s->img_w = img_w;
    s->img_h = img_h;
    s->alpha = 1.0;
    s->alive = true;
    double sc = bs_pin_clamp_scale(scale);
    if (max_w > 0 && img_w * sc > max_w) sc = max_w / img_w;
    if (max_h > 0 && img_h * sc > max_h) sc = max_h / img_h;
    /* floor may exceed fit-to-screen for tiny screens; floor wins so the
     * window stays operable (documented behaviour). */
    s->scale = bs_clamp(sc, scale_floor(s), scale_ceil(s));
    s->w = img_w * s->scale;
    s->h = img_h * s->scale;
    s->x = origin_x;
    s->y = origin_y;
    return true;
}

void bs_pin_zoom(BSPinState *s, double factor) {
    if (!s || !s->alive || !(factor > 0)) return;
    apply_scale_centre(s, s->scale * factor);
}
void bs_pin_state_set_scale(BSPinState *s, double scale) {
    if (!s || !s->alive) return;
    apply_scale_centre(s, scale);
}

void bs_pin_resize_corner(BSPinState *s, double px, double py) {
    if (!s || !s->alive) return;
    double top = s->y + s->h; /* anchored */
    double want_w = px - s->x;
    double want_h = top - py;
    /* drive by whichever axis asks for the larger scale, so the corner
     * tracks the pointer on at least one axis; aspect preserved */
    double sc = want_w / s->img_w;
    double sc_h = want_h / s->img_h;
    if (sc_h > sc) sc = sc_h;
    s->scale = bs_clamp(sc, scale_floor(s), scale_ceil(s));
    s->w = s->img_w * s->scale;
    s->h = s->img_h * s->scale;
    s->y = top - s->h;
}

void bs_pin_state_set_alpha(BSPinState *s, double alpha) {
    if (!s || !s->alive) return;
    s->alpha = bs_pin_clamp_alpha(alpha);
}
void bs_pin_step_alpha(BSPinState *s, int notches) {
    if (!s || !s->alive) return;
    s->alpha = bs_pin_clamp_alpha(s->alpha + notches * BS_PIN_ALPHA_STEP);
}
void bs_pin_drag(BSPinState *s, double dx, double dy) {
    if (!s || !s->alive) return;
    s->x += dx;
    s->y += dy;
}

void bs_pin_registry_init(BSPinRegistry *r) {
    if (r) memset(r, 0, sizeof(*r));
}

int bs_pin_registry_add(BSPinRegistry *r, double img_w, double img_h,
                        double scale, double max_w, double max_h,
                        double origin_x, double origin_y) {
    if (!r || r->count >= BS_PIN_MAX_PINS) return 0;
    for (int i = 0; i < BS_PIN_MAX_PINS; i++) {
        int slot = (r->next_slot + i) % BS_PIN_MAX_PINS;
        if (!r->pins[slot].alive) {
            if (!bs_pin_init(&r->pins[slot], img_w, img_h, scale,
                             max_w, max_h, origin_x, origin_y))
                return 0;
            r->next_slot = (slot + 1) % BS_PIN_MAX_PINS;
            r->count++;
            return slot + 1;
        }
    }
    return 0;
}

BSPinState *bs_pin_registry_get(BSPinRegistry *r, int id) {
    if (!r || id < 1 || id > BS_PIN_MAX_PINS) return NULL;
    BSPinState *s = &r->pins[id - 1];
    return s->alive ? s : NULL;
}

bool bs_pin_registry_close(BSPinRegistry *r, int id) {
    BSPinState *s = bs_pin_registry_get(r, id);
    if (!s) return false;
    s->alive = false;
    r->count--;
    return true;
}

int bs_pin_registry_close_all(BSPinRegistry *r) {
    if (!r) return 0;
    int n = r->count;
    for (int i = 0; i < BS_PIN_MAX_PINS; i++) r->pins[i].alive = false;
    r->count = 0;
    return n;
}
