/* bs_hotkeys.c — 快捷键表/冲突/序列化纯逻辑。无平台依赖。
 *
 * 选 Carbon RegisterEventHotKey 而非 stark-blood 的理由(见 REPORT):
 * stark-blood 热键走 CGEventTap,需「辅助功能」授权,且绑定期间全系统按键
 * 要等程序回到 next 调用;Carbon 注册只需系统投递已注册组合,零授权。
 */
#define _POSIX_C_SOURCE 200809L
#include "bs_capture.h"
#include "bs_i18n.h"

#include <ctype.h>
#include <stdio.h>
#include <string.h>

/* macOS 虚拟键码(kVK_ANSI_*,HIToolbox Events.h 核对过 A/S/F/Return/Esc) */
typedef struct { uint32_t code; const char *name; const char *display; } BSKey;
static const BSKey kKeys[] = {
    {0,"a","A"},{1,"s","S"},{2,"d","D"},{3,"f","F"},{4,"h","H"},{5,"g","G"},
    {6,"z","Z"},{7,"x","X"},{8,"c","C"},{9,"v","V"},{11,"b","B"},{12,"q","Q"},
    {13,"w","W"},{14,"e","E"},{15,"r","R"},{16,"y","Y"},{17,"t","T"},
    {18,"1","1"},{19,"2","2"},{20,"3","3"},{21,"4","4"},{22,"6","6"},
    {23,"5","5"},{24,"=","="},{25,"9","9"},{26,"7","7"},{27,"-","-"},
    {28,"8","8"},{29,"0","0"},{30,"]","]"},{31,"o","O"},{32,"u","U"},
    {33,"[","["},{34,"i","I"},{35,"p","P"},{37,"l","L"},{38,"j","J"},
    {39,"'","'"},{40,"k","K"},{41,";",";"},{42,"\\","\\"},{43,",",","},
    {44,"/","/"},{45,"n","N"},{46,"m","M"},{47,".","."},{50,"`","`"},
    {96,"f5","F5"},{97,"f6","F6"},{98,"f7","F7"},{99,"f3","F3"},
    {100,"f8","F8"},{101,"f9","F9"},{103,"f11","F11"},{105,"f13","F13"},
    {106,"f16","F16"},{107,"f14","F14"},{109,"f10","F10"},{111,"f12","F12"},
    {113,"f15","F15"},{118,"f4","F4"},{120,"f2","F2"},{122,"f1","F1"},
    {79,"f18","F18"},{80,"f19","F19"},
};
#define BS_KEY_COUNT (sizeof(kKeys) / sizeof(kKeys[0]))

static const BSKey *key_by_code(uint32_t code) {
    for (size_t i = 0; i < BS_KEY_COUNT; i++)
        if (kKeys[i].code == code) return &kKeys[i];
    return NULL;
}
static bool is_function_key(uint32_t code) {
    const BSKey *k = key_by_code(code);
    return k && k->name[0] == 'f' && isdigit((unsigned char)k->name[1]);
}

/* 浮层/系统保留键:即使带修饰也拒绝(36 Return,48 Tab,49 Space,51 Delete,
   53 Esc,123-126 方向键) */
static bool is_reserved_key(uint32_t code) {
    return code == 36 || code == 48 || code == 49 || code == 51 ||
           code == 53 || (code >= 123 && code <= 126);
}

void bs_hotkeys_defaults(BSHotkeyTable *table) {
    /* ⌃⌥ + 助记字母:避开 ⌘⇧3/4/5 系统截图、⌃⌘Q 锁屏、⌘Space 聚焦等;
       ctrl+opt 组合系统基本不用,冲突面最小。A=框选,S=全屏(Screen),
       V=贴图(粘贴),T=OCR(Text),L=长截图(Long)。 */
    table->chords[BS_ACTION_CAPTURE_REGION]     = (BSChord){0,  BS_MOD_CTRL | BS_MOD_OPT};
    table->chords[BS_ACTION_CAPTURE_FULLSCREEN] = (BSChord){1,  BS_MOD_CTRL | BS_MOD_OPT};
    table->chords[BS_ACTION_PIN_CLIPBOARD]      = (BSChord){9,  BS_MOD_CTRL | BS_MOD_OPT};
    table->chords[BS_ACTION_OCR]                = (BSChord){17, BS_MOD_CTRL | BS_MOD_OPT};
    table->chords[BS_ACTION_LONG_CAPTURE]       = (BSChord){37, BS_MOD_CTRL | BS_MOD_OPT};
}
void bs_hotkeys_reset_defaults(BSHotkeyTable *table) { bs_hotkeys_defaults(table); }

bool bs_chord_equal(BSChord a, BSChord b) {
    return a.keycode == b.keycode && a.modifiers == b.modifiers;
}

const char *bs_chord_validate(BSChord chord) {
    bool zh = bs_lang_is_zh();
    if (chord.modifiers & ~(BS_MOD_CMD | BS_MOD_SHIFT | BS_MOD_OPT | BS_MOD_CTRL))
        return zh ? "未知修饰键" : "Unknown modifier key";
    if (is_reserved_key(chord.keycode))
        return zh ? "该键为浮层/系统保留键(Esc/回车/Tab/空格/删除/方向键)"
                  : "Reserved key (Esc/Return/Tab/Space/Delete/arrows)";
    if (!key_by_code(chord.keycode))
        return zh ? "未知键码" : "Unknown key code";
    if (chord.modifiers == 0 && !is_function_key(chord.keycode))
        return zh ? "字母/数字键须带至少一个修饰键(⌘/⌃/⌥/⇧),裸键只许 F1-F19"
                  : "Letter/number keys need a modifier (⌘/⌃/⌥/⇧); bare keys only F1-F19";
    return NULL;
}

typedef struct { BSChord chord; const char *zh; const char *en; } BSSystemChord;
static const BSSystemChord kSystemChords[] = {
    {{20, BS_MOD_CMD | BS_MOD_SHIFT}, "系统截图:全屏 ⌘⇧3", "System screenshot: full screen ⌘⇧3"},
    {{21, BS_MOD_CMD | BS_MOD_SHIFT}, "系统截图:框选 ⌘⇧4", "System screenshot: region ⌘⇧4"},
    {{23, BS_MOD_CMD | BS_MOD_SHIFT}, "系统截图:工具栏 ⌘⇧5", "System screenshot: toolbar ⌘⇧5"},
    {{22, BS_MOD_CMD | BS_MOD_SHIFT}, "系统截图:触控栏 ⌘⇧6", "System screenshot: Touch Bar ⌘⇧6"},
    {{53, BS_MOD_CMD | BS_MOD_OPT},   "强制退出 ⌘⌥Esc", "Force Quit ⌘⌥Esc"},
    {{12, BS_MOD_CTRL | BS_MOD_CMD},  "锁屏 ⌃⌘Q", "Lock Screen ⌃⌘Q"},
    {{48, BS_MOD_CMD},                "切换应用 ⌘Tab", "Switch apps ⌘Tab"},
    {{49, BS_MOD_CMD},                "聚焦搜索 ⌘Space", "Spotlight ⌘Space"},
    {{49, BS_MOD_CTRL},               "切换输入法 ⌃Space", "Switch input source ⌃Space"},
    {{2,  BS_MOD_CMD | BS_MOD_OPT},   "显示/隐藏程序坞 ⌘⌥D", "Show/hide Dock ⌘⌥D"},
    {{126, BS_MOD_CTRL},              "调度中心 ⌃↑", "Mission Control ⌃↑"},
    {{125, BS_MOD_CTRL},              "应用窗口 ⌃↓", "App windows ⌃↓"},
    {{123, BS_MOD_CTRL},              "切换桌面 ⌃←", "Switch desktop ⌃←"},
    {{124, BS_MOD_CTRL},              "切换桌面 ⌃→", "Switch desktop ⌃→"},
    {{103, 0},                        "显示桌面 F11", "Show desktop F11"},
    {{4,  BS_MOD_CMD},                "隐藏应用 ⌘H", "Hide app ⌘H"},
    {{12, BS_MOD_CMD},                "退出应用 ⌘Q", "Quit app ⌘Q"},
    {{13, BS_MOD_CMD},                "关闭窗口 ⌘W", "Close window ⌘W"},
    {{46, BS_MOD_CMD},                "最小化窗口 ⌘M", "Minimize window ⌘M"},
};
const char *bs_chord_system_conflict(BSChord chord) {
    for (size_t i = 0; i < sizeof(kSystemChords) / sizeof(kSystemChords[0]); i++)
        if (bs_chord_equal(chord, kSystemChords[i].chord))
            return bs_lang_is_zh() ? kSystemChords[i].zh : kSystemChords[i].en;
    return NULL;
}

int bs_hotkey_find_conflict(const BSHotkeyTable *table, int action, BSChord chord) {
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        if (i == action) continue;
        if (bs_chord_equal(table->chords[i], chord)) return i;
    }
    return -1;
}

int bs_hotkey_set(BSHotkeyTable *table, int action, BSChord chord) {
    if (action < 0 || action >= BS_ACTION_COUNT) return 3;
    if (bs_chord_validate(chord)) return 3;
    if (bs_chord_system_conflict(chord)) return 2;
    if (bs_hotkey_find_conflict(table, action, chord) >= 0) return 1;
    table->chords[action] = chord;
    return 0;
}

const char *bs_action_name(int action) {
    static const char *names_zh[BS_ACTION_COUNT] = {
        "框选截图", "全屏截图", "贴图(剪贴板)", "OCR 取字", "滚动截屏"
    };
    static const char *names_en[BS_ACTION_COUNT] = {
        "Region Capture", "Fullscreen", "Pin (Clipboard)", "OCR Text",
        "Scroll Capture"
    };
    if (action < 0 || action >= BS_ACTION_COUNT) return "?";
    return bs_lang_is_zh() ? names_zh[action] : names_en[action];
}
const char *bs_action_config_key(int action) {
    static const char *keys[BS_ACTION_COUNT] = {
        "capture_region", "capture_fullscreen", "pin_clipboard", "ocr", "long_capture"
    };
    return (action >= 0 && action < BS_ACTION_COUNT) ? keys[action] : "?";
}

static int format_chord(BSChord chord, char *buf, size_t len, bool display) {
    const BSKey *k = key_by_code(chord.keycode);
    if (!k || !buf || len == 0) return -1;
    char tmp[64] = {0};
    if (display) {
        if (chord.modifiers & BS_MOD_CTRL)  strcat(tmp, "⌃");
        if (chord.modifiers & BS_MOD_OPT)   strcat(tmp, "⌥");
        if (chord.modifiers & BS_MOD_SHIFT) strcat(tmp, "⇧");
        if (chord.modifiers & BS_MOD_CMD)   strcat(tmp, "⌘");
        strcat(tmp, k->display);
    } else {
        if (chord.modifiers & BS_MOD_CTRL)  strcat(tmp, "ctrl+");
        if (chord.modifiers & BS_MOD_OPT)   strcat(tmp, "opt+");
        if (chord.modifiers & BS_MOD_SHIFT) strcat(tmp, "shift+");
        if (chord.modifiers & BS_MOD_CMD)   strcat(tmp, "cmd+");
        strcat(tmp, k->name);
    }
    size_t n = strlen(tmp);
    if (n + 1 > len) return -1;
    memcpy(buf, tmp, n + 1);
    return (int)n;
}
int bs_chord_format_ascii(BSChord c, char *b, size_t l) { return format_chord(c, b, l, false); }
int bs_chord_format_display(BSChord c, char *b, size_t l) { return format_chord(c, b, l, true); }

bool bs_chord_parse(const char *text, BSChord *out) {
    if (!text || !*text || !out) return false;
    char buf[64];
    size_t n = strlen(text);
    if (n >= sizeof(buf)) return false;
    for (size_t i = 0; i <= n; i++) buf[i] = (char)tolower((unsigned char)text[i]);

    uint32_t mods = 0;
    const BSKey *found = NULL;
    char *save = NULL;
    for (char *tok = strtok_r(buf, "+", &save); tok;
         tok = strtok_r(NULL, "+", &save)) {
        while (*tok == ' ') tok++;
        char *end = tok + strlen(tok);
        while (end > tok && end[-1] == ' ') *--end = '\0';
        if (!strcmp(tok, "ctrl") || !strcmp(tok, "control")) mods |= BS_MOD_CTRL;
        else if (!strcmp(tok, "opt") || !strcmp(tok, "option") || !strcmp(tok, "alt")) mods |= BS_MOD_OPT;
        else if (!strcmp(tok, "shift")) mods |= BS_MOD_SHIFT;
        else if (!strcmp(tok, "cmd") || !strcmp(tok, "command") || !strcmp(tok, "meta")) mods |= BS_MOD_CMD;
        else {
            if (found) return false; /* 两个主键 */
            for (size_t i = 0; i < BS_KEY_COUNT; i++)
                if (!strcmp(tok, kKeys[i].name)) { found = &kKeys[i]; break; }
            if (!found) return false;
        }
    }
    if (!found) return false;
    out->keycode = found->code;
    out->modifiers = mods;
    return true;
}

int bs_hotkeys_serialize(const BSHotkeyTable *table, char *buf, size_t buf_len) {
    if (!buf || buf_len == 0) return -1;
    int off = snprintf(buf, buf_len, "{\"version\":1,\"hotkeys\":{");
    if (off < 0 || (size_t)off >= buf_len) return -1;
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        char chord[32];
        if (bs_chord_format_ascii(table->chords[i], chord, sizeof(chord)) < 0)
            return -1;
        int w = snprintf(buf + off, buf_len - off, "%s\"%s\":\"%s\"",
                         i ? "," : "", bs_action_config_key(i), chord);
        if (w < 0 || (size_t)(off + w) >= buf_len) return -1;
        off += w;
    }
    int w = snprintf(buf + off, buf_len - off, "}}\n");
    if (w < 0 || (size_t)(off + w) >= buf_len) return -1;
    return off + w;
}

int bs_hotkeys_parse(const char *text, BSHotkeyTable *table) {
    if (!text || !*text) return -1;
    int rejected = 0;
    /* 先收集再统一应用:允许配置文件里两个动作互换键位(逐个 set 会误报冲突) */
    BSChord pending[BS_ACTION_COUNT];
    bool has[BS_ACTION_COUNT] = {0};
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        char needle[64];
        snprintf(needle, sizeof(needle), "\"%s\"", bs_action_config_key(i));
        const char *p = strstr(text, needle);
        if (!p) continue; /* 缺失:保留现值(调用前 defaults) */
        p = strchr(p + strlen(needle), ':');
        if (!p) { rejected++; continue; }
        p++;
        while (*p == ' ' || *p == '\t') p++;
        if (*p != '"') { rejected++; continue; }
        p++;
        const char *q = strchr(p, '"');
        if (!q || q - p >= 48) { rejected++; continue; }
        char val[48];
        memcpy(val, p, q - p);
        val[q - p] = '\0';
        BSChord chord;
        if (!bs_chord_parse(val, &chord)) { rejected++; continue; }
        pending[i] = chord;
        has[i] = true;
    }
    BSHotkeyTable work = *table;
    for (int i = 0; i < BS_ACTION_COUNT; i++)
        if (has[i]) work.chords[i] = (BSChord){0xFFFFFFFFu, 0}; /* 哨兵:腾位 */
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        if (!has[i]) continue;
        if (bs_hotkey_set(&work, i, pending[i]) != 0) {
            work.chords[i] = table->chords[i]; /* 不合法/冲突:保留原值 */
            rejected++;
        }
    }
    *table = work;
    return rejected;
}
