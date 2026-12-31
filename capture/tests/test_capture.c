/* test_capture.c — 几何 + 快捷键纯逻辑测试。VM/Mac 均可跑,退出码 0=全过。 */
#include "bs_capture.h"

#include <math.h>
#include <stdio.h>
#include <string.h>

static int g_pass, g_fail;
#define CHECK(cond, name) do { \
    if (cond) { g_pass++; } \
    else { g_fail++; printf("FAIL %s (line %d)\n", name, __LINE__); } \
} while (0)
static bool feq(double a, double b) { return fabs(a - b) < 1e-9; }
static bool rect_eq(BSRect r, double x, double y, double w, double h) {
    return feq(r.x, x) && feq(r.y, y) && feq(r.w, w) && feq(r.h, h);
}

static void test_geometry(void) {
    BSRect screen = {0, 0, 1512, 982};
    /* normalize:任意拖拽方向 */
    CHECK(rect_eq(bs_rect_normalize(100, 80, 300, 200), 100, 80, 200, 120), "normalize 正向");
    CHECK(rect_eq(bs_rect_normalize(300, 200, 100, 80), 100, 80, 200, 120), "normalize 反向");
    CHECK(rect_eq(bs_rect_normalize(300, 80, 100, 200), 100, 80, 200, 120), "normalize 交叉");

    /* clamp */
    CHECK(rect_eq(bs_rect_clamp((BSRect){-50, -20, 200, 100}, screen, 4), 0, 0, 200, 100), "clamp 左上溢出");
    CHECK(rect_eq(bs_rect_clamp((BSRect){1400, 900, 200, 100}, screen, 4), 1312, 882, 200, 100), "clamp 右下溢出");
    CHECK(rect_eq(bs_rect_clamp((BSRect){10, 10, 2, 2}, screen, 4), 10, 10, 4, 4), "clamp 最小尺寸");
    CHECK(rect_eq(bs_rect_clamp((BSRect){0, 0, 9999, 9999}, screen, 4), 0, 0, 1512, 982), "clamp 超屏");

    /* move/nudge 贴边不越界 */
    BSRect r = {100, 100, 200, 100};
    CHECK(rect_eq(bs_rect_move(r, 50, -30, screen), 150, 70, 200, 100), "move");
    CHECK(rect_eq(bs_rect_nudge(r, -500, 0, screen), 0, 100, 200, 100), "nudge 贴左");
    CHECK(rect_eq(bs_rect_nudge(r, 0, 5000, screen), 100, 882, 200, 100), "nudge 贴下");

    /* resize 八手柄:对边固定 */
    CHECK(rect_eq(bs_rect_resize(r, BS_HANDLE_E, 50, 0, screen, 4), 100, 100, 250, 100), "resize E");
    CHECK(rect_eq(bs_rect_resize(r, BS_HANDLE_W, -30, 0, screen, 4), 70, 100, 230, 100), "resize W");
    CHECK(rect_eq(bs_rect_resize(r, BS_HANDLE_N, 0, -40, screen, 4), 100, 60, 200, 140), "resize N");
    CHECK(rect_eq(bs_rect_resize(r, BS_HANDLE_S, 0, 40, screen, 4), 100, 100, 200, 140), "resize S");
    CHECK(rect_eq(bs_rect_resize(r, BS_HANDLE_SE, 50, 40, screen, 4), 100, 100, 250, 140), "resize SE");
    CHECK(rect_eq(bs_rect_resize(r, BS_HANDLE_NW, -30, -40, screen, 4), 70, 60, 230, 140), "resize NW");
    CHECK(rect_eq(bs_rect_resize(r, BS_HANDLE_NE, 50, -40, screen, 4), 100, 60, 250, 140), "resize NE");
    CHECK(rect_eq(bs_rect_resize(r, BS_HANDLE_SW, -30, 40, screen, 4), 70, 100, 230, 140), "resize SW");
    /* resize 不翻转:动边越过对边停在 min_size */
    CHECK(rect_eq(bs_rect_resize(r, BS_HANDLE_E, -500, 0, screen, 4), 100, 100, 4, 100), "resize E 不翻转");
    CHECK(rect_eq(bs_rect_resize(r, BS_HANDLE_W, 500, 0, screen, 4), 296, 100, 4, 100), "resize W 不翻转");
    /* resize 出屏钳制且对边不动 */
    BSRect edge = {1400, 100, 100, 100};
    CHECK(rect_eq(bs_rect_resize(edge, BS_HANDLE_E, 500, 0, screen, 4), 1400, 100, 112, 100), "resize E 出屏");
    BSRect edge2 = {12, 100, 100, 100};
    CHECK(rect_eq(bs_rect_resize(edge2, BS_HANDLE_W, -500, 0, screen, 4), 0, 100, 112, 100), "resize W 出屏");

    /* hit handle */
    CHECK(bs_hit_handle(r, (BSPoint){100, 100}, 6) == BS_HANDLE_NW, "hit NW");
    CHECK(bs_hit_handle(r, (BSPoint){300, 200}, 6) == BS_HANDLE_SE, "hit SE");
    CHECK(bs_hit_handle(r, (BSPoint){200, 100}, 6) == BS_HANDLE_N, "hit N");
    CHECK(bs_hit_handle(r, (BSPoint){200, 150}, 6) == BS_HANDLE_MOVE, "hit 框内移动");
    CHECK(bs_hit_handle(r, (BSPoint){500, 500}, 6) == BS_HANDLE_NONE, "hit 框外");

    /* Retina 像素换算:向外取整不裁边 */
    BSIntRect px = bs_rect_to_pixels((BSRect){10.2, 20.7, 100.5, 50.1}, 2.0);
    CHECK(px.x == 20 && px.y == 41 && px.w == 202 && px.h == 101, "pixels scale2 向外取整");
    px = bs_rect_to_pixels((BSRect){0, 0, 1512, 982}, 2.0);
    CHECK(px.w == 3024 && px.h == 1964, "pixels 全屏 Retina");
    px = bs_rect_to_pixels((BSRect){10, 10, 100, 50}, 1.0);
    CHECK(px.x == 10 && px.w == 100 && px.h == 50, "pixels scale1");
    px = bs_rect_to_pixels((BSRect){0, 0, 100, 50}, 1.5);
    CHECK(px.w == 150 && px.h == 75, "pixels scale1.5");

    /* AppKit <-> 显示器左上原点往返(含副屏负原点) */
    BSRect frame = {-1512, 0, 1512, 982}; /* 左侧副屏 */
    BSRect appkit = {-1400, 800, 200, 100};
    BSRect disp = bs_rect_appkit_to_display(appkit, frame);
    CHECK(rect_eq(disp, 112, 82, 200, 100), "appkit->display 副屏");
    CHECK(rect_eq(bs_rect_display_to_appkit(disp, frame), -1400, 800, 200, 100), "display->appkit 往返");

    /* 属性:随机矩形 clamp 后必在 bounds 内且尺寸合法 */
    unsigned seed = 12345;
    bool ok = true;
    for (int i = 0; i < 2000; i++) {
        seed = seed * 1103515245 + 12345;
        double x = (int)(seed >> 8) % 4000 - 1000;
        seed = seed * 1103515245 + 12345;
        double y = (int)(seed >> 8) % 3000 - 1000;
        seed = seed * 1103515245 + 12345;
        double w = (int)(seed >> 8) % 2000;
        seed = seed * 1103515245 + 12345;
        double h = (int)(seed >> 8) % 1500;
        BSRect c = bs_rect_clamp((BSRect){x, y, w, h}, screen, 4);
        if (c.x < 0 || c.y < 0 || c.x + c.w > 1512 + 1e-9 ||
            c.y + c.h > 982 + 1e-9 || c.w < 4 || c.h < 4) ok = false;
        BSRect rz = bs_rect_resize(c, i % 8, (i % 7 - 3) * 137.0,
                                   (i % 5 - 2) * 149.0, screen, 4);
        if (rz.x < -1e-9 || rz.y < -1e-9 || rz.x + rz.w > 1512 + 1e-9 ||
            rz.y + rz.h > 982 + 1e-9 || rz.w < 4 - 1e-9 || rz.h < 4 - 1e-9)
            ok = false;
    }
    CHECK(ok, "属性:2000 随机 clamp/resize 不变量");
}

static void test_hotkeys(void) {
    BSHotkeyTable t;
    bs_hotkeys_defaults(&t);
    /* 默认五件互不冲突、不撞系统、合法 */
    bool distinct = true, clean = true;
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        if (bs_chord_validate(t.chords[i])) clean = false;
        if (bs_chord_system_conflict(t.chords[i])) clean = false;
        if (bs_hotkey_find_conflict(&t, i, t.chords[i]) >= 0) distinct = false;
    }
    CHECK(distinct, "默认五件互不冲突");
    CHECK(clean, "默认五件合法且不撞系统");
    char buf[64];
    bs_chord_format_ascii(t.chords[BS_ACTION_CAPTURE_REGION], buf, sizeof(buf));
    CHECK(!strcmp(buf, "ctrl+opt+a"), "默认框选 ctrl+opt+a");
    bs_chord_format_display(t.chords[BS_ACTION_OCR], buf, sizeof(buf));
    CHECK(!strcmp(buf, "⌃⌥T"), "默认 OCR 显示 ⌃⌥T");

    /* 合法性 */
    CHECK(bs_chord_validate((BSChord){0, 0}) != NULL, "裸字母拒绝");
    CHECK(bs_chord_validate((BSChord){122, 0}) == NULL, "裸 F1 允许");
    CHECK(bs_chord_validate((BSChord){53, BS_MOD_CMD}) != NULL, "Esc 拒绝");
    CHECK(bs_chord_validate((BSChord){49, BS_MOD_CTRL}) != NULL, "空格拒绝");
    CHECK(bs_chord_validate((BSChord){9999, BS_MOD_CMD}) != NULL, "未知键码拒绝");
    CHECK(bs_chord_validate((BSChord){0, 1u << 9}) != NULL, "未知修饰位拒绝");

    /* 系统冲突:只断言与宿主实表无关的应用菜单组合(⌘Q/⌘H 实表不报、
       永远拦截);⌘⇧4/⌃⌘Q 等 symbolic 组合以 CopySymbolicHotKeys
       实表为准,宿主禁用即可绑,断言在 test_hotkeys_system 假表里。 */
    CHECK(bs_chord_system_conflict((BSChord){12, BS_MOD_CMD}) != NULL, "⌘Q 系统冲突");
    CHECK(bs_chord_system_conflict((BSChord){4, BS_MOD_CMD}) != NULL, "⌘H 系统冲突");
    CHECK(bs_chord_system_conflict((BSChord){0, BS_MOD_CTRL | BS_MOD_OPT}) == NULL, "⌃⌥A 无系统冲突");

    /* set:冲突不静默覆盖 */
    BSHotkeyTable t2 = t;
    int rc = bs_hotkey_set(&t2, BS_ACTION_OCR, t.chords[BS_ACTION_CAPTURE_REGION]);
    CHECK(rc == 1 && bs_chord_equal(t2.chords[BS_ACTION_OCR], t.chords[BS_ACTION_OCR]),
          "内部冲突拒绝且不覆盖");
    rc = bs_hotkey_set(&t2, BS_ACTION_OCR, (BSChord){12, BS_MOD_CMD});
    CHECK(rc == 2 && bs_chord_equal(t2.chords[BS_ACTION_OCR], t.chords[BS_ACTION_OCR]),
          "系统冲突拒绝且不覆盖");
    rc = bs_hotkey_set(&t2, BS_ACTION_OCR, (BSChord){0, 0});
    CHECK(rc == 3, "不合法拒绝");
    rc = bs_hotkey_set(&t2, BS_ACTION_OCR, (BSChord){122, 0});
    CHECK(rc == 0 && t2.chords[BS_ACTION_OCR].keycode == 122, "改绑 F1 成功");
    /* 改回自己的原键位不算冲突 */
    CHECK(bs_hotkey_set(&t2, BS_ACTION_OCR, (BSChord){122, 0}) == 0, "自绑同键不冲突");

    /* parse/format 往返 */
    const char *samples[] = {"ctrl+opt+a", "cmd+shift+4", "f1", "opt+cmd+p",
                             "ctrl+shift+opt+cmd+z", "cmd+f12"};
    bool rt = true;
    for (size_t i = 0; i < sizeof(samples) / sizeof(samples[0]); i++) {
        BSChord c;
        char out[64];
        if (!bs_chord_parse(samples[i], &c)) { rt = false; break; }
        bs_chord_format_ascii(c, out, sizeof(out));
        BSChord c2;
        if (!bs_chord_parse(out, &c2) || !bs_chord_equal(c, c2)) rt = false;
    }
    CHECK(rt, "parse/format 往返 6 例");
    BSChord c;
    CHECK(bs_chord_parse("OPT+CTRL+A", &c) && c.keycode == 0 &&
          c.modifiers == (BS_MOD_CTRL | BS_MOD_OPT), "parse 大小写/顺序不敏感");
    CHECK(!bs_chord_parse("ctrl+opt", &c), "parse 无主键拒绝");
    CHECK(!bs_chord_parse("ctrl+banana", &c), "parse 未知键拒绝");
    CHECK(!bs_chord_parse("", &c), "parse 空拒绝");

    /* 配置序列化/解析往返 */
    char json[512];
    int n = bs_hotkeys_serialize(&t, json, sizeof(json));
    CHECK(n > 0 && strstr(json, "\"capture_region\":\"ctrl+opt+a\""), "serialize 含框选");
    BSHotkeyTable t3;
    bs_hotkeys_defaults(&t3);
    t3.chords[BS_ACTION_OCR] = (BSChord){122, 0}; /* 先改掉,解析应恢复 */
    CHECK(bs_hotkeys_parse(json, &t3) == 0, "parse 全量配置 0 拒绝");
    bool same = true;
    for (int i = 0; i < BS_ACTION_COUNT; i++)
        if (!bs_chord_equal(t3.chords[i], t.chords[i])) same = false;
    CHECK(same, "配置往返五件一致");

    /* 部分配置:只改一件,其余保留默认 */
    BSHotkeyTable t4;
    bs_hotkeys_defaults(&t4);
    CHECK(bs_hotkeys_parse("{\"hotkeys\":{\"ocr\":\"f2\"}}", &t4) == 0 &&
          t4.chords[BS_ACTION_OCR].keycode == 120 &&
          bs_chord_equal(t4.chords[BS_ACTION_CAPTURE_REGION],
                         t.chords[BS_ACTION_CAPTURE_REGION]),
          "部分配置只改 OCR");
    /* 互换键位配置不误报冲突 */
    BSHotkeyTable t5;
    bs_hotkeys_defaults(&t5);
    int rej = bs_hotkeys_parse(
        "{\"hotkeys\":{\"capture_region\":\"ctrl+opt+s\","
        "\"capture_fullscreen\":\"ctrl+opt+a\"}}", &t5);
    CHECK(rej == 0 && t5.chords[BS_ACTION_CAPTURE_REGION].keycode == 1 &&
          t5.chords[BS_ACTION_CAPTURE_FULLSCREEN].keycode == 0,
          "配置互换键位成功");
    /* 坏条目拒绝计数且保留原值,好条目照常生效 */
    BSHotkeyTable t6;
    bs_hotkeys_defaults(&t6);
    rej = bs_hotkeys_parse(
        "{\"hotkeys\":{\"ocr\":\"cmd+q\",\"long_capture\":\"f3\","
        "\"pin_clipboard\":\"banana\"}}", &t6);
    CHECK(rej == 2, "坏条目拒绝计数 2");
    CHECK(bs_chord_equal(t6.chords[BS_ACTION_OCR], t.chords[BS_ACTION_OCR]),
          "系统冲突条目保留原值");
    CHECK(t6.chords[BS_ACTION_LONG_CAPTURE].keycode == 99, "好条目照常生效");
    CHECK(bs_hotkeys_parse("", &t6) == -1, "空配置返回 -1");
    CHECK(bs_hotkeys_parse(NULL, &t6) == -1, "NULL 配置返回 -1");

    /* 恢复默认 */
    bs_hotkeys_reset_defaults(&t6);
    same = true;
    for (int i = 0; i < BS_ACTION_COUNT; i++)
        if (!bs_chord_equal(t6.chords[i], t.chords[i])) same = false;
    CHECK(same, "恢复默认五件一致");
}

int main(void) {
    test_geometry();
    test_hotkeys();
    printf("capture pure-logic tests: %d passed, %d failed, %d total\n",
           g_pass, g_fail, g_pass + g_fail);
    return g_fail ? 1 : 0;
}
