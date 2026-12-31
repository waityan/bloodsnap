/* bs_i18n.h — BloodSnap 界面语言判定（2026-12-30 本地化）。
 * 规则：环境变量 BLOODSNAP_LANG=zh|en 强制（自验用）；否则系统
 * preferredLanguages 首项 zh* 显示中文，其他一律英文。判定结果
 * 进程内缓存（改系统语言重启生效）。日志保持英文/现状不走此层。 */
#ifndef BS_I18N_H
#define BS_I18N_H
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif
/* true=中文界面，false=英文界面。 */
bool bs_lang_is_zh(void);
/* Blood 主程序 FFI 入口（extern service App.is_zh）。 */
bool bs_app_is_zh(void);
#ifdef __cplusplus
}
#endif
#ifdef __OBJC__
#import <Foundation/Foundation.h>
/* ObjC 界面文案双语选择：BS_L(@"中文", @"English") */
#define BS_L(zh, en) (bs_lang_is_zh() ? (zh) : (en))
#endif
#endif
