/* Unit + property tests for pin_logic. Exit 0 = all pass.
 * Prints "PASS n/n" summary; each failure prints file:line. */
#include "pin_logic.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static int total = 0, failed = 0;
#define CHECK(cond) do { total++; if (!(cond)) { failed++; \
    printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #cond); } } while (0)
static int near(double a, double b) { return fabs(a - b) < 1e-9; }

/* deterministic PRNG for property runs */
static unsigned long long rng = 88172645463325252ULL;
static double rnd(double lo, double hi) {
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return lo + (hi - lo) * ((rng >> 11) / 9007199254740992.0);
}

int main(void) {
    BSPinState s;

    /* init: aspect, clamp, fit-to-screen */
    CHECK(bs_pin_init(&s, 800, 600, 1.0, 0, 0, 10, 20));
    CHECK(near(s.w, 800) && near(s.h, 600) && near(s.alpha, 1.0) && s.alive);
    CHECK(bs_pin_init(&s, 4000, 3000, 1.0, 1440, 900, 0, 0));
    CHECK(s.w <= 1440 + 1e-9 && s.h <= 900 + 1e-9 && near(s.w / s.h, 4.0 / 3.0));
    CHECK(bs_pin_init(&s, 100, 100, 99.0, 0, 0, 0, 0) && near(s.scale, BS_PIN_MAX_SCALE));
    CHECK(!bs_pin_init(&s, 0, 100, 1.0, 0, 0, 0, 0));
    CHECK(!bs_pin_init(&s, 100, -5, 1.0, 0, 0, 0, 0));

    /* zoom: centre anchored, clamps both ends, min size floor */
    bs_pin_init(&s, 800, 600, 1.0, 0, 0, 100, 100);
    double cx = s.x + s.w / 2, cy = s.y + s.h / 2;
    bs_pin_zoom(&s, 2.0);
    CHECK(near(s.scale, 2.0) && near(s.x + s.w / 2, cx) && near(s.y + s.h / 2, cy));
    for (int i = 0; i < 50; i++) bs_pin_zoom(&s, BS_PIN_ZOOM_STEP);
    CHECK(near(s.scale, BS_PIN_MAX_SCALE));
    for (int i = 0; i < 200; i++) bs_pin_zoom(&s, 1.0 / BS_PIN_ZOOM_STEP);
    CHECK(s.w >= BS_PIN_MIN_W - 1e-9 && s.h >= BS_PIN_MIN_H - 1e-9);
    CHECK(near(s.w / s.h, 800.0 / 600.0));
    bs_pin_zoom(&s, 0); bs_pin_zoom(&s, -1); /* ignored, no crash/NaN */
    CHECK(s.scale > 0 && s.w > 0);

    /* tiny image: floor scale > 1 so window stays operable */
    bs_pin_init(&s, 20, 10, 1.0, 0, 0, 0, 0);
    CHECK(s.w >= BS_PIN_MIN_W - 1e-9 && s.h >= BS_PIN_MIN_H - 1e-9);

    /* corner resize: top-left anchored, aspect kept */
    bs_pin_init(&s, 800, 600, 0.5, 0, 0, 100, 200); /* 400x300, top=500 */
    bs_pin_resize_corner(&s, 900, 500 - 600);        /* ask 800 wide */
    CHECK(near(s.x, 100) && near(s.y + s.h, 500) && near(s.w, 800) && near(s.h, 600));
    bs_pin_resize_corner(&s, 101, 499);              /* shrink to floor */
    CHECK(s.w >= BS_PIN_MIN_W - 1e-9 && near(s.y + s.h, 500));

    /* alpha: clamp + step, never invisible */
    bs_pin_init(&s, 100, 100, 1.0, 0, 0, 0, 0);
    bs_pin_state_set_alpha(&s, 0.0);  CHECK(near(s.alpha, BS_PIN_MIN_ALPHA));
    bs_pin_state_set_alpha(&s, 5.0);  CHECK(near(s.alpha, 1.0));
    bs_pin_step_alpha(&s, -1);  CHECK(near(s.alpha, 0.95));
    for (int i = 0; i < 100; i++) bs_pin_step_alpha(&s, -1);
    CHECK(near(s.alpha, BS_PIN_MIN_ALPHA));

    /* drag */
    bs_pin_drag(&s, 30, -40);
    CHECK(near(s.x, 30) && near(s.y, -40));

    /* registry: multi-pin independence, close, reuse, capacity */
    BSPinRegistry r; bs_pin_registry_init(&r);
    int a = bs_pin_registry_add(&r, 800, 600, 1.0, 0, 0, 0, 0);
    int b = bs_pin_registry_add(&r, 400, 400, 1.0, 0, 0, 50, 50);
    int c = bs_pin_registry_add(&r, 200, 100, 1.0, 0, 0, 90, 90);
    CHECK(a > 0 && b > 0 && c > 0 && a != b && b != c && r.count == 3);
    bs_pin_zoom(bs_pin_registry_get(&r, a), 2.0);
    CHECK(near(bs_pin_registry_get(&r, b)->scale, 1.0)); /* untouched */
    CHECK(bs_pin_registry_close(&r, b) && r.count == 2);
    CHECK(bs_pin_registry_get(&r, b) == NULL);
    CHECK(!bs_pin_registry_close(&r, b));                 /* double close */
    CHECK(bs_pin_registry_get(&r, 0) == NULL && bs_pin_registry_get(&r, 999) == NULL);
    CHECK(bs_pin_registry_close_all(&r) == 2 && r.count == 0);

    BSPinRegistry full; bs_pin_registry_init(&full);
    int ok = 0;
    for (int i = 0; i < BS_PIN_MAX_PINS + 5; i++)
        if (bs_pin_registry_add(&full, 100, 100, 1.0, 0, 0, 0, 0)) ok++;
    CHECK(ok == BS_PIN_MAX_PINS && full.count == BS_PIN_MAX_PINS);

    /* property: random ops keep invariants */
    int prop_fail = 0;
    for (int trial = 0; trial < 2000; trial++) {
        double iw = rnd(8, 6000), ih = rnd(8, 6000);
        if (!bs_pin_init(&s, iw, ih, rnd(0.01, 8), rnd(200, 3000), rnd(200, 2000),
                         rnd(-500, 2000), rnd(-500, 2000))) { prop_fail++; continue; }
        for (int op = 0; op < 20; op++) {
            switch ((int)rnd(0, 4.999)) {
                case 0: bs_pin_zoom(&s, rnd(0.5, 2.0)); break;
                case 1: bs_pin_state_set_scale(&s, rnd(0.01, 8)); break;
                case 2: bs_pin_step_alpha(&s, (int)rnd(-5, 5.999)); break;
                case 3: bs_pin_resize_corner(&s, s.x + rnd(-100, 3000),
                                             s.y + s.h - rnd(-100, 3000)); break;
                default: bs_pin_drag(&s, rnd(-200, 200), rnd(-200, 200)); break;
            }
            double ceil_scale = BS_PIN_MAX_SCALE;
            double fl = BS_PIN_MIN_W / iw; if (BS_PIN_MIN_H / ih > fl) fl = BS_PIN_MIN_H / ih;
            if (fl > ceil_scale) ceil_scale = fl;
            if (!(s.scale >= BS_PIN_MIN_SCALE - 1e-9 && s.scale <= ceil_scale + 1e-9)) prop_fail++;
            if (!(s.alpha >= BS_PIN_MIN_ALPHA - 1e-9 && s.alpha <= 1.0 + 1e-9)) prop_fail++;
            if (fabs(s.w / s.h - iw / ih) > 1e-6 * (iw / ih)) prop_fail++;
            if (!(s.w >= BS_PIN_MIN_W - 1e-6 && s.h >= BS_PIN_MIN_H - 1e-6)) prop_fail++;
            if (!isfinite(s.x) || !isfinite(s.y) || !isfinite(s.w) || !isfinite(s.h)) prop_fail++;
        }
    }
    total++; if (prop_fail) { failed++; printf("FAIL property invariants x%d\n", prop_fail); }

    printf("%s %d/%d checks (incl. 2000-trial property run)\n",
           failed ? "FAIL" : "PASS", total - failed, total);
    return failed ? 1 : 0;
}
