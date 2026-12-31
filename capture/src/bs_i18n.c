/* bs_i18n.c — capture 独立模块版语言判定（纯 C，VM/Mac 均可编）。
 * app 内同名实现是 native/bs_i18n.m（读 NSLocale preferredLanguages）；
 * 本文件只供 capture 模块独立测试/静态库：BLOODSNAP_LANG=zh|en 强制，
 * 否则看 LC_ALL/LANG 是否 zh*，都没有默认中文（模块测试文案口径）。
 * bs_hotkeys.c 本体与 app/native 版逐字同版，勿在此分叉逻辑。 */
#include "bs_i18n.h"
#include <stdlib.h>
#include <string.h>

static bool starts_zh(const char *s) {
    return s && (strcmp(s, "zh") == 0 || strncmp(s, "zh-", 3) == 0 ||
                 strncmp(s, "zh_", 3) == 0 || strncmp(s, "zh.", 3) == 0);
}

bool bs_lang_is_zh(void) {
    static int cached = -1;
    if (cached >= 0) return cached == 1;
    const char *env = getenv("BLOODSNAP_LANG");
    if (env && env[0]) {
        cached = starts_zh(env) ? 1 : 0;
    } else {
        const char *loc = getenv("LC_ALL");
        if (!loc || !loc[0]) loc = getenv("LANG");
        cached = (!loc || !loc[0] || starts_zh(loc)) ? 1 : 0;
    }
    return cached == 1;
}
bool bs_app_is_zh(void) { return bs_lang_is_zh(); }
