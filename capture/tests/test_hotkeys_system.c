/* test_hotkeys_system.c — 系统热键冲突扫描单测(借鉴批A,2026-12-31)。
 *
 * 直接 #include app 版 bs_hotkeys.c 测静态核心(修饰位转换/实表判定/
 * 日志行),假实表注入 g_sys_* 缓存。macOS 上另跑真实
 * CopySymbolicHotKeys 扫描:总条数 >0 且日志行落到 bs_app_log stub,
 * 扫描在 CI(macOS runner)真执行、不是假绿;Linux 上该段明确 SKIP。
 * 退出码 0=全过。跑法(CI 同款,仓库根):
 *   cc -std=c11 -Wall -Wextra -O2 -o /tmp/test_hotkeys_system \
 *      capture/tests/test_hotkeys_system.c -lm   (macOS 加 -framework Carbon)
 */
#define _POSIX_C_SOURCE 200809L /* bs_hotkeys.c 用 strtok_r,须先于 libc 头 */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

/* bs_hotkeys.c 的外部依赖 stub:语言判定 + 日志捕获 */
static bool g_zh = true;
bool bs_lang_is_zh(void) { return g_zh; }
static char g_last_log[256];
static int g_log_calls = 0;
/* bs_app_log 定义在 #include 之后:bs_hotkeys.c 里是 weak 声明,
   clang 不许 strong 定义在前、weak 声明在后 */

/* stub 已定义时弱符号判空恒真,压掉该 TU 专属警告(集成构建无此警告) */
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Waddress"
#include "../../app/native/bs_hotkeys.c"
#pragma GCC diagnostic pop

void bs_app_log(const uint8_t *utf8, size_t len) {
    if (len >= sizeof(g_last_log)) len = sizeof(g_last_log) - 1;
    memcpy(g_last_log, utf8, len);
    g_last_log[len] = '\0';
    g_log_calls++;
}

static int g_pass, g_fail;
#define CHECK(cond, name) do { \
    if (cond) { g_pass++; } \
    else { g_fail++; printf("FAIL %s (line %d)\n", name, __LINE__); } \
} while (0)

static BSChord chord(uint32_t code, uint32_t mods) {
    BSChord c = {code, mods};
    return c;
}

int main(void) {
    const uint32_t CMD = BS_MOD_CMD, SHIFT = BS_MOD_SHIFT,
                   OPT = BS_MOD_OPT, CTRL = BS_MOD_CTRL;

    /* Carbon 修饰位转换:四主位/右手变体/fn 与 caps lock 剥离 */
    CHECK(bs_carbon_mods_to_bs(0x0100) == CMD, "carbon cmd");
    CHECK(bs_carbon_mods_to_bs(0x0300) == (CMD | SHIFT), "carbon cmd+shift(⌘⇧3 实测 768)");
    CHECK(bs_carbon_mods_to_bs(0x1800) == (CTRL | OPT), "carbon ctrl+opt");
    CHECK(bs_carbon_mods_to_bs(0x21000) == CTRL, "fn 位剥离(fn+ctrl->ctrl,调度中心实测)");
    CHECK(bs_carbon_mods_to_bs(0x20100) == CMD, "fn 位剥离(fn+cmd->cmd,F5 实测)");
    CHECK(bs_carbon_mods_to_bs(0x20000) == 0, "fn+F11 -> 裸 F11 同拦");
    CHECK(bs_carbon_mods_to_bs(0x0400) == 0, "caps lock 剥离");
    CHECK(bs_carbon_mods_to_bs(0x2000) == SHIFT, "右 shift 并入");
    CHECK(bs_carbon_mods_to_bs(0x4000) == OPT, "右 option 并入");
    CHECK(bs_carbon_mods_to_bs(0x8000) == CTRL, "右 control 并入");
    CHECK(bs_carbon_mods_to_bs(0) == 0, "无修饰");

    /* 假实表:⌘⇧3 启用、⌘⇧4 已被用户禁用(不在表)、⌃⌥9 系统占用、
       fn+F11(转换后裸 F11) */
    BSChord fake[] = {
        chord(20, CMD | SHIFT),   /* ⌘⇧3 */
        chord(25, CTRL | OPT),    /* ⌃⌥9,手表无此条 */
        chord(103, 0),            /* F11 */
    };
    int fake_n = (int)(sizeof(fake) / sizeof(fake[0]));

    const char *hit;
    hit = bs_system_conflict_core(chord(20, CMD | SHIFT), fake, fake_n, true);
    CHECK(hit && strstr(hit, "系统截图"), "实表命中借手表人话名 ⌘⇧3");
    hit = bs_system_conflict_core(chord(21, CMD | SHIFT), fake, fake_n, true);
    CHECK(hit == NULL, "用户禁用 ⌘⇧4 后放行(实表取代手表)");
    hit = bs_system_conflict_core(chord(25, CTRL | OPT), fake, fake_n, true);
    CHECK(hit && strstr(hit, "系统快捷键") && strstr(hit, "9"),
          "手表外系统组合合成描述 ⌃⌥9");
    hit = bs_system_conflict_core(chord(103, 0), fake, fake_n, true);
    CHECK(hit && strstr(hit, "F11"), "裸 F11 被实表拦");
    hit = bs_system_conflict_core(chord(12, CMD), fake, fake_n, true);
    CHECK(hit && strstr(hit, "退出应用"), "⌘Q 应用菜单实表有效时仍拦");
    hit = bs_system_conflict_core(chord(4, CMD), NULL, 0, true);
    CHECK(hit && strstr(hit, "隐藏应用"), "⌘H 实表为空仍拦");
    hit = bs_system_conflict_core(chord(20, CMD | SHIFT), NULL, 0, true);
    CHECK(hit == NULL, "实表有效且空:系统组合全放行");

    /* 实表无效:手表整表兜底(旧行为不回退) */
    hit = bs_system_conflict_core(chord(21, CMD | SHIFT), NULL, 0, false);
    CHECK(hit && strstr(hit, "系统截图"), "兜底:⌘⇧4 手表拦");
    hit = bs_system_conflict_core(chord(49, CMD), NULL, 0, false);
    CHECK(hit && strstr(hit, "聚焦"), "兜底:⌘Space 手表拦");
    hit = bs_system_conflict_core(chord(25, CTRL | OPT), NULL, 0, false);
    CHECK(hit == NULL, "兜底:手表外组合放行(已知盲区,实表补)");

    /* 默认五件不被假实表误拦 */
    BSHotkeyTable t;
    bs_hotkeys_defaults(&t);
    bool clean = true;
    for (int i = 0; i < BS_ACTION_COUNT; i++)
        if (bs_system_conflict_core(t.chords[i], fake, fake_n, true))
            clean = false;
    CHECK(clean, "默认五件不撞假实表");

    /* 英文描述 */
    g_zh = false;
    hit = bs_system_conflict_core(chord(25, CTRL | OPT), fake, fake_n, true);
    CHECK(hit && strstr(hit, "System shortcut"), "英文合成描述");
    g_zh = true;

    /* 日志行格式:扫描条数可 grep */
    char line[192];
    bs_system_scan_log_line(line, sizeof(line), true, 234, 180, 171);
    CHECK(strstr(line, "hotkey system scan") && strstr(line, "total=234") &&
          strstr(line, "enabled=180") && strstr(line, "unique=171"),
          "日志行带 total/enabled/unique");
    bs_system_scan_log_line(line, sizeof(line), false, 0, 0, 0);
    CHECK(strstr(line, "ok=0") && strstr(line, "fallback=hand_table_full"),
          "失败日志行明示整表兜底");

    /* 公开入口 + bs_hotkey_set 集成:注入假实表(override 防刷新覆盖) */
    memcpy(g_sys_chords, fake, sizeof(fake));
    g_sys_count = fake_n;
    g_sys_total = 234;
    g_sys_test_override = true;
    CHECK(bs_chord_system_conflict(chord(21, CMD | SHIFT)) == NULL,
          "公开入口:禁用组合放行");
    BSHotkeyTable t2;
    bs_hotkeys_defaults(&t2);
    CHECK(bs_hotkey_set(&t2, BS_ACTION_OCR, chord(21, CMD | SHIFT)) == 0,
          "改键到已禁用 ⌘⇧4 成功");
    CHECK(bs_hotkey_set(&t2, BS_ACTION_OCR, chord(25, CTRL | OPT)) == 2,
          "改键到系统占用 ⌃⌥9 被拒(码 2)");
    CHECK(bs_hotkey_set(&t2, BS_ACTION_OCR, chord(12, CMD)) == 2,
          "改键到 ⌘Q 被拒(码 2)");
    g_sys_test_override = false;

#ifdef __APPLE__
    /* 真实扫描:CI macOS runner 上必须真读到系统表并记日志 */
    g_sys_count = -1;
    g_sys_last_attempt = 0;
    g_sys_logged_total = -1;
    g_sys_logged_enabled = -1;
    g_log_calls = 0;
    g_last_log[0] = '\0';
    (void)bs_chord_system_conflict(chord(20, CMD | SHIFT));
    CHECK(g_sys_total > 0, "真实扫描 total>0");
    CHECK(g_sys_count > 0, "真实扫描已启用去重条数>0");
    CHECK(g_log_calls >= 1 && strstr(g_last_log, "hotkey system scan") &&
          strstr(g_last_log, "total="), "真实扫描日志行已记");
    printf("real scan: total=%d unique_enabled=%d log=\"%s\"\n",
           g_sys_total, g_sys_count, g_last_log);
    /* 10 秒缓存:第二次调用不重扫不刷日志 */
    int calls_before = g_log_calls;
    (void)bs_chord_system_conflict(chord(21, CMD | SHIFT));
    CHECK(g_log_calls == calls_before, "缓存期内不重复记日志");
#else
    printf("SKIP real CopySymbolicHotKeys scan (non-macOS; CI macos runner covers it)\n");
#endif

    printf("%s %d/%d\n", g_fail ? "FAIL" : "PASS", g_pass, g_pass + g_fail);
    return g_fail ? 1 : 0;
}
