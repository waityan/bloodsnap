/* bs_harness.m — 无 GUI 自验 harness(不抓屏、不弹浮层、不触发 TCC):
 *   register  注册默认五键位报 OSStatus 后注销(验冲突面/注册通道)
 *   config    配置 save/load 往返(临时路径,不碰真实配置)
 *   defaults  打印默认键位表
 */
#import <AppKit/AppKit.h>
#include "bs_capture.h"
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static void on_hotkey(int action, void *ctx) {
    (void)ctx;
    printf("hotkey fired: %s\n", bs_action_name(action));
}

int main(int argc, char **argv) {
    @autoreleasepool {
        const char *mode = argc > 1 ? argv[1] : "defaults";
        BSHotkeyTable table;
        bs_hotkeys_defaults(&table);

        if (!strcmp(mode, "defaults")) {
            for (int i = 0; i < BS_ACTION_COUNT; i++) {
                char ascii[64], display[64];
                bs_chord_format_ascii(table.chords[i], ascii, sizeof(ascii));
                bs_chord_format_display(table.chords[i], display,
                                        sizeof(display));
                printf("%s\t%s\t%s\n", bs_action_name(i), display, ascii);
            }
            char path[1024];
            bs_default_config_path(path, sizeof(path));
            printf("config path: %s\n", path);
            return 0;
        }
        if (!strcmp(mode, "register")) {
            /* accessory 策略:不进 Dock、不抢前台;只注册/注销,不跑事件循环 */
            NSApplication *app = [NSApplication sharedApplication];
            [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
            int32_t statuses[BS_ACTION_COUNT];
            int ok = bs_hotkeys_register_all(&table, on_hotkey, NULL,
                                             statuses);
            for (int i = 0; i < BS_ACTION_COUNT; i++) {
                char display[64];
                bs_chord_format_display(table.chords[i], display,
                                        sizeof(display));
                printf("%s %s register OSStatus=%d\n",
                       bs_action_name(i), display, statuses[i]);
            }
            printf("registered %d/%d\n", ok, BS_ACTION_COUNT);
            bs_hotkeys_unregister_all();
            printf("unregistered all\n");
            return ok == BS_ACTION_COUNT ? 0 : 1;
        }
        if (!strcmp(mode, "config")) {
            char path[256];
            snprintf(path, sizeof(path), "/tmp/bs-capture-config-test-%d.json",
                     (int)getpid());
            /* 改一件再落盘,读回核对 */
            bs_hotkey_set(&table, BS_ACTION_OCR, (BSChord){122, 0});
            if (bs_hotkeys_save_config(path, &table) != 0) {
                printf("save failed\n");
                return 1;
            }
            BSHotkeyTable loaded;
            int rc = bs_hotkeys_load_config(path, &loaded);
            bool same = true;
            for (int i = 0; i < BS_ACTION_COUNT; i++)
                if (!bs_chord_equal(loaded.chords[i], table.chords[i]))
                    same = false;
            printf("config roundtrip rc=%d same=%d path=%s\n",
                   rc, same, path);
            unlink(path);
            /* 不存在文件 -> 默认 + rc 1 */
            BSHotkeyTable fresh;
            int rc2 = bs_hotkeys_load_config(path, &fresh);
            printf("missing config rc=%d (expect 1)\n", rc2);
            return (rc == 0 && same && rc2 == 1) ? 0 : 1;
        }
        fprintf(stderr, "usage: %s defaults|register|config\n", argv[0]);
        return 2;
    }
}
