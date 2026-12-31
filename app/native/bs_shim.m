/* bs_shim.m — 截图外壳 ObjC shim:Carbon 全局快捷键 / 框选浮层 /
 * ScreenCaptureKit 抓图 / 剪贴板与保存 / 快捷键录制设置窗 / 配置落盘。
 * 编译:clang -fobjc-arc -mmacosx-version-min=15.0
 *       -framework AppKit -framework Carbon -framework ScreenCaptureKit
 * 纪律:本文件任何函数被调用前不弹 TCC;只有 bs_capture_* 首次调用触发
 * 系统「屏幕录制」授权(用户最后一步)。快捷键注册零授权。
 */
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <QuartzCore/QuartzCore.h>
#import <ServiceManagement/ServiceManagement.h>
#import <ApplicationServices/ApplicationServices.h>
#include <mach/mach.h>
#include "bs_capture.h"
#include "bs_esc.h"
#include "bs_i18n.h"
#import "bs_transient.h"
#include "annotate.h"
#import "bs_opaque_button.h"
#include <malloc/malloc.h>
#include <string.h>
#include <unistd.h>

/* 集成层日志(bs_app.m)前置声明:浮层开关/拒绝原因都留一行。 */
extern void bs_app_log(const uint8_t *utf8, size_t len);
static void bs_shim_log(NSString *msg) {
    const char *s = msg.UTF8String;
    bs_app_log((const uint8_t *)s, strlen(s));
}

/* 动作收尾内存回收：大块缓冲（拼接画布/帧环/OCR 缩放图/PNG）释放后
   malloc 往往把页留在进程里，footprint 长期停在峰值（2026-12-30
   实测跟拍取消后 Malloc Large dirty 40MB + reclaimable 205MB 不回落）。
   异步 pressure relief 把空闲页还系统；只还已释放页，不碰在用内存。 */
void bs_mem_relief(const char *reason) {
    NSString *r = reason ? [NSString stringWithUTF8String:reason] : @"?";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        size_t returned = malloc_zone_pressure_relief(NULL, 0);
        bs_shim_log([NSString stringWithFormat:
            @"mem relief reason=%@ returned_bytes=%zu", r, returned]);
    });
}

/* ================= 空闲 trim（2026-12-31） =================
   动作收尾的 relief 只在关浮层/设置时跑；长空闲后 malloc 空闲页与
   冻结帧仍可能挂着 footprint。活动（热键注册/浮层开关/抓图/设置）
   刷新时间戳；空闲满阈值（默认 60s，BLOODSNAP_IDLE_TRIM_S 可调，
   自验用）主动释放冻结帧/缓存 + malloc pressure relief，日志记
   回收字节与活动监视器口径（phys_footprint）前后值。每段空闲只
   trim 一次，活动后重新计时；浮层开着不 trim。 */
static NSTimeInterval g_last_activity = 0;
static NSTimeInterval g_idle_trimmed_for = 0;
static dispatch_source_t g_idle_timer = NULL;
static void bs_idle_trim_now(double idle_s);

static double bs_idle_trim_threshold_s(void) {
    static double threshold = -1;
    if (threshold < 0) {
        const char *env = getenv("BLOODSNAP_IDLE_TRIM_S");
        threshold = env ? atof(env) : 60;
        if (threshold < 3) threshold = 3;
    }
    return threshold;
}

static void bs_activity_touch(void) {
    g_last_activity = [NSDate timeIntervalSinceReferenceDate];
    if (g_idle_timer) return;
    g_idle_timer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(
        g_idle_timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
        5 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(g_idle_timer, ^{
        double idle = [NSDate timeIntervalSinceReferenceDate]
            - g_last_activity;
        if (idle >= bs_idle_trim_threshold_s() &&
            g_idle_trimmed_for != g_last_activity) {
            g_idle_trimmed_for = g_last_activity;
            bs_idle_trim_now(idle);
        }
    });
    dispatch_resume(g_idle_timer);
    bs_shim_log([NSString stringWithFormat:
        @"idle trim armed threshold_s=%.0f", bs_idle_trim_threshold_s()]);
}

/* 活动监视器「内存」列口径：phys_footprint。 */
static double bs_footprint_mb(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO,
                  (task_info_t)&info, &count) != KERN_SUCCESS)
        return -1;
    return (double)info.phys_footprint / 1048576.0;
}

/* ================= 快捷键注册(Carbon) ================= */

static EventHotKeyRef g_hotkey_refs[BS_ACTION_COUNT];
static EventHandlerRef g_hotkey_handler = NULL;
static BSHotkeyCallback g_hotkey_cb = NULL;
static void *g_hotkey_ctx = NULL;

static uint32_t bs_mods_to_carbon(uint32_t mods) {
    uint32_t out = 0;
    if (mods & BS_MOD_CMD)   out |= cmdKey;
    if (mods & BS_MOD_SHIFT) out |= shiftKey;
    if (mods & BS_MOD_OPT)   out |= optionKey;
    if (mods & BS_MOD_CTRL)  out |= controlKey;
    return out;
}
static uint32_t ns_mods_to_bs(NSEventModifierFlags flags) {
    uint32_t out = 0;
    if (flags & NSEventModifierFlagCommand) out |= BS_MOD_CMD;
    if (flags & NSEventModifierFlagShift)   out |= BS_MOD_SHIFT;
    if (flags & NSEventModifierFlagOption)  out |= BS_MOD_OPT;
    if (flags & NSEventModifierFlagControl) out |= BS_MOD_CTRL;
    return out;
}

static OSStatus bs_hotkey_event_handler(EventHandlerCallRef next,
                                        EventRef event, void *user) {
    (void)next; (void)user;
    EventHotKeyID hot_id;
    OSStatus err = GetEventParameter(event, kEventParamDirectObject,
                                     typeEventHotKeyID, NULL,
                                     sizeof(hot_id), NULL, &hot_id);
    if (err == noErr && hot_id.signature == 'BSNP' &&
        hot_id.id >= 1 && hot_id.id <= BS_ACTION_COUNT && g_hotkey_cb) {
        g_hotkey_cb((int)hot_id.id - 1, g_hotkey_ctx);
    }
    return noErr;
}

int bs_hotkeys_register_all(const BSHotkeyTable *table,
                            BSHotkeyCallback cb, void *ctx,
                            int32_t *status_out) {
    bs_activity_touch();
    bs_hotkeys_unregister_all();
    g_hotkey_cb = cb;
    g_hotkey_ctx = ctx;
    if (!g_hotkey_handler) {
        EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
        InstallEventHandler(GetApplicationEventTarget(),
                            bs_hotkey_event_handler, 1, &spec, NULL,
                            &g_hotkey_handler);
    }
    int ok = 0;
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        EventHotKeyID hot_id = { 'BSNP', (UInt32)(i + 1) };
        OSStatus err = RegisterEventHotKey(
            table->chords[i].keycode,
            bs_mods_to_carbon(table->chords[i].modifiers),
            hot_id, GetApplicationEventTarget(), 0, &g_hotkey_refs[i]);
        if (status_out) status_out[i] = (int32_t)err;
        if (err == noErr) ok++;
        else g_hotkey_refs[i] = NULL;
    }
    return ok;
}

void bs_hotkeys_unregister_all(void) {
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        if (g_hotkey_refs[i]) {
            UnregisterEventHotKey(g_hotkey_refs[i]);
            g_hotkey_refs[i] = NULL;
        }
    }
}

/* ================= 配置持久化 ================= */

int bs_default_config_path(char *buf, size_t buf_len) {
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Application Support/BloodSnap/config.json"];
    const char *utf8 = path.UTF8String;
    size_t n = strlen(utf8);
    if (n + 1 > buf_len) return -1;
    memcpy(buf, utf8, n + 1);
    return (int)n;
}

int bs_hotkeys_load_config(const char *path, BSHotkeyTable *table) {
    bs_hotkeys_defaults(table);
    NSString *ns_path = [NSString stringWithUTF8String:path];
    if (![[NSFileManager defaultManager] fileExistsAtPath:ns_path]) return 1;
    NSError *err = nil;
    NSString *text = [NSString stringWithContentsOfFile:ns_path
                                               encoding:NSUTF8StringEncoding
                                                  error:&err];
    if (!text) return -1;
    return bs_hotkeys_parse(text.UTF8String, table);
}

/* 读现有 config.json 为可变字典;不存在/坏 JSON 返回空字典。 */
static NSMutableDictionary *bs_config_read_dict(NSString *ns_path) {
    NSData *data = [NSData dataWithContentsOfFile:ns_path];
    if (!data) return [NSMutableDictionary dictionary];
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0
                                               error:nil];
    if (![obj isKindOfClass:[NSDictionary class]])
        return [NSMutableDictionary dictionary];
    return [obj mutableCopy];
}
static BOOL bs_config_write_dict(NSString *ns_path, NSDictionary *dict) {
    NSError *err = nil;
    [[NSFileManager defaultManager]
        createDirectoryAtPath:[ns_path stringByDeletingLastPathComponent]
        withIntermediateDirectories:YES attributes:nil error:&err];
    if (err) return NO;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict
                        options:NSJSONWritingPrettyPrinted error:&err];
    if (!data) return NO;
    return [data writeToFile:ns_path atomically:YES];
}

int bs_hotkeys_save_config(const char *path, const BSHotkeyTable *table) {
    char json[512];
    if (bs_hotkeys_serialize(table, json, sizeof(json)) < 0) return -1;
    NSString *ns_path = [NSString stringWithUTF8String:path];
    /* 合并写回:保留 url_actions_enabled 等额外键,不因改键冲掉安全门 */
    NSMutableDictionary *dict = bs_config_read_dict(ns_path);
    id fresh = [NSJSONSerialization
        JSONObjectWithData:[[NSString stringWithUTF8String:json]
                               dataUsingEncoding:NSUTF8StringEncoding]
                   options:0 error:nil];
    if ([fresh isKindOfClass:[NSDictionary class]]) {
        dict[@"version"] = fresh[@"version"] ?: @1;
        dict[@"hotkeys"] = fresh[@"hotkeys"] ?: @{};
    } else {
        return -1;
    }
    return bs_config_write_dict(ns_path, dict) ? 0 : -1;
}

/* URL 动作安全门:默认关;每次调用重读配置,改完不用重启。 */
bool bs_url_actions_enabled(void) {
    char path[1024];
    if (bs_default_config_path(path, sizeof(path)) <= 0) return false;
    NSDictionary *dict = bs_config_read_dict(
        [NSString stringWithUTF8String:path]);
    id v = dict[@"url_actions_enabled"];
    return [v isKindOfClass:[NSNumber class]] && [v boolValue];
}
bool bs_url_actions_set_enabled(bool enabled) {
    char path[1024];
    if (bs_default_config_path(path, sizeof(path)) <= 0) return false;
    NSString *ns_path = [NSString stringWithUTF8String:path];
    NSMutableDictionary *dict = bs_config_read_dict(ns_path);
    dict[@"url_actions_enabled"] = @(enabled);
    if (!dict[@"version"]) dict[@"version"] = @1;
    return bs_config_write_dict(ns_path, dict);
}

/* ---- 通用/标注设置键（合并写回，旧 config 无键用默认值） ---- */
static NSDictionary *bs_config_dict(void) {
    char path[1024];
    if (bs_default_config_path(path, sizeof(path)) <= 0) return @{};
    return bs_config_read_dict([NSString stringWithUTF8String:path]);
}
static BOOL bs_config_set(NSString *key, id value) {
    char path[1024];
    if (bs_default_config_path(path, sizeof(path)) <= 0) return NO;
    NSString *ns_path = [NSString stringWithUTF8String:path];
    NSMutableDictionary *dict = bs_config_read_dict(ns_path);
    dict[key] = value;
    if (!dict[@"version"]) dict[@"version"] = @1;
    return bs_config_write_dict(ns_path, dict);
}
static BOOL bs_config_bool_default(NSString *key, BOOL dflt) {
    id v = bs_config_dict()[key];
    return [v isKindOfClass:[NSNumber class]] ? [v boolValue] : dflt;
}
static NSString *bs_config_save_dir(void) {
    id v = bs_config_dict()[@"save_dir"];
    if ([v isKindOfClass:[NSString class]] && [v length] > 0)
        return [v stringByExpandingTildeInPath];
    return [NSHomeDirectory()
        stringByAppendingPathComponent:@"Pictures/BloodSnap"];
}
static BOOL bs_config_save_format_jpg(void) {
    id v = bs_config_dict()[@"save_format"];
    return [v isKindOfClass:[NSString class]] &&
           [[(NSString *)v lowercaseString] isEqualToString:@"jpg"];
}
int bs_default_overlay_action(void) {
    id v = bs_config_dict()[@"default_action"];
    if ([v isKindOfClass:[NSString class]]) {
        if ([v isEqualToString:@"save"]) return BS_OVERLAY_SAVE;
        if ([v isEqualToString:@"pin"]) return BS_OVERLAY_PIN;
    }
    return BS_OVERLAY_COPY;
}
int bs_delay_seconds(void) {
    id v = bs_config_dict()[@"delay_seconds"];
    if ([v isKindOfClass:[NSNumber class]]) {
        int s = [(NSNumber *)v intValue];
        if (s == 3 || s == 5 || s == 10) return s;
    }
    return 3;
}
bool bs_delay_seconds_set(int seconds) {
    if (seconds != 3 && seconds != 5 && seconds != 10) return false;
    return bs_config_set(@"delay_seconds", @(seconds));
}
void bs_annotate_defaults(int *color_index, int *width_index, bool *filled) {
    NSDictionary *d = bs_config_dict();
    int ci = 0, wi = 1; bool f = false;
    id v = d[@"annotate_color_index"];
    if ([v isKindOfClass:[NSNumber class]]) ci = [(NSNumber *)v intValue];
    v = d[@"annotate_width_index"];
    if ([v isKindOfClass:[NSNumber class]]) wi = [(NSNumber *)v intValue];
    v = d[@"annotate_filled"];
    if ([v isKindOfClass:[NSNumber class]]) f = [(NSNumber *)v boolValue];
    if (ci < 0 || ci >= ANN_PALETTE_COUNT) ci = 0;
    if (wi < 0 || wi >= ANN_WIDTHS_COUNT) wi = 1;
    if (color_index) *color_index = ci;
    if (width_index) *width_index = wi;
    if (filled) *filled = f;
}

/* ================= 剪贴板 / 保存 ================= */

bool bs_png_copy_to_clipboard(const uint8_t *png, size_t png_len) {
    if (!png || png_len == 0) return false;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    NSData *data = [NSData dataWithBytes:png length:png_len];
    return [pb setData:data forType:NSPasteboardTypePNG];
}

/* PNG 字节按格式写进目录（shot-时间戳.png|.jpg，JPG 质量 0.85）。
   bs_png_save_to_file 与自验共用。 */
static BOOL bs_save_image_to_dir(const uint8_t *png, size_t png_len,
                                 NSString *dir, BOOL jpg,
                                 NSString **out_ns_path) {
    NSData *data = [NSData dataWithBytes:png length:png_len];
    NSString *ext = @"png";
    if (jpg) {
        NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:data];
        NSData *jpeg = rep ? [rep representationUsingType:
                                  NSBitmapImageFileTypeJPEG
                              properties:@{NSImageCompressionFactor: @0.85}]
                           : nil;
        if (!jpeg) return NO;
        data = jpeg;
        ext = @"jpg";
    }
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *base = [NSString stringWithFormat:@"shot-%@",
                      [fmt stringFromDate:[NSDate date]]];
    NSString *ns_path = [dir stringByAppendingPathComponent:
        [base stringByAppendingPathExtension:ext]];
    int suffix = 2;
    while ([[NSFileManager defaultManager] fileExistsAtPath:ns_path]) {
        ns_path = [dir stringByAppendingPathComponent:
            [NSString stringWithFormat:@"%@-%d.%@", base, suffix++, ext]];
    }
    NSError *err = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:&err];
    if (err) return NO;
    if (![data writeToFile:ns_path atomically:YES]) return NO;
    if (out_ns_path) *out_ns_path = ns_path;
    return YES;
}

bool bs_png_save_to_file(const uint8_t *png, size_t png_len, const char *path,
                         char *out_path, size_t out_path_len) {
    if (!png || png_len == 0) return false;
    NSString *ns_path = nil;
    if (path) {
        ns_path = [NSString stringWithUTF8String:path];
        NSError *err = nil;
        [[NSFileManager defaultManager]
            createDirectoryAtPath:[ns_path stringByDeletingLastPathComponent]
            withIntermediateDirectories:YES attributes:nil error:&err];
        if (err) return false;
        NSData *data = [NSData dataWithBytes:png length:png_len];
        if (![data writeToFile:ns_path atomically:YES]) return false;
    } else {
        /* 全部保存出口（框选/跟拍/标注/URL out=save）走 config
           save_dir + save_format。 */
        BOOL jpg = bs_config_save_format_jpg();
        if (!bs_save_image_to_dir(png, png_len, bs_config_save_dir(),
                                  jpg, &ns_path))
            return false;
        bs_shim_log([NSString stringWithFormat:
            @"save ok format=%@ path=%@", jpg ? @"jpg" : @"png", ns_path]);
    }
    if (out_path && out_path_len > 0) {
        const char *utf8 = ns_path.UTF8String;
        size_t n = strlen(utf8);
        if (n + 1 > out_path_len) return false;
        memcpy(out_path, utf8, n + 1);
    }
    return true;
}

bool bs_save_selftest_format(const uint8_t *png, size_t png_len,
                             const char *dir, bool jpg,
                             char *out_path, size_t out_path_len) {
    if (!png || png_len == 0 || !dir) return false;
    NSString *ns_path = nil;
    if (!bs_save_image_to_dir(png, png_len,
                              [NSString stringWithUTF8String:dir],
                              jpg, &ns_path))
        return false;
    NSData *data = [NSData dataWithContentsOfFile:ns_path];
    BOOL magic = NO;
    if (data.length > 4) {
        const uint8_t *b = data.bytes;
        magic = jpg ? (b[0] == 0xFF && b[1] == 0xD8)
                    : (b[0] == 0x89 && b[1] == 'P' && b[2] == 'N' &&
                       b[3] == 'G');
    }
    bs_shim_log([NSString stringWithFormat:
        @"selftest save_format %@ ok=%d bytes=%lu path=%@",
        jpg ? @"jpg" : @"png", magic, (unsigned long)data.length, ns_path]);
    if (out_path && out_path_len > 0) {
        const char *utf8 = ns_path.UTF8String;
        size_t n = strlen(utf8);
        if (n + 1 > out_path_len) return false;
        memcpy(out_path, utf8, n + 1);
    }
    return magic;
}

/* ================= 临时窗登记（bs_transient.h） =================
   只排除抓屏过程自身的 UI（框选浮层/toast/跟拍边框/跟拍工具条），
   面板/设置/标注/贴图/权限窗等普通窗必须能截进图。登记键为
   NSWindow.windowNumber，抓屏时与 SCWindow.windowID 硬对照，
   不靠中英标题匹配。 */

static NSMutableDictionary<NSNumber *, NSString *> *g_transient = nil;

void bs_transient_mark(NSWindow *window, NSString *role) {
    if (!window || !role) return;
    if (!g_transient) g_transient = [NSMutableDictionary dictionary];
    g_transient[@(window.windowNumber)] = role;
    window.identifier =
        [@"bloodsnap.transient." stringByAppendingString:role];
}
void bs_transient_unmark(NSWindow *window) {
    if (!window || !g_transient) return;
    [g_transient removeObjectForKey:@(window.windowNumber)];
}
BOOL bs_transient_is_marked(NSWindow *window) {
    return bs_transient_role(window) != nil;
}
NSString *bs_transient_role(NSWindow *window) {
    if (!window || !g_transient) return nil;
    return g_transient[@(window.windowNumber)];
}
NSDictionary<NSNumber *, NSString *> *bs_transient_snapshot(void) {
    if (!g_transient || g_transient.count == 0) return @{};
    /* 剔除已销毁窗的陈旧登记，防 windowNumber 复用误排除新窗。 */
    NSMutableSet<NSNumber *> *live = [NSMutableSet set];
    for (NSWindow *win in [NSApp windows])
        [live addObject:@(win.windowNumber)];
    for (NSNumber *num in [g_transient.allKeys copy])
        if (![live containsObject:num])
            [g_transient removeObjectForKey:num];
    return [g_transient copy];
}

SCContentFilter *bs_capture_filter(
        SCShareableContent *content, SCDisplay *display,
        NSDictionary<NSNumber *, NSString *> *snapshot,
        NSString *context, BOOL logEveryTime) {
    NSMutableArray<SCWindow *> *excluded = [NSMutableArray array];
    NSMutableArray<NSString *> *excludedRoles = [NSMutableArray array];
    NSMutableArray<NSString *> *keptTitles = [NSMutableArray array];
    pid_t pid = getpid();
    int keptOwn = 0;
    int excludedOffscreen = 0;
    for (SCWindow *w in content.windows) {
        if (w.owningApplication.processID != pid) continue;
        NSString *role = snapshot[@(w.windowID)];
        if (role) {
            [excluded addObject:w];
            [excludedRoles addObject:role];
        } else if (!w.isOnScreen) {
            /* 已关闭/隐藏的自家窗仍可能出现在 content.windows
               （如框选浮层关闭后立刻抓图）：离屏窗一律排除，防幽灵
               压暗层进图；屏幕上看不见的窗本就不该进截图。 */
            [excluded addObject:w];
            excludedOffscreen++;
        } else {
            keptOwn++;
            NSString *title = [w.title
                stringByReplacingOccurrencesOfString:@"\n"
                                          withString:@" "];
            if (title.length) [keptTitles addObject:title];
        }
    }
    SCContentFilter *filter = [[SCContentFilter alloc]
        initWithDisplay:display excludingWindows:excluded];
    /* 菜单栏显式入图（2026-12-31 用户「系统级的提示截图不了」）：
       includeMenuBar macOS 14.2+（本 app 最低 15.0，守卫仍写明）；
       通知横幅/Dock 本就在 display 过滤内。TCC/密码弹窗与锁屏是
       系统级排除，任何 filter 都拿不到（README 边界说明）。 */
    NSString *menuBarState = @"unavailable";
    if (@available(macOS 14.2, *)) {
        filter.includeMenuBar = YES;
        menuBarState = filter.includeMenuBar ? @"1" : @"0";
    }
    NSString *line = [NSString stringWithFormat:
        @"capture filter context=%@ excluded=[%@] "
        @"excluded_offscreen=%d kept_own=%d kept=[%@] "
        @"include_menu_bar=%@",
        context, [excludedRoles componentsJoinedByString:@","],
        excludedOffscreen, keptOwn,
        [keptTitles componentsJoinedByString:@","],
        menuBarState];
    if (logEveryTime) {
        bs_shim_log(line);
    } else {
        /* 滚动抓帧高频：同一排除/保留集合只记一行，变化再记。 */
        static NSString *lastScrollLine = nil;
        if (![line isEqualToString:lastScrollLine]) {
            lastScrollLine = [line copy];
            bs_shim_log(line);
        }
    }
    return filter;
}

/* ================= 冻结帧（2026-12-30 用户令） =================
   框选/OCR/滚动截屏选区触发瞬间先抓全屏冻结帧：浮层底图显示冻结
   画面（压暗层下），选区产物从冻结帧裁切不再二次抓屏，触发后画面
   再变也不影响产物。滚动截屏选区阶段冻结、开始跟拍后释放恢复实时。
   面板等普通窗在触发时可见则进冻结帧（与旧抓图入图行为一致，
   面板按钮路径先隐藏面板再派单的行为不变）。冻结帧用完即放：
   产物裁切后/取消/跟拍开始/15s 过期兜底四路释放，占用进日志。 */
static CGImageRef g_frozen_image = NULL;
static uint32_t g_frozen_display = 0;
static double g_frozen_scale = 1;
static NSDate *g_frozen_at = nil;
static BOOL g_frozen_pending = NO;
static int g_frozen_gen = 0;
static BOOL g_frozen_keep_for_product = NO;
static void bs_overlay_apply_frozen(void); /* 浮层段实现 */

static double bs_frozen_mb(CGImageRef img) {
    if (!img) return 0;
    return (double)CGImageGetWidth(img) * CGImageGetHeight(img) * 4
        / 1048576.0;
}
void bs_frozen_release(const char *reason) {
    if (!g_frozen_image && !g_frozen_pending) return;
    bs_shim_log([NSString stringWithFormat:
        @"frozen frame released reason=%s size=%zux%zu mb=%.1f pending=%d",
        reason ?: "?",
        g_frozen_image ? CGImageGetWidth(g_frozen_image) : 0,
        g_frozen_image ? CGImageGetHeight(g_frozen_image) : 0,
        bs_frozen_mb(g_frozen_image), g_frozen_pending]);
    if (g_frozen_image) CGImageRelease(g_frozen_image);
    g_frozen_image = NULL;
    g_frozen_at = nil;
    g_frozen_pending = NO;
    g_frozen_gen++; /* 在途冻结回调作废 */
    g_frozen_keep_for_product = NO;
}

static void bs_idle_trim_now(double idle_s) {
    if (bs_overlay_is_open()) {
        bs_shim_log(@"idle trim skipped reason=overlay_open");
        return;
    }
    double before = bs_footprint_mb();
    double frozen_mb = bs_frozen_mb(g_frozen_image);
    BOOL had_frozen = g_frozen_image != NULL || g_frozen_pending;
    if (had_frozen) bs_frozen_release("idle-trim");
    /* 同步 relief：日志里的 returned 与 footprint 后值同口径对照。 */
    size_t returned = malloc_zone_pressure_relief(NULL, 0);
    double after = bs_footprint_mb();
    bs_shim_log([NSString stringWithFormat:
        @"idle trim idle_s=%.0f footprint_before_mb=%.1f "
        @"footprint_after_mb=%.1f relief_returned_bytes=%zu "
        @"frozen_released=%d frozen_mb=%.1f",
        idle_s, before, after, returned, had_frozen, frozen_mb]);
    /* relief 还页可能异步落账，2s 后再报一口径供活动监视器对照。 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        bs_shim_log([NSString stringWithFormat:
            @"idle trim settle footprint_mb=%.1f",
            bs_footprint_mb()]);
    });
}

/* ================= ScreenCaptureKit 抓图 ================= */

typedef void (^BSImageCallback)(CGImageRef image, NSString *error);
static void bs_capture_display_image(uint32_t display_id, BSRect rect_points,
                                     double scale, NSString *context,
                                     BSImageCallback cb) {
    /* 登记快照在调用线程（主线程）取，回调队列只读快照。 */
    NSDictionary<NSNumber *, NSString *> *snapshot =
        bs_transient_snapshot();
    [SCShareableContent getShareableContentWithCompletionHandler:
        ^(SCShareableContent *content, NSError *error) {
        if (error || !content) {
            NSString *msg = error.localizedDescription ?:
                BS_L(@"无可共享内容", @"No shareable content");
            dispatch_async(dispatch_get_main_queue(), ^{ cb(NULL, msg); });
            return;
        }
        SCDisplay *display = nil;
        for (SCDisplay *d in content.displays)
            if (d.displayID == display_id) { display = d; break; }
        if (!display) display = content.displays.firstObject;
        if (!display) {
            dispatch_async(dispatch_get_main_queue(), ^{
                cb(NULL, BS_L(@"找不到显示器", @"Display not found"));
            });
            return;
        }
        /* 只排除临时窗（框选浮层/toast/跟拍边框/工具条）；
           面板/设置/标注/贴图/权限窗等普通窗保留进图。 */
        SCContentFilter *filter = bs_capture_filter(
            content, display, snapshot, context, YES);
        SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
        BSIntRect px = bs_rect_to_pixels(rect_points, scale);
        config.sourceRect = CGRectMake(rect_points.x, rect_points.y,
                                       rect_points.w, rect_points.h);
        config.width = (size_t)px.w;
        config.height = (size_t)px.h;
        config.showsCursor = NO;
        [SCScreenshotManager captureImageWithFilter:filter
                                      configuration:config
                                  completionHandler:
            ^(CGImageRef image, NSError *cap_error) {
            /* image 归回调方所有（retain 后交主队列，回调内 release） */
            CGImageRef kept = image ? CGImageRetain(image) : NULL;
            NSString *msg = image ? nil
                : (cap_error.localizedDescription ?:
                   BS_L(@"抓图失败", @"Capture failed"));
            dispatch_async(dispatch_get_main_queue(), ^{
                cb(kept, msg);
                if (kept) CGImageRelease(kept);
            });
        }];
    }];
}

static void bs_capture_display_rect(uint32_t display_id, BSRect rect_points,
                                    double scale, NSString *context,
                                    BSCaptureCallback cb, void *ctx) {
    bs_capture_display_image(display_id, rect_points, scale, context,
        ^(CGImageRef image, NSString *error) {
        NSData *png = nil;
        NSString *msg = error;
        if (image) {
            NSBitmapImageRep *rep =
                [[NSBitmapImageRep alloc] initWithCGImage:image];
            png = [rep representationUsingType:NSBitmapImageFileTypePNG
                                    properties:@{}];
            if (!png) msg = BS_L(@"PNG 编码失败", @"PNG encoding failed");
        }
        if (png) cb(png.bytes, png.length, NULL, ctx);
        else cb(NULL, 0, msg.UTF8String, ctx);
    });
}

/* 选区产物优先从冻结帧裁切（触发瞬间画面）；冻结帧在途时短等
   （用户极快确认/系统慢），超时或无冻结帧才实时抓屏兜底。 */
static void bs_capture_rect_png_retry(uint32_t display_id, BSRect rect_points,
                                      double scale, BSCaptureCallback cb,
                                      void *ctx, int retries_left) {
    BOOL frozen_fresh = g_frozen_image && g_frozen_display == display_id &&
        g_frozen_at && -[g_frozen_at timeIntervalSinceNow] < 15;
    if (frozen_fresh) {
        BSIntRect px = bs_rect_to_pixels(rect_points, g_frozen_scale);
        CGRect crop = CGRectMake(px.x, px.y, px.w, px.h);
        crop = CGRectIntersection(crop, CGRectMake(0, 0,
            CGImageGetWidth(g_frozen_image),
            CGImageGetHeight(g_frozen_image)));
        CGImageRef sub = CGRectIsEmpty(crop) ? NULL
            : CGImageCreateWithImageInRect(g_frozen_image, crop);
        NSData *png = nil;
        if (sub) {
            NSBitmapImageRep *rep =
                [[NSBitmapImageRep alloc] initWithCGImage:sub];
            png = [rep representationUsingType:NSBitmapImageFileTypePNG
                                    properties:@{}];
            CGImageRelease(sub);
        }
        bs_shim_log([NSString stringWithFormat:
            @"capture from frozen frame crop=%.0f,%.0f %.0fx%.0f "
            @"frozen_age_ms=%.0f frozen_mb=%.1f png_bytes=%lu",
            crop.origin.x, crop.origin.y, crop.size.width,
            crop.size.height,
            -[g_frozen_at timeIntervalSinceNow] * 1000,
            bs_frozen_mb(g_frozen_image),
            (unsigned long)png.length]);
        /* 浮层还开着时冻结帧继续作底图（诊断/二次确认），
           浮层关闭路径负责释放；已关则裁切完即放。 */
        if (!bs_overlay_is_open())
            bs_frozen_release("product-cropped");
        if (png) { cb(png.bytes, png.length, NULL, ctx); return; }
        bs_shim_log(@"frozen crop failed, fallback live capture");
    } else if (g_frozen_pending && g_frozen_display == display_id &&
               retries_left > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     50 * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            bs_capture_rect_png_retry(display_id, rect_points, scale,
                                      cb, ctx, retries_left - 1);
        });
        return;
    }
    bs_capture_display_rect(display_id, rect_points, scale, @"rect", cb, ctx);
}
void bs_capture_rect_png(uint32_t display_id, BSRect rect_points, double scale,
                         BSCaptureCallback cb, void *ctx) {
    bs_activity_touch();
    bs_capture_rect_png_retry(display_id, rect_points, scale, cb, ctx, 20);
}

static NSScreen *bs_screen_under_mouse(void) {
    NSPoint mouse = [NSEvent mouseLocation];
    for (NSScreen *screen in [NSScreen screens])
        if (NSPointInRect(mouse, screen.frame)) return screen;
    return [NSScreen mainScreen];
}
static uint32_t bs_display_id_of_screen(NSScreen *screen) {
    return [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

void bs_capture_fullscreen_png(BSCaptureCallback cb, void *ctx) {
    bs_activity_touch();
    NSScreen *screen = bs_screen_under_mouse();
    BSRect rect = {0, 0, screen.frame.size.width, screen.frame.size.height};
    bs_capture_display_rect(bs_display_id_of_screen(screen), rect,
                            screen.backingScaleFactor, @"fullscreen",
                            cb, ctx);
}

/* ================= 框选浮层 ================= */

@class BSOverlayView;
static NSPanel *g_overlay_panel = nil;
static BSOverlayView *g_overlay_view = nil;
static BSOverlayCallback g_overlay_cb = NULL;
static void *g_overlay_ctx = NULL;
static uint32_t g_overlay_display_id = 0;
static double g_overlay_scale = 1;

@interface BSOverlayView : NSView
@property (nonatomic) BSRect selection;      /* 显示器内点坐标,左上原点 */
@property (nonatomic) BOOL hasSelection;
@property (nonatomic) BSRect hoverWindow;    /* 悬停高亮框(无选区时):元素级优先,整窗回退 */
@property (nonatomic) BOOL hasHoverWindow;
@property (nonatomic) BOOL hoverIsElement;   /* YES=AX 元素框 NO=整窗框 */
@property (nonatomic, copy) NSString *hoverRole; /* AX role(元素级时) */
@property (nonatomic, strong) NSMutableArray<NSButton *> *toolbar;
@property (nonatomic) int overlayMode; /* BS_OVERLAY_MODE_*：回车/双击直达出口 */
- (instancetype)initWithFrame:(NSRect)frame mode:(int)mode;
/* 回车直达（Return/小键盘 Enter 共用）：OCR 模式直接 BS_OVERLAY_OCR
   识别到剪贴板，不依赖默认动作设置；滚动模式进跟拍；普通走默认动作。
   via 只进日志（keyEquivalent/keyDown/panel），防重复出口在
   finishWithAction 已有 already_closed 守卫。 */
- (void)enterFinishWithKeyCode:(unsigned short)keyCode via:(const char *)via;
/* 贴边吸附:浮层打开时收集目标边(屏幕/可见区/窗口边) */
- (void)collectSnapTargetsForScreen:(NSScreen *)screen;
/* 离屏证据:在选区左/上边显示吸附参考线 */
- (void)showEvidenceSnapLines;
/* 图层化渲染（内存优化）：冻结帧底图 + 压暗/边框/手柄/参考线
   全走 CALayer，不再 drawRect 全屏 backing（旧版浮层关后 IOSurface
   43MB 长期不回落，2026-12-30 实测）。状态变更后调 refreshOverlay。 */
- (void)refreshOverlay;
- (void)setFrozenImage:(CGImageRef)image scale:(double)scale;
@end

/* 吸附目标种类(日志/参考线用) */
enum { BS_SNAP_SCREEN = 0, BS_SNAP_VISIBLE = 1, BS_SNAP_WINDOW = 2 };
#define BS_SNAP_THRESHOLD 8.0
#define BS_SNAP_MAX_TARGETS 1024

@implementation BSOverlayView {
    NSPoint _dragStartView;   /* 视图坐标(左下原点) */
    BSRect _dragStartSel;
    int _dragHandle;          /* -2=新建选区,-1=无,>=0 手柄/移动 */
    BOOL _dragMoved;
    /* 贴边吸附目标边(显示器内点坐标):竖线 x / 横线 y + 种类 */
    double _snapX[BS_SNAP_MAX_TARGETS];
    int _snapXKind[BS_SNAP_MAX_TARGETS];
    int _snapXCount;
    double _snapY[BS_SNAP_MAX_TARGETS];
    int _snapYKind[BS_SNAP_MAX_TARGETS];
    int _snapYCount;
    /* 当前吸附参考线(每轴至多两条:起/终边或左/右) */
    double _lineX[2]; int _lineXKind[2]; BOOL _lineXOn[2];
    double _lineY[2]; int _lineYKind[2]; BOOL _lineYOn[2];
    BSPoint _dragStartDisplay; /* 新建选区起点(已吸附) */
    BOOL _startSnapXOn; int _startSnapXKind;
    BOOL _startSnapYOn; int _startSnapYKind;
    /* 图层树：冻结帧/压暗四块/悬停/选区边框/八手柄/吸附线 */
    CALayer *_frozenLayer;
    CALayer *_dimLayers[4];
    CALayer *_hoverLayer;
    CALayer *_borderLayer;
    CALayer *_handleLayers[8];
    CALayer *_snapLayers[4];
    NSTextField *_sizeLabel;
    NSTextField *_hintLabel;
    /* AX 元素悬停节流/缓存:点在已命中元素框内不重复 IPC 查询 */
    NSTimeInterval _axLastQueryAt;
    BSPoint _axLastPoint;
    BSRect _axCachedRect;
    BOOL _axCachedValid;
    NSString *_axCachedRole;
    NSString *_hoverLogKey;
}

- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isFlipped { return NO; }

/* 视图点 -> 显示器左上原点点 */
- (BSPoint)toDisplayPoint:(NSPoint)p {
    return (BSPoint){ p.x, self.bounds.size.height - p.y };
}
- (NSRect)viewRectFromDisplay:(BSRect)r {
    return NSMakeRect(r.x, self.bounds.size.height - r.y - r.h, r.w, r.h);
}
- (BSRect)displayBounds {
    return (BSRect){0, 0, self.bounds.size.width, self.bounds.size.height};
}

- (instancetype)initWithFrame:(NSRect)frame mode:(int)mode {
    if ((self = [super initWithFrame:frame])) {
        _overlayMode = mode;
        _dragHandle = -1;
        self.wantsLayer = YES;
        self.layer.backgroundColor = [NSColor clearColor].CGColor;
        /* 冻结帧底图：contents 直用 SCK 的 IOSurface 图，不拷贝 */
        _frozenLayer = [CALayer layer];
        _frozenLayer.frame = self.bounds;
        _frozenLayer.contentsGravity = kCAGravityResize;
        _frozenLayer.zPosition = 0;
        [self.layer addSublayer:_frozenLayer];
        /* 压暗四块（选区外）：纯色层无 backing surface */
        for (int i = 0; i < 4; i++) {
            _dimLayers[i] = [CALayer layer];
            _dimLayers[i].backgroundColor =
                [NSColor colorWithWhite:0 alpha:0.35].CGColor;
            _dimLayers[i].zPosition = 1;
            [self.layer addSublayer:_dimLayers[i]];
        }
        _hoverLayer = [CALayer layer];
        _hoverLayer.backgroundColor =
            [NSColor colorWithWhite:1 alpha:0.12].CGColor;
        _hoverLayer.borderColor = [NSColor systemBlueColor].CGColor;
        _hoverLayer.borderWidth = 2;
        _hoverLayer.zPosition = 2;
        _hoverLayer.hidden = YES;
        [self.layer addSublayer:_hoverLayer];
        _borderLayer = [CALayer layer];
        _borderLayer.borderColor = [NSColor systemBlueColor].CGColor;
        _borderLayer.borderWidth = 1.5;
        _borderLayer.zPosition = 3;
        _borderLayer.hidden = YES;
        [self.layer addSublayer:_borderLayer];
        for (int i = 0; i < 8; i++) {
            _handleLayers[i] = [CALayer layer];
            _handleLayers[i].backgroundColor = [NSColor whiteColor].CGColor;
            _handleLayers[i].borderColor =
                [NSColor systemBlueColor].CGColor;
            _handleLayers[i].borderWidth = 1;
            _handleLayers[i].zPosition = 3;
            _handleLayers[i].hidden = YES;
            [self.layer addSublayer:_handleLayers[i]];
        }
        for (int i = 0; i < 4; i++) {
            _snapLayers[i] = [CALayer layer];
            _snapLayers[i].backgroundColor =
                [NSColor colorWithSRGBRed:1 green:0.15 blue:0.55
                                    alpha:1].CGColor;
            _snapLayers[i].zPosition = 3;
            _snapLayers[i].hidden = YES;
            [self.layer addSublayer:_snapLayers[i]];
        }
        /* 尺寸提示（实色黑底白字，与旧 drawRect 同款） */
        _sizeLabel = [NSTextField labelWithString:@""];
        _sizeLabel.font = [NSFont monospacedDigitSystemFontOfSize:12
            weight:NSFontWeightMedium];
        _sizeLabel.textColor = [NSColor whiteColor];
        _sizeLabel.drawsBackground = YES;
        _sizeLabel.backgroundColor = [NSColor blackColor];
        _sizeLabel.alignment = NSTextAlignmentCenter;
        _sizeLabel.wantsLayer = YES;
        _sizeLabel.layer.zPosition = 4;
        _sizeLabel.hidden = YES;
        [self addSubview:_sizeLabel];
        /* 贴边提示（实色小条，左上角） */
        _hintLabel = [NSTextField labelWithString:
            mode == BS_OVERLAY_MODE_OCR
                ? BS_L(@"选好区域按回车识别到剪贴板 · Esc 取消",
                       @"Select a region, press Return to OCR to clipboard · Esc cancels")
                : BS_L(@"拖拽贴边吸附 · 按住 Option 临时禁用",
                       @"Edges snap while dragging · Hold Option to disable")];
        _hintLabel.font = [NSFont systemFontOfSize:12];
        _hintLabel.textColor = [NSColor whiteColor];
        _hintLabel.drawsBackground = YES;
        _hintLabel.backgroundColor = [NSColor blackColor];
        _hintLabel.alignment = NSTextAlignmentCenter;
        _hintLabel.wantsLayer = YES;
        _hintLabel.layer.zPosition = 4;
        _hintLabel.layer.cornerRadius = 6;
        _hintLabel.layer.masksToBounds = YES;
        [self addSubview:_hintLabel];
        self.toolbar = [NSMutableArray array];
        /* 左右顺序（2026-12-30 用户定）：取消在最左、复制（主按钮）
           在最右；回车=复制逻辑不变。 */
        /* OCR 模式只留一个主按钮「复制文字」（2026-12-31 用户定）：
           回车/双击同效，Esc 取消；普通/滚动模式工具条不变。 */
        NSArray<NSString *> *titles = mode == BS_OVERLAY_MODE_OCR
            ? @[BS_L(@"复制文字", @"Copy Text")]
            : @[BS_L(@"取消", @"Cancel"), BS_L(@"滚动截屏", @"Scroll Capture"),
                @"OCR", BS_L(@"标注", @"Annotate"), BS_L(@"贴图", @"Pin"),
                BS_L(@"保存", @"Save"), BS_L(@"复制", @"Copy")];
        int actions[] = {BS_OVERLAY_CANCEL, BS_OVERLAY_LONG, BS_OVERLAY_OCR,
                         BS_OVERLAY_ANNOTATE, BS_OVERLAY_PIN, BS_OVERLAY_SAVE,
                         BS_OVERLAY_COPY};
        int ocr_actions[] = {BS_OVERLAY_OCR};
        int *mode_actions = mode == BS_OVERLAY_MODE_OCR ? ocr_actions
                                                        : actions;
        for (NSUInteger i = 0; i < titles.count; i++) {
            BSOpaqueButton *btn = [BSOpaqueButton
                buttonWithFrame:NSMakeRect(0, 0, 64, 28)
                          title:titles[i] target:self
                         action:@selector(toolbarClicked:)];
            btn.font = [NSFont systemFontOfSize:12];
            /* 工具条按钮不抢键盘焦点：选区确认后回车必须直达浮层
               keyDown=复制，不被按钮焦点吞掉或误触发其他按钮。 */
            btn.refusesFirstResponder = YES;
            /* 主按钮=回车直达出口：OCR 模式亮 OCR、滚动模式亮滚动截屏、
               普通模式亮默认动作设置，用户一眼知道回车会做什么。 */
            int primary = mode == BS_OVERLAY_MODE_OCR ? BS_OVERLAY_OCR
                        : mode == BS_OVERLAY_MODE_SCROLL ? BS_OVERLAY_LONG
                        : bs_default_overlay_action();
            if (mode_actions[i] == primary) btn.bsPrimary = YES;
            btn.tag = mode_actions[i];
            btn.hidden = YES;
            btn.wantsLayer = YES;
            btn.layer.zPosition = 5;
            [self addSubview:btn];
            [self.toolbar addObject:btn];
        }
        [self refreshOverlay];
    }
    return self;
}

- (void)setFrozenImage:(CGImageRef)image scale:(double)scale {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _frozenLayer.contents = (__bridge id)image;
    _frozenLayer.contentsScale = scale;
    _frozenLayer.frame = self.bounds;
    [CATransaction commit];
}

/* 按当前状态摆图层（替代旧 drawRect 全屏重绘） */
- (void)refreshOverlay {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    NSRect b = self.bounds;
    _frozenLayer.frame = b;
    BOOL hasSel = self.hasSelection && bs_rect_is_valid(self.selection);
    NSRect sel = hasSel ? [self viewRectFromDisplay:self.selection]
                        : NSZeroRect;
    if (hasSel) {
        /* 压暗 = 选区外四块：下/上/左/右（视图左下原点） */
        _dimLayers[0].frame = NSMakeRect(0, 0, b.size.width, sel.origin.y);
        _dimLayers[1].frame = NSMakeRect(0, NSMaxY(sel), b.size.width,
                                         b.size.height - NSMaxY(sel));
        _dimLayers[2].frame = NSMakeRect(0, sel.origin.y, sel.origin.x,
                                         sel.size.height);
        _dimLayers[3].frame = NSMakeRect(NSMaxX(sel), sel.origin.y,
                                         b.size.width - NSMaxX(sel),
                                         sel.size.height);
    } else {
        _dimLayers[0].frame = b;
        for (int i = 1; i < 4; i++) _dimLayers[i].frame = NSZeroRect;
    }
    _hoverLayer.hidden = hasSel || !self.hasHoverWindow;
    if (!_hoverLayer.hidden) {
        _hoverLayer.frame = NSInsetRect(
            [self viewRectFromDisplay:self.hoverWindow], 1, 1);
        /* 元素级青绿、整窗蓝:一眼分清当前单击会选什么。 */
        _hoverLayer.borderColor = (self.hoverIsElement
            ? [NSColor systemTealColor] : [NSColor systemBlueColor]).CGColor;
    }
    _borderLayer.hidden = !hasSel;
    if (hasSel) _borderLayer.frame = NSInsetRect(sel, 0.5, 0.5);
    CGFloat xs[3] = {sel.origin.x, sel.origin.x + sel.size.width / 2,
                     sel.origin.x + sel.size.width};
    CGFloat ys[3] = {sel.origin.y, sel.origin.y + sel.size.height / 2,
                     sel.origin.y + sel.size.height};
    int hi = 0;
    for (int row = 0; row < 3; row++)
        for (int col = 0; col < 3; col++) {
            if (row == 1 && col == 1) continue;
            _handleLayers[hi].hidden = !hasSel;
            if (hasSel)
                _handleLayers[hi].frame =
                    NSMakeRect(xs[col] - 4, ys[row] - 4, 8, 8);
            hi++;
        }
    for (int i = 0; i < 2; i++) {
        _snapLayers[i].hidden = !_lineXOn[i];
        if (_lineXOn[i])
            _snapLayers[i].frame =
                NSMakeRect(_lineX[i] - 0.5, 0, 1, b.size.height);
        _snapLayers[2 + i].hidden = !_lineYOn[i];
        if (_lineYOn[i])
            _snapLayers[2 + i].frame = NSMakeRect(
                0, b.size.height - _lineY[i] - 0.5, b.size.width, 1);
    }
    _sizeLabel.hidden = !hasSel;
    if (hasSel) {
        BSIntRect px = bs_rect_to_pixels(self.selection, g_overlay_scale);
        _sizeLabel.stringValue =
            [NSString stringWithFormat:@"%d × %d px", px.w, px.h];
        NSSize size = [_sizeLabel sizeThatFits:NSMakeSize(400, 30)];
        size.width += 8;
        size.height = MAX(size.height, 18);
        CGFloat ly = sel.origin.y + sel.size.height + 6;
        if (ly + size.height > b.size.height - 4)
            ly = sel.origin.y + sel.size.height - size.height - 6;
        _sizeLabel.frame = NSMakeRect(sel.origin.x + 2, ly,
                                      size.width, size.height);
    }
    NSSize hintSize = [_hintLabel sizeThatFits:NSMakeSize(600, 30)];
    _hintLabel.frame = NSMakeRect(12,
        b.size.height - hintSize.height - 24,
        hintSize.width + 20, hintSize.height + 12);
    [CATransaction commit];
}


/* ===== 贴边吸附（2026-12-30 用户令「截图的时候，要能自动贴边」）=====
   拖拽新建选区（起/终点）+ 八手柄微调（动边）+ 框内移动（任一边）
   在 8pt 内吸附到：屏幕四边、visibleFrame 四边、其他窗口四边
   （含本 app 普通窗如操作面板——截面板贴边正是要吸它；排除本 app
   临时窗与桌面元素）。命中画实色参考线贯穿浮层；按住 Option
   临时禁用；方向键微移不吸附（精确移动）；悬停整窗/单击选整窗不变。 */
- (void)addSnapX:(double)v kind:(int)kind {
    if (v < 0 || v > self.bounds.size.width) return;
    for (int i = 0; i < _snapXCount; i++)
        if (_snapX[i] == v) return;
    if (_snapXCount >= BS_SNAP_MAX_TARGETS) return;
    _snapX[_snapXCount] = v;
    _snapXKind[_snapXCount] = kind;
    _snapXCount++;
}
- (void)addSnapY:(double)v kind:(int)kind {
    if (v < 0 || v > self.bounds.size.height) return;
    for (int i = 0; i < _snapYCount; i++)
        if (_snapY[i] == v) return;
    if (_snapYCount >= BS_SNAP_MAX_TARGETS) return;
    _snapY[_snapYCount] = v;
    _snapYKind[_snapYCount] = kind;
    _snapYCount++;
}
- (void)collectSnapTargetsForScreen:(NSScreen *)screen {
    _snapXCount = 0;
    _snapYCount = 0;
    CGFloat W = self.bounds.size.width, H = self.bounds.size.height;
    [self addSnapX:0 kind:BS_SNAP_SCREEN];
    [self addSnapX:W kind:BS_SNAP_SCREEN];
    [self addSnapY:0 kind:BS_SNAP_SCREEN];
    [self addSnapY:H kind:BS_SNAP_SCREEN];
    NSRect vis = screen.visibleFrame, frame = screen.frame;
    [self addSnapX:vis.origin.x - frame.origin.x kind:BS_SNAP_VISIBLE];
    [self addSnapX:NSMaxX(vis) - frame.origin.x kind:BS_SNAP_VISIBLE];
    [self addSnapY:H - (NSMaxY(vis) - frame.origin.y)
              kind:BS_SNAP_VISIBLE];
    [self addSnapY:H - (vis.origin.y - frame.origin.y)
              kind:BS_SNAP_VISIBLE];
    CGRect disp = CGDisplayBounds(g_overlay_display_id);
    NSDictionary<NSNumber *, NSString *> *transient =
        bs_transient_snapshot();
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly |
        kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (!list) return;
    for (NSDictionary *info in (__bridge NSArray *)list) {
        if ([info[(id)kCGWindowLayer] intValue] != 0) continue;
        if ([info[(id)kCGWindowAlpha] doubleValue] <= 0) continue;
        /* 本 app 临时窗（浮层自身/toast/跟拍）不作吸附目标 */
        NSNumber *num = info[(id)kCGWindowNumber];
        if (num && transient[num]) continue;
        CGRect b;
        if (!CGRectMakeWithDictionaryRepresentation(
                (__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &b))
            continue;
        if (b.size.width < 20 || b.size.height < 20) continue;
        if (b.size.width > disp.size.width * 0.99 &&
            b.size.height > disp.size.height * 0.99) continue;
        double x = b.origin.x - disp.origin.x;
        double y = b.origin.y - disp.origin.y;
        [self addSnapX:x kind:BS_SNAP_WINDOW];
        [self addSnapX:x + b.size.width kind:BS_SNAP_WINDOW];
        [self addSnapY:y kind:BS_SNAP_WINDOW];
        [self addSnapY:y + b.size.height kind:BS_SNAP_WINDOW];
    }
    CFRelease(list);
    bs_shim_log([NSString stringWithFormat:
        @"snap targets x=%d y=%d threshold=%.0f", _snapXCount,
        _snapYCount, BS_SNAP_THRESHOLD]);
}
- (void)clearSnapLines {
    _lineXOn[0] = _lineXOn[1] = NO;
    _lineYOn[0] = _lineYOn[1] = NO;
}
- (void)showEvidenceSnapLines {
    [self clearSnapLines];
    _lineX[0] = self.selection.x;
    _lineXKind[0] = BS_SNAP_WINDOW;
    _lineXOn[0] = YES;
    _lineX[1] = self.selection.x + self.selection.w;
    _lineXKind[1] = BS_SNAP_WINDOW;
    _lineXOn[1] = YES;
    _lineY[0] = self.selection.y;
    _lineYKind[0] = BS_SNAP_WINDOW;
    _lineYOn[0] = YES;
}
static const char *bs_snap_kind_name(int kind) {
    return kind == BS_SNAP_SCREEN ? "screen"
         : kind == BS_SNAP_VISIBLE ? "visible" : "window";
}
/* 单值吸附：命中返回 YES 并回填吸附值/种类。exclude 为对边值
   （手柄微调动边不吸自己对边），hasExclude=NO 时不排除。 */
- (BOOL)snapValueX:(double)v out:(double *)out kind:(int *)kind
           exclude:(double)exclude hasExclude:(BOOL)hasExclude {
    double snapped = v;
    int idx = bs_snap_nearest(v, _snapX, _snapXCount,
                              BS_SNAP_THRESHOLD, exclude, hasExclude,
                              &snapped);
    if (idx < 0) return NO;
    if (out) *out = snapped;
    if (kind) *kind = _snapXKind[idx];
    return YES;
}
- (BOOL)snapValueY:(double)v out:(double *)out kind:(int *)kind
           exclude:(double)exclude hasExclude:(BOOL)hasExclude {
    double snapped = v;
    int idx = bs_snap_nearest(v, _snapY, _snapYCount,
                              BS_SNAP_THRESHOLD, exclude, hasExclude,
                              &snapped);
    if (idx < 0) return NO;
    if (out) *out = snapped;
    if (kind) *kind = _snapYKind[idx];
    return YES;
}
- (void)logSnapApplied {
    if (!_lineXOn[0] && !_lineXOn[1] && !_lineYOn[0] && !_lineYOn[1])
        return;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    const char *xNames[2] = {"x0", "x1"};
    const char *yNames[2] = {"y0", "y1"};
    for (int i = 0; i < 2; i++) {
        if (_lineXOn[i])
            [parts addObject:[NSString stringWithFormat:
                @"%s=%.0f(%s)", xNames[i], _lineX[i],
                bs_snap_kind_name(_lineXKind[i])]];
        if (_lineYOn[i])
            [parts addObject:[NSString stringWithFormat:
                @"%s=%.0f(%s)", yNames[i], _lineY[i],
                bs_snap_kind_name(_lineYKind[i])]];
    }
    bs_shim_log([NSString stringWithFormat:
        @"snap applied rect=%.0f,%.0f %.0fx%.0f edges=%@",
        self.selection.x, self.selection.y, self.selection.w,
        self.selection.h, [parts componentsJoinedByString:@","]]);
}

- (void)layoutToolbar {
    BOOL show = self.hasSelection && bs_rect_is_valid(self.selection);
    CGFloat total_w = 0;
    for (NSButton *btn in self.toolbar) {
        [btn sizeToFit];
        total_w += btn.frame.size.width + 6;
    }
    total_w -= 6;
    NSRect sel = [self viewRectFromDisplay:self.selection];
    CGFloat x = sel.origin.x + sel.size.width - total_w;
    CGFloat y = sel.origin.y - 34;               /* 选区下方 */
    if (y < 8) y = sel.origin.y + sel.size.height + 8; /* 贴底改上方 */
    x = MAX(8, MIN(x, self.bounds.size.width - total_w - 8));
    for (NSButton *btn in self.toolbar) {
        btn.hidden = !show;
        if (show) {
            NSRect f = btn.frame;
            f.origin = NSMakePoint(x, y);
            btn.frame = f;
            x += f.size.width + 6;
        }
    }
}

/* ===== 悬停点选分级（2026-12-31）=====
   无选区悬停:AX 辅助功能取鼠标下元素框（卡片/面板/按钮级）优先,
   太小（<20x14pt,向上爬父级找合适层）/太大（≈整窗、网页/滚动区
   等容器角色）/AX 未授权或查询失败一律静默回退整窗高亮,现行为
   不变。AX 查询走目标 app 元素（非 system-wide）,避免命中自家
   全屏浮层;不弹授权（只查 AXIsProcessTrusted）。IPC 节流:点在
   已命中元素框内直接复用,回退结果 80ms/6pt 内不重查;单次查询
   messaging timeout 80ms 防目标 app 卡住拖慢浮层。命中层级记日志
   （变化才记）。 */
static BOOL bs_ax_copy_frame(AXUIElementRef el, CGRect *out) {
    CFTypeRef pos = NULL, size = NULL;
    BOOL ok = AXUIElementCopyAttributeValue(
                  el, kAXPositionAttribute, &pos) == kAXErrorSuccess &&
              AXUIElementCopyAttributeValue(
                  el, kAXSizeAttribute, &size) == kAXErrorSuccess &&
              pos && size &&
              CFGetTypeID(pos) == AXValueGetTypeID() &&
              CFGetTypeID(size) == AXValueGetTypeID();
    if (ok) {
        CGPoint origin;
        CGSize sz;
        ok = AXValueGetValue((AXValueRef)pos, kAXValueTypeCGPoint,
                             &origin) &&
             AXValueGetValue((AXValueRef)size, kAXValueTypeCGSize, &sz);
        if (ok) *out = CGRectMake(origin.x, origin.y, sz.width, sz.height);
    }
    if (pos) CFRelease(pos);
    if (size) CFRelease(size);
    return ok;
}

static NSString *bs_ax_copy_role(AXUIElementRef el) {
    CFTypeRef role = NULL;
    NSString *out = nil;
    if (AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &role) ==
            kAXErrorSuccess &&
        role && CFGetTypeID(role) == CFStringGetTypeID())
        out = [(__bridge NSString *)role copy];
    if (role) CFRelease(role);
    return out;
}

/* 在 pid 的 app 内查 cg_point 下元素;命中返回 YES + 框/role,
   否则 NO + reason（日志用）。window 为整窗框（大小分级基准）。 */
static BOOL bs_ax_element_at(pid_t pid, CGPoint cg_point, CGRect window,
                             CGRect *out_rect, NSString **out_role,
                             NSString **out_reason) {
    *out_reason = @"ax_error";
    if (!AXIsProcessTrusted()) {
        *out_reason = @"ax_untrusted";
        return NO;
    }
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (!app) return NO;
    AXUIElementSetMessagingTimeout(app, 0.08f);
    AXUIElementRef el = NULL;
    AXError err = AXUIElementCopyElementAtPosition(
        app, (float)cg_point.x, (float)cg_point.y, &el);
    CFRelease(app);
    if (err != kAXErrorSuccess || !el) {
        *out_reason = [NSString stringWithFormat:@"ax_error_%d", err];
        if (el) CFRelease(el);
        return NO;
    }
    static NSSet<NSString *> *containerRoles = nil;
    if (!containerRoles)
        containerRoles = [NSSet setWithObjects:
            @"AXWindow", @"AXApplication", @"AXWebArea", @"AXScrollArea",
            @"AXSplitGroup", @"AXLayoutArea", @"AXDrawer", nil];
    BOOL found = NO;
    for (int depth = 0; depth < 8 && el; depth++) {
        CGRect frame;
        NSString *role = bs_ax_copy_role(el);
        if (!bs_ax_copy_frame(el, &frame)) {
            *out_reason = @"ax_no_frame";
            break;
        }
        BOOL contains = CGRectContainsPoint(
            CGRectInset(frame, -1, -1), cg_point);
        BOOL too_small = frame.size.width < 20 || frame.size.height < 14;
        BOOL too_big =
            (frame.size.width > window.size.width * 0.97 &&
             frame.size.height > window.size.height * 0.97) ||
            frame.size.width * frame.size.height >
                window.size.width * window.size.height * 0.90 ||
            frame.size.width > window.size.width + 2 ||
            frame.size.height > window.size.height + 2;
        if (!contains) {
            *out_reason = @"ax_not_contains";
            break;
        }
        if (role && [containerRoles containsObject:role]) {
            *out_reason = [NSString stringWithFormat:
                @"ax_container_%@", role];
            break;
        }
        if (too_big) {
            *out_reason = @"ax_too_big";
            break;
        }
        if (!too_small) {
            *out_rect = frame;
            *out_role = role ?: @"AXUnknown";
            found = YES;
            break;
        }
        /* 太小（图标字形/小文本）:爬父级找卡片/按钮层。 */
        *out_reason = @"ax_too_small";
        CFTypeRef parent = NULL;
        AXError perr = AXUIElementCopyAttributeValue(
            el, kAXParentAttribute, &parent);
        CFRelease(el);
        el = (perr == kAXErrorSuccess && parent &&
              CFGetTypeID(parent) == AXUIElementGetTypeID())
            ? (AXUIElementRef)parent : NULL;
        if (!el && parent) CFRelease(parent);
    }
    if (el) CFRelease(el);
    return found;
}

/* 悬停窗口:CGWindowList 前到后,取含鼠标的第一个普通窗口( bounds 无需 TCC);
   在其上叠 AX 元素级高亮（见上）。 */
- (void)updateHoverWindow:(NSPoint)viewPoint {
    self.hasHoverWindow = NO;
    self.hoverIsElement = NO;
    self.hoverRole = nil;
    if (self.hasSelection) return;
    BSPoint dp = [self toDisplayPoint:viewPoint];
    CGRect disp_bounds = CGDisplayBounds(g_overlay_display_id);
    CGPoint cg_point = CGPointMake(disp_bounds.origin.x + dp.x,
                                   disp_bounds.origin.y + dp.y);
    CFArrayRef list = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (!list) return;
    pid_t pid = getpid();
    CGRect win_bounds = CGRectZero;
    pid_t owner_pid = 0;
    for (NSDictionary *info in (__bridge NSArray *)list) {
        if ([info[(id)kCGWindowLayer] intValue] != 0) continue;
        if ([info[(id)kCGWindowOwnerPID] intValue] == pid) continue;
        if ([info[(id)kCGWindowAlpha] doubleValue] <= 0) continue;
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation(
                (__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &bounds))
            continue;
        if (bounds.size.width < 50 || bounds.size.height < 50) continue;
        /* 跳过近全屏窗口(桌面/Finder 背景) */
        if (bounds.size.width > disp_bounds.size.width * 0.99 &&
            bounds.size.height > disp_bounds.size.height * 0.99) continue;
        if (!CGRectContainsPoint(bounds, cg_point)) continue;
        win_bounds = bounds;
        owner_pid = [info[(id)kCGWindowOwnerPID] intValue];
        break;
    }
    CFRelease(list);
    if (owner_pid == 0) return;
    BSRect window_rect = bs_rect_clamp(
        (BSRect){win_bounds.origin.x - disp_bounds.origin.x,
                 win_bounds.origin.y - disp_bounds.origin.y,
                 win_bounds.size.width, win_bounds.size.height},
        [self displayBounds], 1);
    self.hoverWindow = window_rect;
    self.hasHoverWindow = YES;
    /* AX 元素级:缓存命中（点仍在元素框内）直接复用;回退结果短时
       不重查,防 mouseMoved 高频 IPC。 */
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSString *reason = nil;
    if (_axCachedValid &&
        dp.x >= _axCachedRect.x && dp.x < _axCachedRect.x + _axCachedRect.w &&
        dp.y >= _axCachedRect.y && dp.y < _axCachedRect.y + _axCachedRect.h) {
        self.hoverWindow = _axCachedRect;
        self.hoverIsElement = YES;
        self.hoverRole = _axCachedRole;
        reason = @"cached";
    } else if (now - _axLastQueryAt < 0.08 &&
               fabs(dp.x - _axLastPoint.x) < 6 &&
               fabs(dp.y - _axLastPoint.y) < 6) {
        reason = @"throttled";
    } else {
        _axLastQueryAt = now;
        _axLastPoint = dp;
        CGRect el_rect;
        NSString *role = nil;
        if (bs_ax_element_at(owner_pid, cg_point, win_bounds,
                             &el_rect, &role, &reason)) {
            BSRect rect = bs_rect_clamp(
                (BSRect){el_rect.origin.x - disp_bounds.origin.x,
                         el_rect.origin.y - disp_bounds.origin.y,
                         el_rect.size.width, el_rect.size.height},
                [self displayBounds], 1);
            if (rect.w >= 8 && rect.h >= 8) {
                self.hoverWindow = rect;
                self.hoverIsElement = YES;
                self.hoverRole = role;
                _axCachedRect = rect;
                _axCachedRole = [role copy];
                _axCachedValid = YES;
            } else {
                reason = @"ax_clamped_too_small";
                _axCachedValid = NO;
            }
        } else {
            _axCachedValid = NO;
        }
    }
    NSString *key = [NSString stringWithFormat:
        @"%@|%@|%.0f,%.0f|%.0fx%.0f|%@",
        self.hoverIsElement ? @"element" : @"window",
        self.hoverRole ?: @"-", self.hoverWindow.x, self.hoverWindow.y,
        self.hoverWindow.w, self.hoverWindow.h, reason ?: @"-"];
    if (![key isEqualToString:_hoverLogKey]) {
        _hoverLogKey = [key copy];
        bs_shim_log([NSString stringWithFormat:
            @"hover level=%@ role=%@ rect=%.0f,%.0f %.0fx%.0f "
            @"window=%.0fx%.0f reason=%@",
            self.hoverIsElement ? @"element" : @"window",
            self.hoverRole ?: @"-", self.hoverWindow.x,
            self.hoverWindow.y, self.hoverWindow.w, self.hoverWindow.h,
            window_rect.w, window_rect.h, reason ?: @"-"]);
    }
}

- (void)mouseMoved:(NSEvent *)event {
    if (_dragHandle != -1) return;
    [self updateHoverWindow:[self convertPoint:event.locationInWindow
                                      fromView:nil]];
    [self refreshOverlay];
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    /* 选中后双击选区内 = 直达完成：普通恒复制（不走默认动作设置；
       用户原话「双击就可以完成复制」），OCR 模式直接识别、滚动模式
       进跟拍，与回车同一出口。只认选区内部（MOVE 区），
       八手柄双击仍是微调拖拽；选区外双击仍是新建选区；
       工具条按钮是子视图，点击不进这里。第一击已按移动拖拽
       处理但未移动不改选区，第二击在此收口，不误伤拖动。 */
    if (event.clickCount >= 2 && self.hasSelection) {
        int hit = bs_hit_handle(self.selection, [self toDisplayPoint:p], 8);
        if (hit == BS_HANDLE_MOVE) {
            int action = self.overlayMode == BS_OVERLAY_MODE_OCR
                             ? BS_OVERLAY_OCR
                         : self.overlayMode == BS_OVERLAY_MODE_SCROLL
                             ? BS_OVERLAY_LONG : BS_OVERLAY_COPY;
            bs_shim_log([NSString stringWithFormat:
                @"overlay double_click finish mode=%d action=%d",
                self.overlayMode, action]);
            [self finishWithAction:action];
            return;
        }
    }
    _dragStartView = p;
    _dragMoved = NO;
    [self clearSnapLines];
    if (self.hasSelection) {
        int hit = bs_hit_handle(self.selection, [self toDisplayPoint:p], 8);
        if (hit != BS_HANDLE_NONE) {
            _dragHandle = hit;
            _dragStartSel = self.selection;
            return;
        }
    }
    _dragHandle = -2; /* 新建 */
    _dragStartSel = (BSRect){0, 0, 0, 0};
    /* 起点先吸附（Option 按住禁用）：从窗口边开始拖，选区边贴边。 */
    BSPoint start = [self toDisplayPoint:p];
    _startSnapXOn = _startSnapYOn = NO;
    if (!(event.modifierFlags & NSEventModifierFlagOption)) {
        double snapped; int kind;
        if ([self snapValueX:start.x out:&snapped kind:&kind
                     exclude:0 hasExclude:NO]) {
            start.x = snapped;
            _startSnapXOn = YES;
            _startSnapXKind = kind;
        }
        if ([self snapValueY:start.y out:&snapped kind:&kind
                     exclude:0 hasExclude:NO]) {
            start.y = snapped;
            _startSnapYOn = YES;
            _startSnapYKind = kind;
        }
    }
    _dragStartDisplay = start;
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    double dx = p.x - _dragStartView.x;
    double dy_view = p.y - _dragStartView.y;
    if (fabs(dx) + fabs(dy_view) > 3) _dragMoved = YES;
    /* 视图 y 向上,显示器 y 向下。Option 按住临时禁用吸附。 */
    BOOL snapOff =
        (event.modifierFlags & NSEventModifierFlagOption) != 0;
    if (_dragHandle == -2) {
        BSPoint a = _dragStartDisplay;
        BSPoint b = [self toDisplayPoint:p];
        [self clearSnapLines];
        if (!snapOff) {
            double snapped; int kind;
            if (_startSnapXOn) {
                _lineX[0] = a.x; _lineXKind[0] = _startSnapXKind;
                _lineXOn[0] = YES;
            }
            if (_startSnapYOn) {
                _lineY[0] = a.y; _lineYKind[0] = _startSnapYKind;
                _lineYOn[0] = YES;
            }
            if ([self snapValueX:b.x out:&snapped kind:&kind
                         exclude:a.x hasExclude:_startSnapXOn]) {
                b.x = snapped;
                _lineX[1] = snapped; _lineXKind[1] = kind;
                _lineXOn[1] = YES;
            }
            if ([self snapValueY:b.y out:&snapped kind:&kind
                         exclude:a.y hasExclude:_startSnapYOn]) {
                b.y = snapped;
                _lineY[1] = snapped; _lineYKind[1] = kind;
                _lineYOn[1] = YES;
            }
        }
        self.selection = bs_rect_clamp(
            bs_rect_normalize(a.x, a.y, b.x, b.y), [self displayBounds], 1);
        self.hasSelection = bs_rect_is_valid(self.selection);
    } else if (_dragHandle >= 0) {
        BSRect proposed = bs_rect_resize(_dragStartSel, _dragHandle,
                                         dx, -dy_view,
                                         [self displayBounds], 4);
        [self clearSnapLines];
        if (!snapOff) {
            double snapped; int kind;
            if (_dragHandle == BS_HANDLE_MOVE) {
                /* 移动：左右边任一吸附取调整量最小者，上下同理 */
                double bestAdj = BS_SNAP_THRESHOLD + 1;
                double bestLine = 0; int bestKind = 0; BOOL found = NO;
                double edges[2] = {proposed.x, proposed.x + proposed.w};
                for (int i = 0; i < 2; i++) {
                    if ([self snapValueX:edges[i] out:&snapped kind:&kind
                                 exclude:0 hasExclude:NO] &&
                        fabs(snapped - edges[i]) < fabs(bestAdj)) {
                        bestAdj = snapped - edges[i];
                        bestLine = snapped; bestKind = kind; found = YES;
                    }
                }
                if (found) {
                    proposed.x += bestAdj;
                    _lineX[0] = bestLine; _lineXKind[0] = bestKind;
                    _lineXOn[0] = YES;
                }
                bestAdj = BS_SNAP_THRESHOLD + 1; found = NO;
                double yEdges[2] = {proposed.y, proposed.y + proposed.h};
                for (int i = 0; i < 2; i++) {
                    if ([self snapValueY:yEdges[i] out:&snapped kind:&kind
                                 exclude:0 hasExclude:NO] &&
                        fabs(snapped - yEdges[i]) < fabs(bestAdj)) {
                        bestAdj = snapped - yEdges[i];
                        bestLine = snapped; bestKind = kind; found = YES;
                    }
                }
                if (found) {
                    proposed.y += bestAdj;
                    _lineY[0] = bestLine; _lineYKind[0] = bestKind;
                    _lineYOn[0] = YES;
                }
                proposed = bs_rect_clamp(proposed, [self displayBounds], 1);
            } else {
                /* 手柄：只吸动边，对边固定且不作吸附目标 */
                BOOL moveLeft = _dragHandle == BS_HANDLE_NW ||
                                _dragHandle == BS_HANDLE_W ||
                                _dragHandle == BS_HANDLE_SW;
                BOOL moveRight = _dragHandle == BS_HANDLE_NE ||
                                 _dragHandle == BS_HANDLE_E ||
                                 _dragHandle == BS_HANDLE_SE;
                BOOL moveTop = _dragHandle == BS_HANDLE_NW ||
                               _dragHandle == BS_HANDLE_N ||
                               _dragHandle == BS_HANDLE_NE;
                BOOL moveBottom = _dragHandle == BS_HANDLE_SW ||
                                  _dragHandle == BS_HANDLE_S ||
                                  _dragHandle == BS_HANDLE_SE;
                double right = proposed.x + proposed.w;
                double bottom = proposed.y + proposed.h;
                if (moveLeft &&
                    [self snapValueX:proposed.x out:&snapped kind:&kind
                             exclude:right hasExclude:YES] &&
                    right - snapped >= 4) {
                    proposed.w = right - snapped;
                    proposed.x = snapped;
                    _lineX[0] = snapped; _lineXKind[0] = kind;
                    _lineXOn[0] = YES;
                } else if (moveRight &&
                    [self snapValueX:right out:&snapped kind:&kind
                             exclude:proposed.x hasExclude:YES] &&
                    snapped - proposed.x >= 4) {
                    proposed.w = snapped - proposed.x;
                    _lineX[1] = snapped; _lineXKind[1] = kind;
                    _lineXOn[1] = YES;
                }
                if (moveTop &&
                    [self snapValueY:proposed.y out:&snapped kind:&kind
                             exclude:bottom hasExclude:YES] &&
                    bottom - snapped >= 4) {
                    proposed.h = bottom - snapped;
                    proposed.y = snapped;
                    _lineY[0] = snapped; _lineYKind[0] = kind;
                    _lineYOn[0] = YES;
                } else if (moveBottom &&
                    [self snapValueY:bottom out:&snapped kind:&kind
                             exclude:proposed.y hasExclude:YES] &&
                    snapped - proposed.y >= 4) {
                    proposed.h = snapped - proposed.y;
                    _lineY[1] = snapped; _lineYKind[1] = kind;
                    _lineYOn[1] = YES;
                }
            }
        }
        self.selection = proposed;
    }
    [self layoutToolbar];
    [self refreshOverlay];
}

- (void)rightMouseDown:(NSEvent *)event {
    (void)event;
    /* 右键取消（同步 OCRSnap 习惯） */
    bs_shim_log(@"overlay right_click cancel");
    [self finishWithAction:BS_OVERLAY_CANCEL];
}

- (void)mouseUp:(NSEvent *)event {
    (void)event;
    if (_dragHandle == -2 && !_dragMoved && self.hasHoverWindow) {
        self.selection = self.hoverWindow; /* 单击选元素框/整窗框 */
        self.hasSelection = YES;
        bs_shim_log([NSString stringWithFormat:
            @"overlay click select level=%@ role=%@ rect=%.0f,%.0f %.0fx%.0f",
            self.hoverIsElement ? @"element" : @"window",
            self.hoverRole ?: @"-", self.selection.x, self.selection.y,
            self.selection.w, self.selection.h]);
    } else if (self.hasSelection &&
               (self.selection.w < 4 || self.selection.h < 4)) {
        self.hasSelection = NO; /* 太小视为误点 */
    }
    if (_dragMoved && self.hasSelection) [self logSnapApplied];
    _dragHandle = -1;
    [self.window makeFirstResponder:self]; /* 回车直达浮层 */
    [self layoutToolbar];
    [self refreshOverlay];
}

- (void)finishWithAction:(int)action {
    /* 防重复出口(双击工具条/回车+点击竞态):浮层已关或本 view
       已不是当前浮层时不再回调,状态只复位一次。 */
    if (!g_overlay_panel || g_overlay_view != self) {
        bs_shim_log([NSString stringWithFormat:
            @"overlay finish ignored action=%d reason=already_closed",
            action]);
        return;
    }
    BSRect rect = self.hasSelection ? self.selection : (BSRect){0, 0, 0, 0};
    BSOverlayCallback cb = g_overlay_cb;
    void *ctx = g_overlay_ctx;
    /* 产物类出口保留冻结帧待裁切；取消/滚动截屏（进跟拍恢复实时）
       在 close 内释放。保留的冻结帧 15s 过期兜底释放防泄漏。 */
    g_frozen_keep_for_product =
        action != BS_OVERLAY_CANCEL && action != BS_OVERLAY_LONG;
    if (g_frozen_keep_for_product) {
        int gen = g_frozen_gen;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     15 * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
            if (gen == g_frozen_gen && !bs_overlay_is_open())
                bs_frozen_release("product-timeout");
        });
    }
    bs_overlay_close();
    if (cb) cb(action, rect, g_overlay_display_id, g_overlay_scale, ctx);
}

- (void)toolbarClicked:(NSButton *)sender {
    [self finishWithAction:(int)sender.tag];
}

- (void)enterFinishWithKeyCode:(unsigned short)keyCode via:(const char *)via {
    if (!self.hasSelection) {
        bs_shim_log([NSString stringWithFormat:
            @"overlay enter ignored mode=%d keycode=%d via=%s "
            @"reason=no_selection", self.overlayMode, keyCode, via]);
        return;
    }
    int action = self.overlayMode == BS_OVERLAY_MODE_OCR ? BS_OVERLAY_OCR
               : self.overlayMode == BS_OVERLAY_MODE_SCROLL ? BS_OVERLAY_LONG
               : bs_default_overlay_action();
    bs_shim_log([NSString stringWithFormat:
        @"overlay enter finish mode=%d action=%d keycode=%d via=%s",
        self.overlayMode, action, keyCode, via]);
    [self finishWithAction:action];
}

/* 回车/Esc 在 key equivalent 阶段先于按钮拦截：即使焦点意外落到
   工具条按钮上，回车也只走直达出口、不触发焦点按钮。 */
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (event.type == NSEventTypeKeyDown) {
        if (event.keyCode == 36 || event.keyCode == 76) {
            [self enterFinishWithKeyCode:event.keyCode
                                     via:"keyEquivalent"];
            return YES;
        }
        if (event.keyCode == 53) {
            /* Esc 汇中央出口（优先级/闩锁/日志统一）；非 key 时
               由全局轮询同一出口兜底。 */
            bs_esc_exit_topmost("key");
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}

- (void)keyDown:(NSEvent *)event {
    double step = (event.modifierFlags & NSEventModifierFlagShift) ? 10 : 1;
    switch (event.keyCode) {
        case 53: /* Esc */
            bs_esc_exit_topmost("key");
            return;
        case 36: case 76: /* Return/小键盘 Enter = 直达出口（见 enterFinish） */
            [self enterFinishWithKeyCode:event.keyCode via:"keyDown"];
            return;
        case 123: case 124: case 125: case 126: { /* 方向键微移 */
            if (!self.hasSelection) return;
            double dx = event.keyCode == 123 ? -step :
                        event.keyCode == 124 ? step : 0;
            double dy = event.keyCode == 126 ? -step :
                        event.keyCode == 125 ? step : 0;
            [self clearSnapLines]; /* 方向键精确移动，不吸附 */
            self.selection = bs_rect_nudge(self.selection, dx, dy,
                                           [self displayBounds]);
            [self layoutToolbar];
            [self refreshOverlay];
            return;
        }
        case 51: /* Delete 清除选区重选 */
            [self clearSnapLines];
            self.hasSelection = NO;
            [self layoutToolbar];
            [self refreshOverlay];
            return;
        default:
            [super keyDown:event];
    }
}
@end

bool bs_overlay_is_open(void) { return g_overlay_panel != nil; }
bool bs_overlay_has_selection(void) {
    return g_overlay_view && g_overlay_view.hasSelection;
}

/* 所有出口(复制/保存/贴图/标注/OCR/滚动/取消/Esc/URL cancel/
   重触发重开)统一走此复位:窗口销毁 + 全部状态清零。
   内存优化：contentView 置 nil + close 真释放图层/backing，
   不再只 orderOut 留窗（旧版 IOSurface 43MB 关后不回落）。 */
void bs_overlay_close(void) {
    bs_activity_touch();
    if (!g_overlay_panel) return;
    bs_shim_log([NSString stringWithFormat:
        @"overlay closed windowNumber=%ld visible=%d key=%d",
        (long)g_overlay_panel.windowNumber,
        g_overlay_panel.isVisible, g_overlay_panel.isKeyWindow]);
    NSPanel *panel = g_overlay_panel;
    [g_overlay_view setFrozenImage:NULL scale:1];
    [panel orderOut:nil];
    bs_transient_unmark(panel);
    panel.contentView = nil;
    [panel close];
    g_overlay_panel = nil;
    g_overlay_view = nil;
    g_overlay_cb = NULL;
    g_overlay_ctx = NULL;
    if (!g_frozen_keep_for_product)
        bs_frozen_release("overlay-closed");
    bs_esc_state_changed();
    bs_mem_relief("overlay-closed");
}

/* 冻结帧到达后贴到浮层底图（压暗层下） */
static void bs_overlay_apply_frozen(void) {
    if (g_overlay_view && g_frozen_image)
        [g_overlay_view setFrozenImage:g_frozen_image
                                 scale:g_frozen_scale];
}

/* 浮层 panel 子类:无边框也要能成为 key window 收 Esc/回车。 */
@interface BSOverlayPanel : NSPanel
@end
@implementation BSOverlayPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
/* 焦点在工具条按钮/其他子视图时，view 的 performKeyEquivalent 可能
   收不到；panel 层兜底拦截回车/Esc 转交浮层 view，保证任意焦点
   回车都直达（OCR 模式=识别），不被按钮焦点吞掉或误触发。 */
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (event.type == NSEventTypeKeyDown &&
        [self.contentView isKindOfClass:[BSOverlayView class]]) {
        if (event.keyCode == 36 || event.keyCode == 76) {
            [(BSOverlayView *)self.contentView
                enterFinishWithKeyCode:event.keyCode via:"panel"];
            return YES;
        }
        if (event.keyCode == 53) {
            bs_esc_exit_topmost("key");
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}
@end

bool bs_overlay_show(BSOverlayCallback cb, void *ctx, int mode) {
    bs_activity_touch();
    /* 已开时再触发=关闭重开新浮层,不静默吞掉。
       根因(2026-12-30 10:55 实证):旧版普通 NSPanel
       hidesOnDeactivate 默认 YES + 合作式激活下
       activateIgnoringOtherApps 被拒,热键在其他 app 里触发时
       浮层建了却不可见/非 key,状态占用,后续触发全被
       return false 静默吞掉,Esc 也到不了浮层。 */
    if (g_overlay_panel) {
        bs_shim_log([NSString stringWithFormat:
            @"overlay show while open: closing stale overlay and "
            @"reopening reason=already_open visible=%d key=%d appActive=%d",
            g_overlay_panel.isVisible, g_overlay_panel.isKeyWindow,
            NSApp.isActive]);
        bs_overlay_close();
    }
    NSScreen *screen = bs_screen_under_mouse();
    g_overlay_display_id = bs_display_id_of_screen(screen);
    g_overlay_scale = screen.backingScaleFactor;
    g_overlay_cb = cb;
    g_overlay_ctx = ctx;
    /* NonactivatingPanel:不激活本 app 也能置前+成 key 收键盘,
       热键/菜单在其他 app 前台时触发同样可见可操作。 */
    BSOverlayPanel *panel = [[BSOverlayPanel alloc]
        initWithContentRect:screen.frame
                  styleMask:NSWindowStyleMaskBorderless |
                            NSWindowStyleMaskNonactivatingPanel
                    backing:NSBackingStoreBuffered
                      defer:NO];
    panel.title = BS_L(@"BloodSnap 框选", @"BloodSnap Region");
    panel.level = NSScreenSaverWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                               NSWindowCollectionBehaviorFullScreenAuxiliary |
                               NSWindowCollectionBehaviorStationary;
    panel.backgroundColor = [NSColor clearColor];
    panel.opaque = NO;
    panel.hasShadow = NO;
    panel.acceptsMouseMovedEvents = YES;
    panel.hidesOnDeactivate = NO; /* NSPanel 默认 YES 是隐形占用元凶 */
    panel.becomesKeyOnlyIfNeeded = NO;
    panel.releasedWhenClosed = NO;
    BSOverlayView *view = [[BSOverlayView alloc]
        initWithFrame:NSMakeRect(0, 0, screen.frame.size.width,
                                 screen.frame.size.height)
                 mode:mode];
    panel.contentView = view;
    g_overlay_panel = panel;
    g_overlay_view = view;
    bs_transient_mark(panel, @"overlay"); /* 临时窗：抓屏排除 */
    [view collectSnapTargetsForScreen:screen]; /* 贴边吸附目标边 */
    /* 触发瞬间冻结全屏（浮层上屏前发起抓帧，filter 排除浮层自身；
       面板/设置/贴图等普通窗按旧行为进帧）。帧到后贴底图，
       产物从冻结帧裁切。抓帧失败则退回旧行为（透明浮层+实时抓）。 */
    bs_frozen_release("new-overlay");
    g_frozen_display = g_overlay_display_id;
    g_frozen_scale = g_overlay_scale;
    g_frozen_pending = YES;
    int frozen_gen = ++g_frozen_gen;
    NSDate *frozen_t0 = [NSDate date];
    BSRect full = {0, 0, screen.frame.size.width,
                   screen.frame.size.height};
    bs_capture_display_image(g_overlay_display_id, full, g_overlay_scale,
        @"freeze", ^(CGImageRef image, NSString *error) {
        if (frozen_gen != g_frozen_gen) return; /* 已取消/重开 */
        g_frozen_pending = NO;
        if (!image) {
            bs_shim_log([NSString stringWithFormat:
                @"frozen frame failed error=%@ fallback=live", error]);
            return;
        }
        g_frozen_image = CGImageRetain(image);
        g_frozen_at = [NSDate date];
        bs_shim_log([NSString stringWithFormat:
            @"frozen frame captured size=%zux%zu mb=%.1f elapsed_ms=%.0f",
            CGImageGetWidth(image), CGImageGetHeight(image),
            bs_frozen_mb(image),
            -[frozen_t0 timeIntervalSinceNow] * 1000]);
        bs_overlay_apply_frozen();
    });
    [NSApp activateIgnoringOtherApps:YES]; /* 合作式激活,成败不依赖它 */
    [panel orderFrontRegardless];
    [panel makeKeyAndOrderFront:nil];
    [panel makeFirstResponder:view];
    if (!panel.isVisible) {
        bs_shim_log(@"overlay show retry reason=not_visible_after_order_front");
        [panel orderFrontRegardless];
        [panel makeKeyAndOrderFront:nil];
        [panel makeFirstResponder:view];
    }
    bs_shim_log([NSString stringWithFormat:
        @"overlay shown mode=%d windowNumber=%ld visible=%d key=%d "
        @"appActive=%d frame=%.0f,%.0f %.0fx%.0f disp=%u scale=%.1f",
        mode, (long)panel.windowNumber, panel.isVisible,
        panel.isKeyWindow, NSApp.isActive, panel.frame.origin.x,
        panel.frame.origin.y, panel.frame.size.width,
        panel.frame.size.height, g_overlay_display_id, g_overlay_scale]);
    bs_esc_state_changed(); /* 浮层状态：启动 Esc 全局轮询 */
    return panel.isVisible;
}

/* ================= 快捷键录制设置窗 ================= */

static void bs_settings_log(NSString *msg);
@interface BSHotkeyRecorderButton : BSOpaqueButton
@property (nonatomic) BOOL recording;
- (void)cancelRecording;
@property (nonatomic) int actionId;
@property (nonatomic, copy) void (^onRecord)(int action, BSChord chord);
@property (nonatomic, copy) void (^onBegin)(int action);
@property (nonatomic, copy) void (^onCancel)(int action);
@property (nonatomic, copy) NSString *boundTitle;
@property (nonatomic, strong) id keyMonitor;
@end

@implementation BSHotkeyRecorderButton
- (BOOL)acceptsFirstResponder { return YES; }
- (void)stopMonitor {
    if (self.keyMonitor) {
        [NSEvent removeMonitor:self.keyMonitor];
        self.keyMonitor = nil;
    }
}
/* 录制截获（2026-12-31 改键卡死根因修复）：
   1. 全局热键由控制器在 onBegin 时整表注销——否则按现行组合
      （如 ⌃⌘O）先触发动作浮层，录制控件永远收不到键；
   2. 本地事件监听在菜单 key equivalent 之前截获——否则 ⌘ 组合
      被菜单/窗口 performKeyEquivalent 先吃掉，keyDown 到不了。 */
- (void)mouseDown:(NSEvent *)event {
    (void)event;
    if (_recording) return;
    _recording = YES;
    self.bsEmphasized = YES;
    self.title = BS_L(@"请按下组合键…(Esc 取消)",
                          @"Press the combination… (Esc to cancel)");
    [NSApp activateIgnoringOtherApps:YES];
    [self.window makeKeyAndOrderFront:nil];
    [self.window makeFirstResponder:self];
    __weak BSHotkeyRecorderButton *weak_self = self;
    self.keyMonitor = [NSEvent
        addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
        handler:^NSEvent *(NSEvent *ev) {
            BSHotkeyRecorderButton *b = weak_self;
            if (!b || !b.recording) return ev;
            [b handleRecordEvent:ev];
            return nil; /* 录制中吞掉一切按键，不漏给菜单/浮层 */
        }];
    bs_settings_log([NSString stringWithFormat:
        @"hotkey record begin action=%d global_suspended=1", self.actionId]);
    if (self.onBegin) self.onBegin(self.actionId);
}
- (void)cancelRecording {
    if (!_recording) return;
    _recording = NO;
    self.bsEmphasized = NO;
    [self stopMonitor];
    self.title = self.boundTitle ?: @"";
    bs_settings_log([NSString stringWithFormat:
        @"hotkey record cancelled action=%d", self.actionId]);
    if (self.onCancel) self.onCancel(self.actionId);
}
- (void)handleRecordEvent:(NSEvent *)event {
    if (!_recording) return;
    if (event.keyCode == 53 &&
        !(event.modifierFlags & (NSEventModifierFlagCommand |
            NSEventModifierFlagOption | NSEventModifierFlagControl |
            NSEventModifierFlagShift))) {
        [self cancelRecording]; /* Esc 只取消录制，再按才关设置窗 */
        return;
    }
    /* 纯修饰键按下不算组合,等主键 */
    if (event.keyCode >= 54 && event.keyCode <= 63) return;
    BSChord chord = { event.keyCode,
                      ns_mods_to_bs(event.modifierFlags) };
    _recording = NO;
    self.bsEmphasized = NO;
    [self stopMonitor];
    if (self.onRecord) self.onRecord(self.actionId, chord);
}
- (void)keyDown:(NSEvent *)event {
    if (!_recording) { [super keyDown:event]; return; }
    [self handleRecordEvent:event];
}
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (_recording && event.type == NSEventTypeKeyDown) {
        [self handleRecordEvent:event];
        return YES;
    }
    return [super performKeyEquivalent:event];
}
@end

/* 集成层日志(bs_app.m);设置窗开关动作记一行。 */
extern void bs_app_log(const uint8_t *utf8, size_t len);
static void bs_settings_log(NSString *msg) {
    const char *s = msg.UTF8String;
    bs_app_log((const uint8_t *)s, strlen(s));
}

/* 设置窗（2026-12-30 重做）：单页四组——快捷键/通用/标注/高级，
   即时生效、落 config.json 合并写回不冲其他键。窗口可滚动，
   证据渲染整页文档视图。 */
/* 设置窗 Esc 快路径（key 时不等 30ms 轮询）：汇中央出口，
   录制中先取消录制、否则关窗。类名与 bs_app.m 的
   BSAppEscWindow 区分，防 ObjC 类名重复。 */
@interface BSSettingsEscWindow : NSWindow
@end
@implementation BSSettingsEscWindow
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (event.type == NSEventTypeKeyDown && event.keyCode == 53 &&
        !(event.modifierFlags & (NSEventModifierFlagCommand |
            NSEventModifierFlagOption | NSEventModifierFlagControl |
            NSEventModifierFlagShift))) {
        bs_esc_exit_topmost("key");
        return YES;
    }
    return [super performKeyEquivalent:event];
}
- (void)cancelOperation:(id)sender {
    (void)sender;
    bs_esc_exit_topmost("key");
}
@end

static void bs_settings_destroy(void);
@interface BSHotkeySettingsController : NSObject <NSWindowDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSView *docView;
@property (nonatomic, strong) NSScrollView *scrollView;
@property (nonatomic, strong) NSButton *urlToggle;
@property (nonatomic, strong) NSButton *autostartToggle;
@property (nonatomic, strong) NSTextField *autostartStatus;
@property (nonatomic, strong) NSTextField *saveDirField;
@property (nonatomic, strong) NSTextField *languageValue;
@property (nonatomic, strong) NSButton *keepwarmToggle;
@property (nonatomic, strong) NSTextField *ocrStateValue;
@property (nonatomic, strong) NSMutableArray<BSHotkeyRecorderButton *> *recorders;
@property (nonatomic, strong) NSMutableArray<NSTextField *> *statuses;
@property (nonatomic, strong) NSMutableArray<NSButton *> *formatButtons;
@property (nonatomic, strong) NSMutableArray<NSButton *> *defaultButtons;
@property (nonatomic, strong) NSMutableArray<NSButton *> *delayButtons;
@property (nonatomic, strong) NSMutableArray<NSButton *> *colorButtons;
@property (nonatomic, strong) NSMutableArray<NSButton *> *widthButtons;
@property (nonatomic, strong) NSMutableArray<NSButton *> *fillButtons;
@property (nonatomic) BSHotkeyTable *table;
@property (nonatomic) BSHotkeyCallback hotkeyCb;
@property (nonatomic) void *hotkeyCtx;
@property (nonatomic) BOOL hotkeysSuspended;
@property (nonatomic) BSHotkeyChangeCallback onChange;
@property (nonatomic) void *changeCtx;
@end

@implementation BSHotkeySettingsController

/* 红叉关闭后销毁控制器+窗口（异步，避开 close 通知期 dealloc） */
- (void)windowWillClose:(NSNotification *)note {
    (void)note;
    for (BSHotkeyRecorderButton *b in self.recorders)
        if (b.recording) [b cancelRecording];
    dispatch_async(dispatch_get_main_queue(), ^{
        bs_settings_destroy();
        bs_esc_state_changed();
    });
}

- (void)refreshTitles {
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        char buf[64];
        bs_chord_format_display(self.table->chords[i], buf, sizeof(buf));
        NSString *title = [NSString stringWithUTF8String:buf];
        self.recorders[i].boundTitle = title;
        self.recorders[i].title = title;
    }
}

- (void)setStatus:(int)action text:(NSString *)text color:(NSColor *)color {
    self.statuses[action].stringValue = text;
    self.statuses[action].textColor = color;
}

/* 变更成功后统一:重注册 + 落盘 + 回调。注册被占则回滚旧键位。 */
- (BOOL)applyTableWithRollback:(BSHotkeyTable)old action:(int)action {
    int32_t statuses[BS_ACTION_COUNT];
    bs_hotkeys_register_all(self.table, self.hotkeyCb, self.hotkeyCtx,
                            statuses);
    if (statuses[action] != 0) {
        *self.table = old;
        bs_hotkeys_register_all(self.table, self.hotkeyCb, self.hotkeyCtx,
                                NULL);
        [self refreshTitles];
        [self setStatus:action
                   text:[NSString stringWithFormat:
                         BS_L(@"该组合已被其他程序占用(错误 %d),已保留原键位",
                              @"Already used by another app (error %d); kept the old hotkey"),
                         statuses[action]]
                  color:[NSColor systemRedColor]];
        return NO;
    }
    char path[1024];
    if (bs_default_config_path(path, sizeof(path)) > 0)
        bs_hotkeys_save_config(path, self.table);
    [self refreshTitles];
    if (self.onChange) self.onChange(self.table, self.changeCtx);
    return YES;
}

/* 录制开始：整表注销全局热键（防现行组合触发动作），
   其他录制按钮先取消。录制/冲突弹窗结束统一恢复。 */
- (void)beginRecording:(int)action {
    for (BSHotkeyRecorderButton *b in self.recorders)
        if (b.actionId != action && b.recording) [b cancelRecording];
    if (!self.hotkeysSuspended) {
        bs_hotkeys_unregister_all();
        self.hotkeysSuspended = YES;
    }
}
- (void)resumeHotkeysIfIdle {
    for (BSHotkeyRecorderButton *b in self.recorders)
        if (b.recording) return;
    if (self.window.attachedSheet) return; /* 冲突弹窗未决，先不恢复 */
    if (self.hotkeysSuspended) {
        bs_hotkeys_register_all(self.table, self.hotkeyCb,
                                self.hotkeyCtx, NULL);
        self.hotkeysSuspended = NO;
        bs_settings_log(@"hotkey record end global_resumed=1");
    }
}
- (void)recordAction:(int)action chord:(BSChord)chord {
    char shown_buf[64];
    bs_chord_format_display(chord, shown_buf, sizeof(shown_buf));
    NSString *shownStr = [NSString stringWithUTF8String:shown_buf];
    const char *shown = shownStr.UTF8String;
    bs_settings_log([NSString stringWithFormat:
        @"hotkey record chord action=%d chord=%s", action, shown]);
    BSHotkeyTable old = *self.table;
    int rc = bs_hotkey_set(self.table, action, chord);
    if (rc == 0) {
        self.hotkeysSuspended = NO; /* apply 内整表重注册 */
        if ([self applyTableWithRollback:old action:action])
            [self setStatus:action text:BS_L(@"已保存", @"Saved")
                      color:[NSColor systemGreenColor]];
        return;
    }
    [self refreshTitles];
    if (rc == 1) {
        /* 与本工具其他动作冲突：给出路——交换键位或取消，不再死路。 */
        int other = bs_hotkey_find_conflict(self.table, action, chord);
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:
            BS_L(@"%s 已被「%s」占用", @"%s is already used by \"%s\""),
            shown, bs_action_name(other)];
        alert.informativeText = BS_L(
            @"交换后两个动作互换键位；取消则保留原键位。",
            @"Swap exchanges the two hotkeys; Cancel keeps the old ones.");
        [alert addButtonWithTitle:BS_L(@"交换键位", @"Swap")];
        [alert addButtonWithTitle:BS_L(@"取消", @"Cancel")];
        __weak BSHotkeySettingsController *weak_c = self;
        [alert beginSheetModalForWindow:self.window
                      completionHandler:^(NSModalResponse r) {
            BSHotkeySettingsController *c = weak_c;
            if (!c) return;
            if (r == NSAlertFirstButtonReturn) {
                BSHotkeyTable before = *c.table;
                BSChord tmp = c.table->chords[action];
                c.table->chords[action] = chord;
                c.table->chords[other] = tmp;
                c.hotkeysSuspended = NO;
                bs_settings_log([NSString stringWithFormat:
                    @"hotkey conflict resolved swap action=%d other=%d",
                    action, other]);
                if ([c applyTableWithRollback:before action:action])
                    [c setStatus:action
                            text:BS_L(@"已与对方交换键位", @"Swapped")
                           color:[NSColor systemGreenColor]];
            } else {
                bs_settings_log(@"hotkey conflict swap declined");
                [c setStatus:action
                        text:BS_L(@"已取消,保留原键位", @"Cancelled; kept old hotkey")
                       color:[NSColor secondaryLabelColor]];
                [c resumeHotkeysIfIdle];
            }
        }];
        return;
    }
    if (rc == 2) {
        /* 系统组合冲突：可强制绑定（系统可能优先），或取消。 */
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:
            BS_L(@"与%s冲突", @"Conflicts with %s"),
            bs_chord_system_conflict(chord)];
        alert.informativeText = BS_L(
            @"强制绑定后系统快捷键可能优先触发，本工具不一定能收到。建议先在系统设置里禁用该系统组合。",
            @"If forced, the system shortcut may win and this app may not receive it. Consider disabling it in System Settings first.");
        [alert addButtonWithTitle:BS_L(@"强制绑定", @"Bind Anyway")];
        [alert addButtonWithTitle:BS_L(@"取消", @"Cancel")];
        __weak BSHotkeySettingsController *weak_c = self;
        [alert beginSheetModalForWindow:self.window
                      completionHandler:^(NSModalResponse r) {
            BSHotkeySettingsController *c = weak_c;
            if (!c) return;
            if (r == NSAlertFirstButtonReturn) {
                BSHotkeyTable before = *c.table;
                c.table->chords[action] = chord;
                c.hotkeysSuspended = NO;
                bs_settings_log([NSString stringWithFormat:
                    @"hotkey conflict resolved force action=%d chord=%s",
                    action, shown]);
                if ([c applyTableWithRollback:before action:action])
                    [c setStatus:action
                            text:BS_L(@"已强制绑定(系统可能优先)",
                                      @"Bound anyway (system may win)")
                           color:[NSColor systemOrangeColor]];
            } else {
                bs_settings_log(@"hotkey conflict force declined");
                [c setStatus:action
                        text:BS_L(@"已取消,保留原键位", @"Cancelled; kept old hotkey")
                       color:[NSColor secondaryLabelColor]];
                [c resumeHotkeysIfIdle];
            }
        }];
        return;
    }
    [self setStatus:action
               text:[NSString stringWithUTF8String:
                     bs_chord_validate(chord) ?:
                     (bs_lang_is_zh() ? "不合法组合"
                                      : "Invalid combination")]
              color:[NSColor systemRedColor]];
    [self resumeHotkeysIfIdle];
}

- (void)toggleUrlActions:(NSButton *)sender {
    BOOL on = sender.state == NSControlStateValueOn;
    BOOL ok = bs_url_actions_set_enabled(on);
    bs_settings_log([NSString stringWithFormat:
        @"url_actions_enabled set %d ok=%d via settings", on, ok]);
    if (!ok) sender.state = on ? NSControlStateValueOff
                                : NSControlStateValueOn;
}
- (void)refreshUrlToggle {
    if (self.urlToggle)
        self.urlToggle.state = bs_url_actions_enabled()
            ? NSControlStateValueOn : NSControlStateValueOff;
}

- (void)resetDefaults:(id)sender {
    (void)sender;
    bs_hotkeys_reset_defaults(self.table);
    int32_t statuses[BS_ACTION_COUNT];
    bs_hotkeys_register_all(self.table, self.hotkeyCb, self.hotkeyCtx,
                            statuses);
    char path[1024];
    if (bs_default_config_path(path, sizeof(path)) > 0)
        bs_hotkeys_save_config(path, self.table);
    [self refreshTitles];
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        if (statuses[i] != 0)
            [self setStatus:i
                       text:[NSString stringWithFormat:
                             BS_L(@"默认键被其他程序占用(错误 %d)",
                                  @"Default hotkey used by another app (error %d)"),
                             statuses[i]]
                      color:[NSColor systemOrangeColor]];
        else
            [self setStatus:i text:BS_L(@"已恢复默认", @"Reset to default")
                      color:[NSColor systemGreenColor]];
    }
    if (self.onChange) self.onChange(self.table, self.changeCtx);
}

/* ---- 通用/标注/高级 ---- */
- (void)refreshAutostart {
    SMAppServiceStatus st = [SMAppService mainAppService].status;
    BOOL on = st == SMAppServiceStatusEnabled ||
              st == SMAppServiceStatusRequiresApproval;
    if (self.autostartToggle)
        self.autostartToggle.state = on ? NSControlStateValueOn
                                        : NSControlStateValueOff;
    if (self.autostartStatus) {
        self.autostartStatus.stringValue =
            st == SMAppServiceStatusEnabled
                ? BS_L(@"已开启", @"On")
            : st == SMAppServiceStatusRequiresApproval
                ? BS_L(@"需在系统设置「登录项」批准",
                       @"Needs approval in System Settings > Login Items")
            : BS_L(@"未开启", @"Off"); /* NotRegistered/NotFound 同显未开启 */
    }
}
- (void)toggleAutostart:(NSButton *)sender {
    BOOL on = sender.state == NSControlStateValueOn;
    NSError *err = nil;
    BOOL ok = on
        ? [[SMAppService mainAppService] registerAndReturnError:&err]
        : [[SMAppService mainAppService] unregisterAndReturnError:&err];
    bs_settings_log([NSString stringWithFormat:
        @"autostart %@ ok=%d error=%@", on ? @"register" : @"unregister",
        ok, err.localizedDescription ?: @"-"]);
    [self refreshAutostart];
}
- (void)chooseSaveDir:(id)sender {
    (void)sender;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.allowsMultipleSelection = NO;
    panel.canCreateDirectories = YES;
    panel.directoryURL = [NSURL fileURLWithPath:bs_config_save_dir()];
    panel.prompt = BS_L(@"选择", @"Choose");
    __weak BSHotkeySettingsController *weak_c = self;
    [panel beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse r) {
        bs_esc_state_changed(); /* sheet 已关（取消亦然） */
        if (r != NSModalResponseOK || !panel.URL) return;
        NSString *dir = panel.URL.path;
        BOOL ok = bs_config_set(@"save_dir", dir);
        bs_settings_log([NSString stringWithFormat:
            @"save_dir set %@ ok=%d via settings", dir, ok]);
        [weak_c refreshGeneral];
        bs_esc_state_changed(); /* sheet 已关，恢复 Esc 轮询判定 */
    }];
}
- (void)pickFormat:(NSButton *)sender {
    NSString *v = sender.tag == 1 ? @"jpg" : @"png";
    BOOL ok = bs_config_set(@"save_format", v);
    bs_settings_log([NSString stringWithFormat:
        @"save_format set %@ ok=%d via settings", v, ok]);
    [self refreshGeneral];
}
- (void)pickDefaultAction:(NSButton *)sender {
    NSString *v = sender.tag == 1 ? @"save"
                : sender.tag == 2 ? @"pin" : @"copy";
    BOOL ok = bs_config_set(@"default_action", v);
    bs_settings_log([NSString stringWithFormat:
        @"default_action set %@ ok=%d via settings", v, ok]);
    [self refreshGeneral];
}
- (void)pickDelay:(NSButton *)sender {
    BOOL ok = bs_delay_seconds_set((int)sender.tag);
    bs_settings_log([NSString stringWithFormat:
        @"delay_seconds set %ld ok=%d via settings",
        (long)sender.tag, ok]);
    [self refreshGeneral];
}
- (void)pickAnnotateColor:(NSButton *)sender {
    BOOL ok = bs_config_set(@"annotate_color_index", @(sender.tag));
    bs_settings_log([NSString stringWithFormat:
        @"annotate_color_index set %ld ok=%d via settings",
        (long)sender.tag, ok]);
    [self refreshAnnotate];
}
- (void)pickAnnotateWidth:(NSButton *)sender {
    BOOL ok = bs_config_set(@"annotate_width_index", @(sender.tag));
    bs_settings_log([NSString stringWithFormat:
        @"annotate_width_index set %ld ok=%d via settings",
        (long)sender.tag, ok]);
    [self refreshAnnotate];
}
- (void)pickAnnotateFill:(NSButton *)sender {
    BOOL ok = bs_config_set(@"annotate_filled", @(sender.tag == 1));
    bs_settings_log([NSString stringWithFormat:
        @"annotate_filled set %ld ok=%d via settings",
        (long)sender.tag, ok]);
    [self refreshAnnotate];
}
/* OCR 引擎（同步 OCRSnap）：保温开关/立即预热/状态/诊断图 */
- (void)toggleKeepwarm:(NSButton *)sender {
    BOOL on = sender.state == NSControlStateValueOn;
    BOOL ok = bs_config_set(@"ocr_keepwarm", @(on));
    bs_settings_log([NSString stringWithFormat:
        @"ocr_keepwarm set %d ok=%d via settings", on, ok]);
    extern void bsocr_keepwarm_reschedule(void);
    bsocr_keepwarm_reschedule(); /* 开关即时生效，不等下一周期 */
    [self refreshOCR];
}
- (void)warmNow:(id)sender {
    (void)sender;
    extern int bsocr_warm_up(void);
    bs_settings_log(@"ocr warm now via settings");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        int rc = bsocr_warm_up();
        bs_settings_log([NSString stringWithFormat:
            @"ocr warm now done rc=%d", rc]);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshOCR];
        });
    });
}
- (void)openOCRDiag:(id)sender {
    (void)sender;
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Logs/BloodSnap-ocr-last"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSWorkspace sharedWorkspace]
        openURL:[NSURL fileURLWithPath:dir]];
    bs_settings_log(@"open ocr diagnostics via settings");
}
- (void)refreshOCR {
    if (self.keepwarmToggle)
        self.keepwarmToggle.state =
            bs_config_bool_default(@"ocr_keepwarm", YES)
                ? NSControlStateValueOn : NSControlStateValueOff;
    if (self.ocrStateValue) {
        extern void bsocr_engine_state(char *buf, size_t cap);
        char buf[512];
        bsocr_engine_state(buf, sizeof(buf));
        self.ocrStateValue.stringValue =
            [NSString stringWithUTF8String:buf];
    }
}
- (void)openLog:(id)sender {
    (void)sender;
    NSString *path = [NSHomeDirectory()
        stringByAppendingPathComponent:@"Library/Logs/BloodSnap.log"];
    [[NSFileManager defaultManager] createFileAtPath:path contents:nil
                                          attributes:nil];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:path]];
    bs_settings_log(@"open log via settings");
}
- (void)openRepo:(id)sender {
    (void)sender;
    [[NSWorkspace sharedWorkspace]
        openURL:[NSURL URLWithString:@"https://github.com/waityan/bloodsnap"]];
    bs_settings_log(@"open repo via settings");
}
- (void)refreshGeneral {
    if (self.saveDirField)
        self.saveDirField.stringValue = bs_config_save_dir();
    BOOL jpg = bs_config_save_format_jpg();
    for (NSButton *b in self.formatButtons)
        b.state = (b.tag == (jpg ? 1 : 0)) ? NSControlStateValueOn
                                           : NSControlStateValueOff;
    int def = bs_default_overlay_action();
    int defIdx = def == BS_OVERLAY_SAVE ? 1 : def == BS_OVERLAY_PIN ? 2 : 0;
    for (NSButton *b in self.defaultButtons)
        b.state = (b.tag == defIdx) ? NSControlStateValueOn
                                    : NSControlStateValueOff;
    int delay = bs_delay_seconds();
    for (NSButton *b in self.delayButtons)
        b.state = (b.tag == delay) ? NSControlStateValueOn
                                   : NSControlStateValueOff;
}
- (void)refreshAnnotate {
    int ci = 0, wi = 1; bool filled = false;
    bs_annotate_defaults(&ci, &wi, &filled);
    for (NSButton *b in self.colorButtons) {
        BOOL sel = b.tag == ci;
        b.layer.borderWidth = sel ? 2.5 : 1;
        b.layer.borderColor = sel
            ? [NSColor colorWithSRGBRed:0 green:0.4 blue:0.8 alpha:1].CGColor
            : [NSColor separatorColor].CGColor;
    }
    for (NSButton *b in self.widthButtons)
        b.state = (b.tag == wi) ? NSControlStateValueOn
                                : NSControlStateValueOff;
    for (NSButton *b in self.fillButtons)
        b.state = (b.tag == (filled ? 1 : 0)) ? NSControlStateValueOn
                                               : NSControlStateValueOff;
}
- (void)refreshAll {
    [self refreshTitles];
    [self refreshUrlToggle];
    [self refreshAutostart];
    [self refreshGeneral];
    [self refreshAnnotate];
    [self refreshOCR];
    if (self.languageValue)
        self.languageValue.stringValue = bs_lang_is_zh()
            ? BS_L(@"中文（跟随系统）", @"Chinese (follows system)")
            : BS_L(@"英文（跟随系统）", @"English (follows system)");
}
@end

static BSHotkeySettingsController *g_settings = nil;
/* 集成层自验用：证据模式下建窗但不激活/不置前（离屏渲染截图）。 */
static bool g_settings_evidence_mode = false;

/* 设置窗关即销毁（内存优化）：旧版控制器+窗口常驻，图层/backing
   关闭后仍占 footprint；重开走 bs_show_hotkey_settings 重建。 */
static void bs_settings_destroy(void) {
    if (!g_settings) return;
    NSWindow *window = g_settings.window;
    g_settings = nil;
    if (window) {
        window.delegate = nil;
        [window orderOut:nil];
        window.contentView = nil;
        [window close];
    }
    bs_mem_relief("settings-closed");
}

static NSTextField *bs_settings_label(NSString *text, CGFloat x, CGFloat y,
                                      CGFloat w, NSView *parent) {
    NSTextField *l = [NSTextField labelWithString:text];
    l.frame = NSMakeRect(x, y, w, 20);
    l.font = [NSFont systemFontOfSize:13];
    [parent addSubview:l];
    return l;
}
static void bs_settings_section(NSString *title, CGFloat y, CGFloat width,
                                NSView *parent) {
    NSTextField *l = [NSTextField labelWithString:title];
    l.frame = NSMakeRect(20, y, width - 40, 22);
    l.font = [NSFont boldSystemFontOfSize:15];
    [parent addSubview:l];
    NSView *line = [[NSView alloc]
        initWithFrame:NSMakeRect(20, y - 6, width - 40, 1)];
    line.wantsLayer = YES;
    line.layer.backgroundColor = [NSColor separatorColor].CGColor;
    [parent addSubview:line];
}
static BSOpaqueButton *bs_settings_choice(NSString *title, CGFloat x,
                                          CGFloat y, CGFloat w, NSInteger tag,
                                          SEL action, id target,
                                          NSView *parent) {
    BSOpaqueButton *b = [BSOpaqueButton
        buttonWithFrame:NSMakeRect(x, y, w, 28) title:title
                 target:target action:action];
    b.tag = tag;
    b.font = [NSFont systemFontOfSize:13];
    b.buttonType = NSButtonTypePushOnPushOff;
    [parent addSubview:b];
    return b;
}

/* 集成层授权状态（与面板/权限窗同口径：CGPreflight + AXIsProcessTrusted）。 */
extern int bs_app_permission_status(void);

/* 设置窗滚到顶部并记 frame 日志。
   根因（2026-12-30 用户报真窗空白、离屏证据正常）：旧代码
   scrollToPoint:(0, docH) 把 clip 原点推到文档顶边之外整整一个
   视口高（正确值是 docH - clipHeight），真窗初开视口落在文档
   上方空白区；证据渲染直渲 docView 绕过 scroll，故证据正常。
   这里钉死 scroll/doc frame 后按 clip 高度滚顶，并记日志核对。 */
static void bs_settings_scroll_top(BSHotkeySettingsController *c,
                                   const char *when) {
    NSScrollView *scroll = c.scrollView;
    if (!scroll || !c.window) return;
    NSRect contentRect =
        [c.window contentRectForFrameRect:c.window.frame];
    scroll.frame = NSMakeRect(0, 0, contentRect.size.width,
                              contentRect.size.height);
    NSView *doc = scroll.documentView;
    if (doc) doc.frame = NSMakeRect(0, 0, 560, 1330);
    [scroll layoutSubtreeIfNeeded];
    CGFloat clipH = scroll.contentView.bounds.size.height;
    CGFloat topY = MAX(0, 1330 - clipH);
    [scroll.contentView scrollToPoint:NSMakePoint(0, topY)];
    [scroll reflectScrolledClipView:scroll.contentView];
    int tcc = bs_app_permission_status();
    bs_settings_log([NSString stringWithFormat:
        @"settings shown when=%s window_frame=%.0f,%.0f %.0fx%.0f "
        @"content=%.0fx%.0f scroll_frame=%.0f,%.0f %.0fx%.0f "
        @"document_frame=%.0f,%.0f %.0fx%.0f clip_bounds=%.0f,%.0f %.0fx%.0f "
        @"auth screen=%d ax=%d",
        when,
        c.window.frame.origin.x, c.window.frame.origin.y,
        c.window.frame.size.width, c.window.frame.size.height,
        c.window.contentView.bounds.size.width,
        c.window.contentView.bounds.size.height,
        scroll.frame.origin.x, scroll.frame.origin.y,
        scroll.frame.size.width, scroll.frame.size.height,
        doc.frame.origin.x, doc.frame.origin.y,
        doc.frame.size.width, doc.frame.size.height,
        scroll.contentView.bounds.origin.x,
        scroll.contentView.bounds.origin.y,
        scroll.contentView.bounds.size.width,
        scroll.contentView.bounds.size.height,
        (tcc & 1) != 0, (tcc & 2) != 0]);
}

bool bs_settings_is_visible(void) {
    /* 挂着 sheet（选保存目录）时 Esc 归 sheet，设置窗不算
       Esc 状态；证据模式建窗不显示，isVisible 本就为假。 */
    return g_settings && g_settings.window &&
           g_settings.window.isVisible &&
           !g_settings.window.attachedSheet;
}
int bs_settings_esc(void) {
    if (!bs_settings_is_visible()) return 0;
    for (BSHotkeyRecorderButton *b in g_settings.recorders) {
        if (b.recording) {
            [b cancelRecording];
            return 1;
        }
    }
    bs_settings_destroy();
    bs_esc_state_changed();
    return 2;
}

/* 截图触发时隐藏设置窗（2026-12-31 用户报设置开着截图它在最上层）：
   设置窗普通层级，但会进冻结帧、且 app 激活后压在其他应用上。
   orderOut 不销毁、不自动恢复（菜单/面板重开即回）；录制中先取消
   恢复全局热键。操作面板保留旧行为（可截进图），不在此隐藏。 */
bool bs_settings_hide_for_capture(void) {
    if (!g_settings || !g_settings.window ||
        !g_settings.window.isVisible) return false;
    for (BSHotkeyRecorderButton *b in g_settings.recorders)
        if (b.recording) [b cancelRecording];
    [g_settings.window orderOut:nil];
    bs_settings_log(@"settings hidden for capture (not restored)");
    bs_esc_state_changed();
    return true;
}

void bs_show_hotkey_settings(BSHotkeyTable *table, BSHotkeyCallback hotkey_cb,
                             void *hotkey_ctx,
                             BSHotkeyChangeCallback on_change,
                             void *change_ctx) {
    if (!g_settings) g_settings = [[BSHotkeySettingsController alloc] init];
    BSHotkeySettingsController *c = g_settings;
    c.table = table;
    c.hotkeyCb = hotkey_cb;
    c.hotkeyCtx = hotkey_ctx;
    c.onChange = on_change;
    c.changeCtx = change_ctx;
    if (c.window) {
        [c refreshAll];
        if (!g_settings_evidence_mode) {
            [NSApp activateIgnoringOtherApps:YES];
            [c.window makeKeyAndOrderFront:nil];
        }
        bs_settings_scroll_top(c, "reopen");
        bs_esc_state_changed();
        return;
    }
    CGFloat width = 560, docH = 1370;
    NSWindow *window = [[BSSettingsEscWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, width, 760)
                  styleMask:NSWindowStyleMaskTitled |
                            NSWindowStyleMaskClosable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    window.title = BS_L(@"BloodSnap 设置", @"BloodSnap Settings");
    /* 设置窗永不进截图（2026-12-31 用户报截图时它在最上层）：
       触发时 orderOut 隐藏 + 抓屏过滤排除双保险，防窗口服务
       isOnScreen 竞态把隐藏中的设置窗留在冻结帧。面板不标。 */
    bs_transient_mark(window, @"settings");
    window.delegate = c;
    window.releasedWhenClosed = NO;
    /* 固定尺寸：内容按 560 宽排版，防真窗被 resize 后内容挤出/留白。 */
    window.minSize = window.frame.size;
    window.maxSize = window.frame.size;
    NSScrollView *scroll = [[NSScrollView alloc]
        initWithFrame:NSMakeRect(0, 0, width, 760)];
    scroll.hasVerticalScroller = YES;
    scroll.hasHorizontalScroller = NO;
    scroll.autohidesScrollers = YES;
    scroll.drawsBackground = NO;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    NSView *content = [[NSView alloc]
        initWithFrame:NSMakeRect(0, 0, width, docH)];
    scroll.documentView = content;
    window.contentView = scroll;
    c.docView = content;
    c.scrollView = scroll;

    CGFloat y = docH - 44; /* 自上而下排版游标（行顶） */
    NSTextField *title = [NSTextField
        labelWithString:BS_L(@"BloodSnap 设置", @"BloodSnap Settings")];
    title.frame = NSMakeRect(20, y, width - 40, 26);
    title.font = [NSFont boldSystemFontOfSize:19];
    [content addSubview:title];
    y -= 30;
    NSTextField *sub = [NSTextField labelWithString:
        BS_L(@"所有修改即时生效并保存到配置文件。",
             @"Changes take effect immediately and are saved to the config file.")];
    sub.frame = NSMakeRect(20, y, width - 40, 18);
    sub.font = [NSFont systemFontOfSize:12];
    sub.textColor = [NSColor secondaryLabelColor];
    [content addSubview:sub];

    /* 1 快捷键 */
    y -= 44;
    bs_settings_section(BS_L(@"快捷键", @"Keyboard Shortcuts"), y, width, content);
    y -= 28;
    NSTextField *hint = [NSTextField labelWithString:
        BS_L(@"点右侧按钮后按下新组合键即绑定（录制时全局热键暂停）；冲突可交换或强制绑定。",
             @"Click a button, then press the new combination (global hotkeys pause while recording). Conflicts can be swapped or forced.")];
    hint.frame = NSMakeRect(20, y - 14, width - 40, 32);
    hint.font = [NSFont systemFontOfSize:12];
    hint.textColor = [NSColor secondaryLabelColor];
    hint.maximumNumberOfLines = 2;
    hint.lineBreakMode = NSLineBreakByWordWrapping;
    [content addSubview:hint];
    y -= 34;
    c.recorders = [NSMutableArray array];
    c.statuses = [NSMutableArray array];
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        y -= 36;
        bs_settings_label([NSString stringWithUTF8String:bs_action_name(i)],
                          20, y + 4, 170, content);
        BSHotkeyRecorderButton *btn =
            [[BSHotkeyRecorderButton alloc] initWithFrame:
                NSMakeRect(198, y + 2, 160, 28)];
        btn.actionId = i;
        __weak BSHotkeySettingsController *weak_c = c;
        btn.onRecord = ^(int action, BSChord chord) {
            [weak_c recordAction:action chord:chord];
        };
        btn.onBegin = ^(int action) { [weak_c beginRecording:action]; };
        btn.onCancel = ^(int action) {
            (void)action;
            [weak_c resumeHotkeysIfIdle];
        };
        [content addSubview:btn];
        [c.recorders addObject:btn];
        NSTextField *status = [NSTextField labelWithString:@""];
        status.frame = NSMakeRect(368, y + 4, width - 388, 32);
        status.font = [NSFont systemFontOfSize:11];
        status.maximumNumberOfLines = 2;
        status.lineBreakMode = NSLineBreakByWordWrapping;
        [content addSubview:status];
        [c.statuses addObject:status];
    }
    y -= 40;
    BSOpaqueButton *reset = [BSOpaqueButton
        buttonWithFrame:NSMakeRect(20, y, 150, 28)
                  title:BS_L(@"恢复默认快捷键", @"Reset Hotkeys")
                 target:c action:@selector(resetDefaults:)];
    reset.font = [NSFont systemFontOfSize:13];
    [content addSubview:reset];

    /* 2 通用 */
    y -= 52;
    bs_settings_section(BS_L(@"通用", @"General"), y, width, content);
    y -= 36;
    NSButton *autostart = [NSButton
        checkboxWithTitle:BS_L(@"开机自启", @"Launch at login")
                   target:c action:@selector(toggleAutostart:)];
    autostart.frame = NSMakeRect(20, y, 170, 22);
    [content addSubview:autostart];
    c.autostartToggle = autostart;
    c.autostartStatus = bs_settings_label(@"", 198, y, width - 218, content);
    c.autostartStatus.textColor = [NSColor secondaryLabelColor];
    y -= 40;
    bs_settings_label(BS_L(@"保存目录", @"Save Folder"), 20, y + 4, 170, content);
    NSTextField *dirField = [[NSTextField alloc]
        initWithFrame:NSMakeRect(198, y + 2, 222, 26)];
    dirField.editable = NO;
    dirField.selectable = YES;
    dirField.font = [NSFont systemFontOfSize:12];
    dirField.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [content addSubview:dirField];
    c.saveDirField = dirField;
    BSOpaqueButton *choose = [BSOpaqueButton
        buttonWithFrame:NSMakeRect(430, y + 1, 110, 28)
                  title:BS_L(@"选择目录…", @"Choose…")
                 target:c action:@selector(chooseSaveDir:)];
    choose.font = [NSFont systemFontOfSize:13];
    [content addSubview:choose];
    y -= 40;
    bs_settings_label(BS_L(@"保存格式", @"Save Format"), 20, y + 4, 170, content);
    c.formatButtons = [NSMutableArray array];
    [c.formatButtons addObject:bs_settings_choice(
        @"PNG", 198, y, 84, 0, @selector(pickFormat:), c, content)];
    [c.formatButtons addObject:bs_settings_choice(
        @"JPG", 290, y, 84, 1, @selector(pickFormat:), c, content)];
    NSTextField *jpgNote = bs_settings_label(
        BS_L(@"JPG 质量 0.85", @"JPG quality 0.85"), 386, y + 4, 154, content);
    jpgNote.font = [NSFont systemFontOfSize:12];
    jpgNote.textColor = [NSColor secondaryLabelColor];
    y -= 40;
    bs_settings_label(BS_L(@"截图后默认动作", @"Default Action"),
                      20, y + 4, 170, content);
    c.defaultButtons = [NSMutableArray array];
    NSArray<NSString *> *defNames = @[BS_L(@"复制", @"Copy"),
                                      BS_L(@"保存", @"Save"),
                                      BS_L(@"贴图", @"Pin")];
    for (int i = 0; i < 3; i++)
        [c.defaultButtons addObject:bs_settings_choice(
            defNames[i], 198 + i * 92, y, 84, i,
            @selector(pickDefaultAction:), c, content)];
    y -= 26;
    NSTextField *defNote = [NSTextField labelWithString:
        BS_L(@"框选后按回车执行默认动作，双击选区恒复制；工具条各按钮不变。",
             @"Enter runs the default action; double-clicking the selection always copies. Toolbar buttons are unchanged.")];
    defNote.frame = NSMakeRect(198, y - 12, width - 218, 30);
    defNote.font = [NSFont systemFontOfSize:12];
    defNote.textColor = [NSColor secondaryLabelColor];
    defNote.maximumNumberOfLines = 2;
    defNote.lineBreakMode = NSLineBreakByWordWrapping;
    [content addSubview:defNote];
    y -= 24;
    y -= 16;
    bs_settings_label(BS_L(@"延迟截图秒数", @"Capture Delay"),
                      20, y + 4, 170, content);
    c.delayButtons = [NSMutableArray array];
    int delayOpts[3] = {3, 5, 10};
    for (int i = 0; i < 3; i++)
        [c.delayButtons addObject:bs_settings_choice(
            [NSString stringWithFormat:BS_L(@"%d 秒", @"%ds"),
                                       delayOpts[i]],
            198 + i * 92, y, 84, delayOpts[i],
            @selector(pickDelay:), c, content)];

    /* 3 标注 */
    y -= 44;
    bs_settings_section(BS_L(@"标注", @"Annotation"), y, width, content);
    y -= 40;
    bs_settings_label(BS_L(@"默认颜色", @"Default Color"), 20, y + 2, 170, content);
    c.colorButtons = [NSMutableArray array];
    for (int i = 0; i < ANN_PALETTE_COUNT; i++) {
        NSButton *b = [[NSButton alloc]
            initWithFrame:NSMakeRect(198 + i * 30, y, 24, 24)];
        b.bordered = NO;
        b.title = @"";
        b.tag = i;
        b.target = c;
        b.action = @selector(pickAnnotateColor:);
        AnnColor col = ANN_PALETTE[i];
        b.wantsLayer = YES;
        b.layer.backgroundColor = [NSColor colorWithRed:col.r/255.0
            green:col.g/255.0 blue:col.b/255.0 alpha:1].CGColor;
        b.layer.cornerRadius = 5;
        b.layer.borderWidth = 1;
        b.layer.borderColor = [NSColor separatorColor].CGColor;
        [content addSubview:b];
        [c.colorButtons addObject:b];
    }
    y -= 40;
    bs_settings_label(BS_L(@"默认线宽", @"Default Width"), 20, y + 4, 170, content);
    c.widthButtons = [NSMutableArray array];
    for (int i = 0; i < ANN_WIDTHS_COUNT; i++)
        [c.widthButtons addObject:bs_settings_choice(
            [NSString stringWithFormat:@"%g", ANN_WIDTHS[i]],
            198 + i * 56, y, 48, i, @selector(pickAnnotateWidth:),
            c, content)];
    y -= 40;
    bs_settings_label(BS_L(@"矩形/椭圆", @"Rectangle / Ellipse"),
                      20, y + 4, 170, content);
    c.fillButtons = [NSMutableArray array];
    [c.fillButtons addObject:bs_settings_choice(
        BS_L(@"描边", @"Stroke"), 198, y, 84, 0,
        @selector(pickAnnotateFill:), c, content)];
    [c.fillButtons addObject:bs_settings_choice(
        BS_L(@"填充", @"Fill"), 290, y, 84, 1,
        @selector(pickAnnotateFill:), c, content)];

    /* 4 OCR 引擎（同步 OCRSnap 保温/状态/诊断） */
    y -= 52;
    bs_settings_section(BS_L(@"OCR 引擎", @"OCR Engine"), y, width, content);
    y -= 36;
    NSButton *keepwarm = [NSButton
        checkboxWithTitle:BS_L(@"保持预热（防识别突然卡几十秒）",
                               @"Keep engine warm (avoids sudden 30s+ stalls)")
                   target:c action:@selector(toggleKeepwarm:)];
    keepwarm.frame = NSMakeRect(20, y, width - 40, 22);
    [content addSubview:keepwarm];
    c.keepwarmToggle = keepwarm;
    y -= 32;
    c.ocrStateValue = bs_settings_label(@"", 20, y, width - 40, content);
    c.ocrStateValue.textColor = [NSColor secondaryLabelColor];
    y -= 40;
    BSOpaqueButton *warmNow = [BSOpaqueButton
        buttonWithFrame:NSMakeRect(20, y, 150, 28)
                  title:BS_L(@"立即预热引擎", @"Warm Up Now")
                 target:c action:@selector(warmNow:)];
    warmNow.font = [NSFont systemFontOfSize:13];
    [content addSubview:warmNow];
    BSOpaqueButton *diag = [BSOpaqueButton
        buttonWithFrame:NSMakeRect(182, y, 220, 28)
                  title:BS_L(@"查看最近一次识别的图", @"Last OCR Image && Text")
                 target:c action:@selector(openOCRDiag:)];
    diag.font = [NSFont systemFontOfSize:13];
    [content addSubview:diag];
    y -= 26;
    NSTextField *ocrNote = [NSTextField labelWithString:
        BS_L(@"识别语言可在 config.json 的 ocr_languages 配置（如 zh-Hans,ja-JP,en-US），中文自动优先。",
             @"Recognition languages: ocr_languages in config.json (e.g. zh-Hans,ja-JP,en-US); Chinese is promoted first.")];
    ocrNote.frame = NSMakeRect(20, y - 14, width - 40, 32);
    ocrNote.font = [NSFont systemFontOfSize:12];
    ocrNote.textColor = [NSColor secondaryLabelColor];
    ocrNote.maximumNumberOfLines = 2;
    ocrNote.lineBreakMode = NSLineBreakByWordWrapping;
    [content addSubview:ocrNote];
    y -= 22;

    /* 5 高级 */
    y -= 52;
    bs_settings_section(BS_L(@"高级", @"Advanced"), y, width, content);
    y -= 36;
    NSButton *urlToggle = [NSButton
        checkboxWithTitle:BS_L(@"允许 URL 动作触发（bloodsnap://action/…）",
                               @"Allow URL actions (bloodsnap://action/…)")
                   target:c action:@selector(toggleUrlActions:)];
    urlToggle.frame = NSMakeRect(20, y, width - 40, 22);
    [content addSubview:urlToggle];
    c.urlToggle = urlToggle;
    y -= 24;
    NSTextField *risk = [NSTextField labelWithString:
        BS_L(@"开启后其他 app/网页可通过 URL 触发截图，默认关；面板与设置 URL 不受此开关限制。",
             @"When on, other apps and web pages can trigger captures via URL. Off by default; panel and settings URLs are not affected.")];
    risk.frame = NSMakeRect(20, y - 16, width - 40, 34);
    risk.font = [NSFont systemFontOfSize:12];
    risk.textColor = [NSColor secondaryLabelColor];
    risk.maximumNumberOfLines = 2;
    risk.lineBreakMode = NSLineBreakByWordWrapping;
    [content addSubview:risk];
    y -= 44;
    bs_settings_label(BS_L(@"界面语言", @"Language"), 20, y + 4, 170, content);
    c.languageValue = bs_settings_label(@"", 198, y + 4, width - 218, content);
    y -= 40;
    BSOpaqueButton *openLog = [BSOpaqueButton
        buttonWithFrame:NSMakeRect(20, y, 150, 28)
                  title:BS_L(@"打开日志", @"Open Log")
                 target:c action:@selector(openLog:)];
    openLog.font = [NSFont systemFontOfSize:13];
    [content addSubview:openLog];
    y -= 52;
    bs_settings_label(BS_L(@"关于", @"About"), 20, y + 4, 170, content);
    NSTextField *about = bs_settings_label(
        BS_L(@"BloodSnap 0.3.13 小截图工具", @"BloodSnap 0.3.13 screenshot tool"),
        198, y + 4, width - 218, content);
    about.font = [NSFont systemFontOfSize:13];
    y -= 36;
    BSOpaqueButton *repo = [BSOpaqueButton
        buttonWithFrame:NSMakeRect(198, y, 342, 28)
                  title:@"https://github.com/waityan/bloodsnap"
                 target:c action:@selector(openRepo:)];
    repo.font = [NSFont systemFontOfSize:13];
    [content addSubview:repo];

    c.window = window;
    [c refreshAll];
    [window center];
    if (!g_settings_evidence_mode) {
        [NSApp activateIgnoringOtherApps:YES];
        [window makeKeyAndOrderFront:nil];
    }
    /* 打开时滚到顶部（非 flipped 文档：clip 原点 = docH - clipH，
       不是 docH，旧值把视口推到文档外导致真窗空白）。 */
    bs_settings_scroll_top(c, "build");
    if (!g_settings_evidence_mode) bs_esc_state_changed();
}

/* 集成自验：离屏渲染快捷键设置窗内容为 PNG，不激活不置前。
   dark=0/1 深浅两档证据（按钮实色对比度核查）。 */
bool bs_settings_render_evidence_dark(const char *path, BSHotkeyTable *table,
                                      BSHotkeyCallback hotkey_cb,
                                      void *hotkey_ctx, bool dark) {
    g_settings_evidence_mode = true;
    bs_show_hotkey_settings(table, hotkey_cb, hotkey_ctx, NULL, NULL);
    g_settings_evidence_mode = false;
    if (!g_settings || !g_settings.window) return false;
    [g_settings refreshAll];
    NSView *content = g_settings.docView ?: g_settings.window.contentView;
    content.appearance = [NSAppearance appearanceNamed:
        dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    content.wantsLayer = YES;
    content.layer.backgroundColor = dark
        ? [NSColor colorWithSRGBRed:30/255.0 green:30/255.0 blue:32/255.0 alpha:1].CGColor
        : [NSColor colorWithSRGBRed:236/255.0 green:236/255.0 blue:238/255.0 alpha:1].CGColor;
    [content layoutSubtreeIfNeeded];
    [content displayIfNeeded];
    NSBitmapImageRep *rep =
        [content bitmapImageRepForCachingDisplayInRect:content.bounds];
    if (!rep) return false;
    [content cacheDisplayInRect:content.bounds toBitmapImageRep:rep];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG
                                    properties:@{}];
    content.appearance = nil;
    BOOL ok = png && [png writeToFile:[NSString stringWithUTF8String:path]
                           atomically:YES];
    bs_settings_destroy(); /* 证据窗不常驻 */
    return ok;
}
bool bs_settings_render_evidence(const char *path, BSHotkeyTable *table,
                                 BSHotkeyCallback hotkey_cb, void *hotkey_ctx) {
    return bs_settings_render_evidence_dark(path, table, hotkey_cb,
                                            hotkey_ctx, false);
}

/* 框选工具条离屏证据：忙碌彩色底图 + 选区 + 工具条，证明按钮实色不透底。
   不建真浮层窗、不触发 TCC。 */
@interface BSEvidenceBackdropView : NSView
@end
@implementation BSEvidenceBackdropView
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSArray<NSColor *> *cols = @[
        [NSColor systemRedColor], [NSColor systemOrangeColor],
        [NSColor systemYellowColor], [NSColor systemGreenColor],
        [NSColor systemBlueColor], [NSColor systemPurpleColor]];
    CGFloat w = self.bounds.size.width / cols.count;
    for (NSUInteger i = 0; i < cols.count; i++) {
        [cols[i] setFill];
        NSRectFill(NSMakeRect(i * w, 0, w + 1, self.bounds.size.height));
    }
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont boldSystemFontOfSize:28],
        NSForegroundColorAttributeName: [NSColor whiteColor]};
    [BS_L(@"底图文字不应透过按钮 ABCDEFG 1234567890",
         @"Backdrop text must not show through buttons ABCDEFG 1234567890")
        drawAtPoint:NSMakePoint(24, self.bounds.size.height - 52)
     withAttributes:attrs];
    [BS_L(@"底图文字不应透过按钮 ABCDEFG 1234567890",
         @"Backdrop text must not show through buttons ABCDEFG 1234567890")
        drawAtPoint:NSMakePoint(24, 96) withAttributes:attrs];
}
@end
bool bs_overlay_render_evidence(const char *path, bool dark) {
    NSRect frame = NSMakeRect(0, 0, 760, 420);
    BSEvidenceBackdropView *backdrop =
        [[BSEvidenceBackdropView alloc] initWithFrame:frame];
    BSOverlayView *overlay = [[BSOverlayView alloc] initWithFrame:frame
                                                             mode:BS_OVERLAY_MODE_OCR];
    overlay.appearance = [NSAppearance appearanceNamed:
        dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    overlay.selection = (BSRect){120, 70, 520, 240};
    overlay.hasSelection = YES;
    [overlay showEvidenceSnapLines]; /* 吸附参考线证据 */
    [backdrop addSubview:overlay];
    [overlay layoutToolbar];
    [overlay refreshOverlay];
    [backdrop layoutSubtreeIfNeeded];
    [backdrop displayIfNeeded];
    NSBitmapImageRep *rep =
        [backdrop bitmapImageRepForCachingDisplayInRect:backdrop.bounds];
    if (!rep) return false;
    [backdrop cacheDisplayInRect:backdrop.bounds toBitmapImageRep:rep];
    if (!dark) {
        /* 回车映射自检（离屏，不真关浮层）：OCR 模式 Return 应映射
           action=4(BS_OVERLAY_OCR)、普通模式小键盘 Enter 映射默认
           动作；finish 因非当前浮层被守卫忽略，日志三行可核。 */
        [overlay enterFinishWithKeyCode:36 via:"selftest"];
        BSOverlayView *normal = [[BSOverlayView alloc]
            initWithFrame:frame mode:BS_OVERLAY_MODE_NORMAL];
        normal.selection = (BSRect){120, 70, 520, 240};
        normal.hasSelection = YES;
        [normal enterFinishWithKeyCode:76 via:"selftest"];
    }
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG
                                    properties:@{}];
    return png && [png writeToFile:[NSString stringWithUTF8String:path]
                        atomically:YES];
}
