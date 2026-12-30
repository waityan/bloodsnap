/* bs_i18n.m — 见 bs_i18n.h。 */
#import <Foundation/Foundation.h>
#include "bs_i18n.h"
#include <stdlib.h>
#include <string.h>

bool bs_lang_is_zh(void) {
    static int cached = -1;
    if (cached >= 0) return cached == 1;
    const char *env = getenv("BLOODSNAP_LANG");
    if (env && env[0]) {
        cached = (strcmp(env, "zh") == 0 ||
                  strncmp(env, "zh-", 3) == 0 ||
                  strncmp(env, "zh_", 3) == 0) ? 1 : 0;
        return cached == 1;
    }
    NSArray<NSString *> *langs = [NSLocale preferredLanguages];
    NSString *first = langs.count ? langs[0] : @"en";
    cached = [first.lowercaseString hasPrefix:@"zh"] ? 1 : 0;
    return cached == 1;
}
bool bs_app_is_zh(void) { return bs_lang_is_zh(); }
