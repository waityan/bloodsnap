/* Offscreen harness: no window is shown, no focus stolen.
 * 1) renders synthetic pin PNG evidence via the real BSPinView drawRect
 * 2) exercises registry-facing C API error paths that don't need a GUI
 *    session (bad data -> 0, dead id -> false, count starts 0)
 * Usage: harness <evidence.png>
 */
#import <AppKit/AppKit.h>
#include "pin_shim.h"
#include <stdio.h>

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        const char *out = argc > 1 ? argv[1] : "pin-evidence.png";
        int checks = 0, failed = 0;
#define CHECK(cond) do { checks++; if (!(cond)) { failed++; \
        printf("FAIL harness %s\n", #cond); } } while (0)

        CHECK(bs_pin_count() == 0);
        CHECK(bs_pin_create_image(NULL, 0, -1, -1, 1.0) == 0);
        const unsigned char junk[] = "not an image";
        CHECK(bs_pin_create_image(junk, sizeof(junk), -1, -1, 1.0) == 0);
        CHECK(!bs_pin_close(42));
        CHECK(!bs_pin_copy_to_clipboard(42));
        CHECK(!bs_pin_set_alpha(42, 0.5));
        CHECK(!bs_pin_set_scale(42, 2.0));
        CHECK(bs_pin_close_all() == 0);
        CHECK(bs_pin_debug_render_png(out));
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *attrs = [fm attributesOfItemAtPath:@(out) error:nil];
        CHECK(attrs.fileSize > 1000);
        printf("evidence png: %s (%llu bytes)\n", out, attrs.fileSize);
        printf("%s harness %d/%d checks\n", failed ? "FAIL" : "PASS",
               checks - failed, checks);
        return failed ? 1 : 0;
    }
}
