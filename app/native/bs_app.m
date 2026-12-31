/* bs_app.m — BloodSnap 集成层：菜单栏常驻、事件队列、标注窗 UI、toast。
 * 五模块接线：capture（热键/浮层/抓图/设置窗）、pin（贴图出口）、
 * annotate（C 核心渲染 + 本层工具栏）、OCR/拼接由 Blood 主程序编排。
 * 权限：启动与抓屏动作前检查，无权限主动请求（用户令 2026-12-30）；
 * --selftest 不触发 TCC 弹窗。
 */
#import <AppKit/AppKit.h>
#import <CoreText/CoreText.h>
#import <Carbon/Carbon.h>
#import <ApplicationServices/ApplicationServices.h>
#include "bs_app.h"
#include "bs_esc.h"
#include "bs_capture.h"
#include "bs_i18n.h"
#include "pin_shim.h"
#include "annotate.h"
#include "annotate_text_shim.h"
#import "bs_opaque_button.h"
#import "bs_transient.h"
#include <string.h>
#include <time.h>
#include <unistd.h>

/* ================= 日志 ================= */
static NSString *bs_log_path(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"BloodSnap.log"];
}
static void bs_log_rotate_if_needed(NSString *path) {
    /* 轮转防无限涨：超 2MB 挪为 BloodSnap.log.1（只留一份） */
    NSDictionary *attrs = [[NSFileManager defaultManager]
        attributesOfItemAtPath:path error:nil];
    if ([attrs[NSFileSize] unsignedLongLongValue] > 2 * 1024 * 1024) {
        NSString *old = [path stringByAppendingString:@".1"];
        [[NSFileManager defaultManager] removeItemAtPath:old error:nil];
        [[NSFileManager defaultManager] moveItemAtPath:path toPath:old
                                                 error:nil];
    }
}
/* 日志追加写：writeData:error: + @try/@catch 双保险，写失败静默
   降级绝不崩（2026-12-31 16:38 崩溃：mouseMoved->hover 日志->
   writeData 抛 NSFileHandleOperationException，app 死到 URL 拉起）。
   返回是否写成功（selftest 注入 /dev/full 核失败路径）。 */
static BOOL bs_append_line_to_file(NSString *path, NSString *line) {
    @try {
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            return [line writeToFile:path atomically:YES
                            encoding:NSUTF8StringEncoding error:nil];
        }
        NSError *err = nil;
        unsigned long long endOff = 0;
        BOOL ok = [fh seekToEndReturningOffset:&endOff error:&err] &&
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]
                    error:&err];
        [fh closeAndReturnError:nil];
        return ok;
    } @catch (NSException *e) {
        (void)e;
        return NO;
    }
}
static void bs_log_ns(NSString *msg) {
  @try {
    /* formatter 常驻复用：长截图逐帧日志不再每行 alloc（CPU/内存 churn） */
    static NSDateFormatter *f = nil;
    if (!f) {
        f = [[NSDateFormatter alloc] init];
        f.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    }
    NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                      [f stringFromDate:[NSDate date]], msg];
    NSString *path = bs_log_path();
    static int log_counter = 0;
    if ((++log_counter % 200) == 0) bs_log_rotate_if_needed(path);
    bs_append_line_to_file(path, line); /* 失败静默，stderr 仍出 */
    fprintf(stderr, "%s", line.UTF8String);
  } @catch (NSException *e) { (void)e; /* 日志永不拖崩 app */ }
}
void bs_app_log(const uint8_t *utf8, size_t len) {
    NSString *s = [[NSString alloc] initWithBytes:utf8 length:len
                                         encoding:NSUTF8StringEncoding];
    /* 多线程（OCR 保温/识别/主线程）共写日志，串行化防交错 */
    @synchronized ([NSObject class]) { bs_log_ns(s ?: @"(bad utf8)"); }
}

/* ================= 事件队列 ================= */
typedef struct {
    int code; int32_t a; double x, y, w, h, scale; uint32_t display_id;
} BSEvent;
#define BS_EV_CAP 64
static BSEvent g_events[BS_EV_CAP];
static int g_ev_head = 0, g_ev_tail = 0;
static void bs_enqueue(int code, int32_t a, BSRect r, uint32_t disp, double scale) {
    int next = (g_ev_tail + 1) % BS_EV_CAP;
    if (next == g_ev_head) {
        bs_log_ns([NSString stringWithFormat:
            @"dispatch rejected code=%d a=%d reason=event_queue_full",
            code, a]);
        return;
    }
    g_events[g_ev_tail] = (BSEvent){code, a, r.x, r.y, r.w, r.h, scale, disp};
    g_ev_tail = next;
}
static bool bs_dequeue(BSEvent *out) {
    if (g_ev_head == g_ev_tail) return false;
    *out = g_events[g_ev_head];
    g_ev_head = (g_ev_head + 1) % BS_EV_CAP;
    return true;
}

int bs_app_wait_event(int32_t *a, double *x, double *y, double *w, double *h,
                      uint32_t *display_id, double *scale) {
    for (;;) {
        bs_esc_poll(); /* Esc 边沿：退最上层状态（可能入队取消事件） */
        BSEvent ev;
        if (bs_dequeue(&ev)) {
            *a = ev.a; *x = ev.x; *y = ev.y; *w = ev.w; *h = ev.h;
            *display_id = ev.display_id; *scale = ev.scale;
            return ev.code;
        }
        /* 空闲降频（CPU 优化）：阻塞等事件 1s，热键/URL/定时器
           照常即时唤醒；有 Esc 状态时 30ms 轮询定时器在等待内
           触发。不再超时后额外 runMode 空转。 */
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                        untilDate:[NSDate dateWithTimeIntervalSinceNow:1.0]
                                           inMode:NSDefaultRunLoopMode
                                          dequeue:YES];
        if (e) [NSApp sendEvent:e];
    }
}

/* Esc 快路径窗（面板/权限窗/标注窗）：key 时不等 30ms 轮询，
   汇中央出口 bs_esc_exit_topmost；非 key 时全局轮询同一出口。 */
@interface BSAppEscWindow : NSWindow
@end
@implementation BSAppEscWindow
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

/* ================= 全局状态 ================= */
static BSHotkeyTable g_table;
static int32_t g_hotkey_status[BS_ACTION_COUNT];
static NSStatusItem *g_status_item = nil;
static NSImage *g_status_icon = nil;
static NSData *g_png_stash = nil;

/* 五动作统一入口：热键(code=1)/菜单/操作面板按钮(code=5)/URL 全走此函数，
   Blood 主程序同一分支处理，不另写一套逻辑。source 只记日志区分触发面。
   带 rect 的 URL 动作走 ex 版：code=8，a=动作*16+purpose，rect 为
   显示器内点坐标（全局点坐标换算见 bs_handle_url）。 */
static BOOL bs_permission_ensure(int kind, NSString *context);
static BOOL bs_permission_gate_action(int action, const char *source,
                                      int code, int32_t enqueue_a);
static BOOL g_follow_auto_running = NO;
static void bs_dispatch_action_ex(int action, const char *source, int code,
                                  int32_t enqueue_a, BSRect rect,
                                  uint32_t disp, double scale,
                                  NSString *extra) {
    if (!bs_permission_gate_action(action, source, code, enqueue_a)) {
        bs_log_ns([NSString stringWithFormat:
            @"dispatch blocked action=%d source=%s reason=permission%@",
            action, source, extra ?: @""]);
        return;
    }
    bs_log_ns([NSString stringWithFormat:@"dispatch action=%d source=%s%@",
               action, source, extra ?: @""]);
    /* 截图类动作先隐藏设置窗（不进冻结帧、不压最上层）；
       贴图不抓屏不动。面板保留可截进图旧行为。 */
    if (action != BS_ACTION_PIN_CLIPBOARD)
        bs_settings_hide_for_capture();
    /* 框选类动作(框选/OCR/滚动截屏,无 rect 直达)在浮层已开时
       再触发:不静默拒绝,主程序 show_overlay 关闭旧浮层重开。 */
    if (code != 8 && bs_overlay_is_open() &&
        (action == BS_ACTION_CAPTURE_REGION || action == BS_ACTION_OCR ||
         action == BS_ACTION_LONG_CAPTURE)) {
        bs_log_ns([NSString stringWithFormat:
            @"dispatch note action=%d source=%s "
            @"reason=overlay_already_open will_close_and_reopen",
            action, source]);
    }
    bs_enqueue(code, enqueue_a, rect, disp, scale);
}
static void bs_dispatch_action(int action, const char *source, int code) {
    bs_dispatch_action_ex(action, source, code, action,
                          (BSRect){0,0,0,0}, 0, 1, nil);
}

/* ================= 延迟截图（2026-12-31 用户「系统级的提示截图不了」）====
   菜单下拉/系统提示在触发截图瞬间会被关闭或消失：延迟 3 秒给用户
   打开要截的菜单/等提示出现，倒计时 toast 每秒提示，到点走正常
   框选入口——冻结帧在那一刻抓，菜单/提示还在画面里进冻结帧。
   入口：状态菜单「延迟截图 3 秒」/ URL action/capture?delay=3。
   倒计时中 Esc 或再次触发 = 取消。toast 是临时窗，抓屏排除，
   不会污染冻结帧。TCC/密码弹窗与锁屏是系统级排除，延迟也截不了
   （README 边界说明）。 */
void bs_app_toast(const uint8_t *utf8, size_t len);
static NSTimer *g_delay_timer = nil;
static int g_delay_remaining = 0;
static int g_delay_total = 0;
static int g_delay_kind = 0; /* 0=SCK 框选 1=系统 screencapture */
static NSString *g_system_rect = nil; /* URL rect 直达（全局点坐标） */
static void bs_delay_toast(NSString *text) {
    bs_app_toast((const uint8_t *)text.UTF8String,
                 strlen(text.UTF8String));
}
static void bs_delayed_capture_cancel(const char *reason, BOOL toast) {
    if (!g_delay_timer) return;
    [g_delay_timer invalidate];
    g_delay_timer = nil;
    bs_log_ns([NSString stringWithFormat:
        @"delayed capture cancelled reason=%s remaining=%d",
        reason, g_delay_remaining]);
    g_delay_remaining = 0;
    if (toast)
        bs_delay_toast(BS_L(@"延迟截图已取消",
                            @"Delayed capture cancelled"));
    bs_esc_state_changed();
}
static void bs_system_capture_fire(void);
static void bs_delayed_capture_start(int seconds, const char *source,
                                     int kind) {
    if (g_delay_timer) { /* 倒计时中再触发 = 取消 */
        bs_delayed_capture_cancel("retrigger", YES);
        return;
    }
    if (seconds < 1) seconds = 1;
    if (seconds > 30) seconds = 30;
    g_delay_total = seconds;
    g_delay_remaining = seconds;
    g_delay_kind = kind;
    bs_log_ns([NSString stringWithFormat:
        @"delayed capture start source=%s delay=%d kind=%s",
        source, seconds, kind == 1 ? "system" : "region"]);
    bs_delay_toast([NSString stringWithFormat:
        BS_L(@"%d 秒后截图…打开要截的菜单（Esc 取消）",
             @"Capturing in %ds… open the menu you want (Esc to cancel)"),
        g_delay_remaining]);
    g_delay_timer = [NSTimer timerWithTimeInterval:1.0 repeats:YES
        block:^(NSTimer *timer) {
        (void)timer;
        g_delay_remaining--;
        if (g_delay_remaining > 0) {
            bs_log_ns([NSString stringWithFormat:
                @"delayed capture tick remaining=%d", g_delay_remaining]);
            bs_delay_toast([NSString stringWithFormat:
                BS_L(@"%d 秒后截图…打开要截的菜单（Esc 取消）",
                     @"Capturing in %ds… open the menu you want (Esc to cancel)"),
                g_delay_remaining]);
            return;
        }
        [g_delay_timer invalidate];
        g_delay_timer = nil;
        bs_log_ns([NSString stringWithFormat:
            @"delayed capture fire delay=%d kind=%s", g_delay_total,
            g_delay_kind == 1 ? "system" : "region"]);
        bs_esc_state_changed();
        if (g_delay_kind == 1) {
            bs_system_capture_fire();
        } else {
            /* 正常框选入口：冻结帧此刻抓，菜单/系统提示进冻结帧 */
            bs_dispatch_action(BS_ACTION_CAPTURE_REGION, "delayed", 5);
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:g_delay_timer
                              forMode:NSRunLoopCommonModes];
    bs_esc_state_changed(); /* Esc 轮询覆盖倒计时 */
}

/* ================= 系统截图路（2026-12-31 用户思路「调用系统的截图，
   再二次处理」）====================================================
   从 BloodSnap 进程内 spawn /usr/sbin/screencapture：TCC 责任进程
   是本 app，借其屏幕录制授权出图（SSH/launchctl 会话无授权实测
   rc=1 could not create image）。全屏落临时文件 -> 进标注窗二次
   处理（标注/脱敏/复制/保存/贴图出口复用标注窗）。不全量替换：
   冻结帧/元素点选/贴边是 SCK 路独有；系统交互选区 -i 与自家浮层
   重复不做。密码弹窗/TCC 弹窗两路都截不了（系统级排除）。
   失败 toast 明说并回退 SCK 框选，不静默。 */
static void bs_system_capture_fire(void) {
    if (!bs_permission_gate_action(BS_ACTION_CAPTURE_REGION,
                                   "system", 5, 0)) {
        bs_log_ns(@"system capture blocked reason=permission");
        return;
    }
    bs_settings_hide_for_capture();
    NSString *rectStr = g_system_rect;
    g_system_rect = nil;
    double scale = 2.0;
    if (!rectStr) {
        /* 鼠标所在屏全屏（全局点坐标，screencapture -R 同系） */
        NSPoint mouse = [NSEvent mouseLocation];
        NSScreen *screen = [NSScreen mainScreen];
        for (NSScreen *sc in [NSScreen screens])
            if (NSPointInRect(mouse, sc.frame)) { screen = sc; break; }
        uint32_t did = [screen.deviceDescription[@"NSScreenNumber"]
                           unsignedIntValue];
        CGRect b = CGDisplayBounds((CGDirectDisplayID)did);
        scale = screen.backingScaleFactor;
        rectStr = [NSString stringWithFormat:@"%.0f,%.0f,%.0f,%.0f",
                   b.origin.x, b.origin.y, b.size.width, b.size.height];
    }
    NSString *tmp = [NSTemporaryDirectory()
        stringByAppendingPathComponent:
            [NSString stringWithFormat:@"bloodsnap-system-%d.png",
                                       getpid()]];
    [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/screencapture"];
    task.arguments = @[@"-x",
                       [@"-R" stringByAppendingString:rectStr], tmp];
    NSPipe *errPipe = [NSPipe pipe];
    task.standardError = errPipe;
    bs_log_ns([NSString stringWithFormat:
        @"system capture spawn screencapture -x -R%@ -> %@", rectStr, tmp]);
    __block BOOL launched = YES;
    @try { [task launch]; }
    @catch (NSException *e) {
        launched = NO;
        bs_log_ns([NSString stringWithFormat:
            @"system capture launch exception %@", e.reason ?: @"?"]);
    }
    if (!launched) {
        bs_delay_toast(BS_L(@"系统截图失败，已回退框选",
                            @"System capture failed; falling back to region"));
        bs_dispatch_action(BS_ACTION_CAPTURE_REGION, "system-fallback", 5);
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [task waitUntilExit];
        NSData *errData = [errPipe.fileHandleForReading
                              readDataToEndOfFile];
        NSString *errStr = [[NSString alloc] initWithData:errData
            encoding:NSUTF8StringEncoding] ?: @"";
        NSData *png = [NSData dataWithContentsOfFile:tmp];
        int rc = task.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            bs_log_ns([NSString stringWithFormat:
                @"system capture done rc=%d bytes=%lu rect=%@ stderr=%@",
                rc, (unsigned long)png.length, rectStr,
                [errStr stringByTrimmingCharactersInSet:
                    [NSCharacterSet whitespaceAndNewlineCharacterSet]]]);
            [[NSFileManager defaultManager] removeItemAtPath:tmp
                                                       error:nil];
            if (rc == 0 && png.length > 0 &&
                bs_app_annotate(png.bytes, png.length, scale)) {
                bs_log_ns(@"system capture -> annotate window opened");
                bs_esc_state_changed();
            } else {
                bs_delay_toast(BS_L(@"系统截图失败，已回退框选",
                    @"System capture failed; falling back to region"));
                bs_dispatch_action(BS_ACTION_CAPTURE_REGION,
                                   "system-fallback", 5);
            }
        });
    });
}
/* URL cancel 状态：长截图运行中置标志，循环泵事件后读到即停。 */
static volatile int g_long_running = 0;
static volatile int g_cancel_flag = 0;
/* 跟拍工具条动作队列（按钮点击置位，Blood 主循环 bs_app_follow_poll 取走） */
static volatile int g_follow_action = 0;
void bs_app_long_begin(void) {
    bs_frozen_release("long-begin"); /* 选区冻结结束，跟拍恢复实时 */
    g_cancel_flag = 0; g_long_running = 1;
    bs_esc_state_changed(); /* 跟拍/长截图状态：Esc 轮询最高优先级 */
}
static NSMutableArray<NSWindow *> *g_long_hidden = nil;
int bs_app_long_prepare(double x, double y, double w, double h,
                        int exempt_url_rect) {
    if (!g_long_hidden) g_long_hidden = [NSMutableArray array];
    /* rect 全局左上原点 -> AppKit 左下原点（主屏高为基准） */
    CGFloat mainH = NSMaxY([NSScreen screens].firstObject.frame);
    NSRect rectAK = NSMakeRect(x, mainH - (y + h), w, h);
    int hidden = 0;
    for (NSWindow *win in [NSApp windows]) {
        if (!win.isVisible) continue;
        /* 跟拍边框/工具条在 rect 外，不进抓帧、不吃滚动事件，不
           隐藏。按登记表 role 识别，不靠中英标题；toast 虽也是临时
           窗仍隐藏（防盖住 rect 中心吃滚动事件）。注意：普通窗
           （面板/设置/标注/贴图）在此仍隐藏——这是滚动清场防吃
           滚动事件/静态窗污染拼接，与静帧抓屏只排除临时窗是两回事，
           会话结束 long_restore 逐窗恢复。 */
        NSString *role = bs_transient_role(win);
        if ([role isEqualToString:@"follow-border"] ||
            [role isEqualToString:@"follow-toolbar"])
            continue;
        if (win.level >= NSStatusWindowLevel) continue; /* 菜单栏项等系统窗不动 */
        NSString *cls = NSStringFromClass(win.class);
        if ([cls containsString:@"StatusBar"]) continue;
        BOOL overlap = NSIntersectsRect(win.frame, rectAK);
        bs_log_ns([NSString stringWithFormat:
            @"long_prepare hide window '%@' class=%@ level=%ld frame=%.0f,%.0f %.0fx%.0f overlaps_rect=%d",
            win.title ?: @"", cls, (long)win.level,
            win.frame.origin.x, win.frame.origin.y,
            win.frame.size.width, win.frame.size.height, overlap]);
        [g_long_hidden addObject:win];
        [win orderOut:nil];
        hidden++;
    }
    pid_t selfPid = [NSProcessInfo processInfo].processIdentifier;
    NSRunningApplication *frontBefore =
        NSWorkspace.sharedWorkspace.frontmostApplication;
    /* 置前真解：找 rect 中心点下最上层非本 app 普通窗（layer 0），
       激活其 owner app。deactivate 本 app 不够：URL 触发时 open 把
       BloodSnap 带到前台，deactivate 后 frontmost 仍记 BloodSnap
       （2026-12-30 00:42 实测），必须显式激活目标 app。
       CGWindowList bounds 为全局左上原点点坐标，与 rect 同系。 */
    CGPoint center = CGPointMake(x + w / 2, y + h / 2);
    pid_t targetPid = 0;
    NSString *targetOwner = nil;
    CGRect targetBounds = CGRectZero;
    CFArrayRef winList = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly |
        kCGWindowListExcludeDesktopElements, kCGNullWindowID);
    if (winList) {
        for (NSDictionary *info in (__bridge NSArray *)winList) {
            if ([info[(id)kCGWindowLayer] intValue] != 0) continue;
            pid_t pid = [info[(id)kCGWindowOwnerPID] intValue];
            if (pid == 0 || pid == selfPid) continue;
            if ([info[(id)kCGWindowAlpha] doubleValue] < 0.01) continue;
            CGRect b = CGRectZero;
            if (!CGRectMakeWithDictionaryRepresentation(
                    (CFDictionaryRef)info[(id)kCGWindowBounds], &b))
                continue;
            if (b.size.width < 20 || b.size.height < 20) continue;
            if (!CGRectContainsPoint(b, center)) continue;
            targetPid = pid;
            targetOwner = info[(id)kCGWindowOwnerName];
            targetBounds = b;
            break; /* 列表前到后序，首个命中即最上层 */
        }
        CFRelease(winList);
    }
    NSRunningApplication *target = targetPid
        ? [NSRunningApplication
              runningApplicationWithProcessIdentifier:targetPid]
        : nil;
    [NSApp deactivate];
    BOOL activateSent = NO;
    if (target) {
        activateSent = [target activateWithOptions:
            NSApplicationActivateIgnoringOtherApps];
    }
    /* 轮询核实 frontmost 变成目标 app（至多 800ms，泵 runloop
       让激活切换落定）。找不到目标窗时退回旧判据：前台不是自己。 */
    NSRunningApplication *frontAfter = frontBefore;
    int waitedMs = 0;
    while (waitedMs <= 800) {
        frontAfter = NSWorkspace.sharedWorkspace.frontmostApplication;
        if (frontAfter && frontAfter.processIdentifier != selfPid &&
            (!targetPid || frontAfter.processIdentifier == targetPid))
            break;
        [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
            beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
        waitedMs += 50;
    }
    BOOL frontOk = frontAfter &&
        frontAfter.processIdentifier != selfPid &&
        (!targetPid || frontAfter.processIdentifier == targetPid);
    const char *gate = frontOk ? "ok"
        : (exempt_url_rect ? "exempt-url" : "abort");
    bs_log_ns([NSString stringWithFormat:
        @"long_prepare hidden=%d target_app=%@ target_pid=%d "
        @"target_owner=%@ target_bounds=%.0f,%.0f %.0fx%.0f "
        @"activate_sent=%d frontmost_before=%@ (%@) "
        @"frontmost_after=%@ (%@) waited_ms=%d front_ok=%d "
        @"front_gate=%s rect=%.0f,%.0f %.0fx%.0f",
        hidden,
        target.localizedName ?: @"(none)", (int)targetPid,
        targetOwner ?: @"(none)",
        targetBounds.origin.x, targetBounds.origin.y,
        targetBounds.size.width, targetBounds.size.height,
        activateSent,
        frontBefore.localizedName ?: @"?",
        frontBefore.bundleIdentifier ?: @"?",
        frontAfter.localizedName ?: @"?",
        frontAfter.bundleIdentifier ?: @"?",
        waitedMs, frontOk, gate, x, y, w, h]);
    if (frontOk || exempt_url_rect) return hidden;
    return -1;
}
int bs_app_long_restore(void) {
    int restored = 0;
    for (NSWindow *win in g_long_hidden) {
        [win orderFrontRegardless];
        restored++;
    }
    [g_long_hidden removeAllObjects];
    if (restored > 0) {
        bs_log_ns([NSString stringWithFormat:@"long_restore restored=%d", restored]);
    }
    return restored;
}
void bs_app_long_end(void) {
    g_long_running = 0;
    bs_app_long_restore(); /* 兜底：主程序漏调 restore 也不留隐藏窗 */
    bs_esc_state_changed();
    bs_mem_relief("long-end"); /* 拼接画布/帧环大块页还系统 */
}
bool bs_app_cancel_requested(void) {
    if (!g_cancel_flag) return false;
    g_cancel_flag = 0;
    return true;
}
void bs_app_pump_events(void) {
    for (;;) {
        NSEvent *e = [NSApp nextEventMatchingMask:NSEventMaskAny
            untilDate:[NSDate distantPast]
               inMode:NSDefaultRunLoopMode dequeue:YES];
        if (!e) break;
        [NSApp sendEvent:e];
    }
    [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode
                           beforeDate:[NSDate distantPast]];
    bs_esc_poll(); /* 长截图循环每轮泵事件顺带 Esc 边沿检测 */
}
static void bs_on_hotkey(int action, void *ctx) {
    (void)ctx;
    bs_dispatch_action(action, "hotkey", 1);
}
/* TCC 只读自查（不触发弹窗）：bit0 屏幕录制 bit1 辅助功能。 */
int bs_app_permission_status(void) {
    int m = 0;
    if (CGPreflightScreenCaptureAccess()) m |= 1;
    if (AXIsProcessTrusted()) m |= 2;
    return m;
}

/* ================= 主动请求权限（2026-12-30 用户令） =================
   遇到没权限就请求：启动查屏幕录制；框选/全屏/OCR/滚动截屏动作前
   查屏幕录制；自动滚动（URL rect auto / 跟拍工具条自动按钮）查
   辅助功能。无权限 -> 系统请求弹窗 + 自家实色提示窗（打开系统
   设置直达隐私页 / 重启 BloodSnap / 稍后），本次动作中止不静默
   失败。授权后轮询到生效即关提示窗 toast，无需重启；系统若要求
   重启才生效，提示窗明说并给自重启按钮。 */
enum { BS_PERM_SCREEN = 1, BS_PERM_AX = 2 };
void bs_app_toast(const uint8_t *utf8, size_t len);
static NSWindow *g_permission_window = nil;
static NSTextField *g_permission_title = nil;
static NSTextField *g_permission_body = nil;
static int g_permission_kind = 0;
static BOOL g_permission_missing[3] = {NO, NO, NO};
static NSDate *g_permission_last_request[3] = {nil, nil, nil};
static NSTimer *g_permission_timer = nil;

/* 权限窗关即销毁（内存优化），重开 bs_permission_build_window 重建 */
static void bs_permission_destroy_window(void) {
    if (!g_permission_window) return;
    NSWindow *window = g_permission_window;
    g_permission_window = nil;
    g_permission_title = nil;
    g_permission_body = nil;
    [window orderOut:nil];
    window.contentView = nil;
    [window close];
    bs_mem_relief("permission-closed");
}
static NSString *bs_permission_name(int kind) {
    return kind == BS_PERM_AX ? @"accessibility" : @"screen_recording";
}
static BOOL bs_permission_granted(int kind) {
    return kind == BS_PERM_AX ? AXIsProcessTrusted()
                              : CGPreflightScreenCaptureAccess();
}

@interface BSPermissionTarget : NSObject
@end
@implementation BSPermissionTarget
- (void)permissionOpenSettings:(id)sender {
    (void)sender;
    NSString *url = g_permission_kind == BS_PERM_AX
        ? @"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        : @"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture";
    bs_log_ns([NSString stringWithFormat:
        @"permission prompt action=open_settings kind=%@ url=%@",
        bs_permission_name(g_permission_kind), url]);
    bs_permission_destroy_window(); /* 不盖住系统设置 */
    bs_esc_state_changed();
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:url]];
}
- (void)permissionLater:(id)sender {
    (void)sender;
    bs_log_ns([NSString stringWithFormat:
        @"permission prompt action=later kind=%@",
        bs_permission_name(g_permission_kind)]);
    bs_permission_destroy_window();
    bs_esc_state_changed();
}
- (void)permissionRestart:(id)sender {
    (void)sender;
    NSString *bundle = [NSBundle mainBundle].bundlePath;
    bs_log_ns([NSString stringWithFormat:
        @"permission prompt action=restart kind=%@ bundle=%@",
        bs_permission_name(g_permission_kind), bundle ?: @"(null)"]);
    if (![bundle hasSuffix:@".app"]) {
        NSString *msg = BS_L(@"当前不是从 .app 运行，无法自重启",
                             @"Not running from the .app bundle; cannot relaunch");
        bs_app_toast((const uint8_t *)msg.UTF8String,
                     strlen(msg.UTF8String));
        return;
    }
    NSTask *task = [[NSTask alloc] init];
    task.launchPath = @"/bin/sh";
    task.arguments = @[@"-c",
        @"sleep 0.8; /usr/bin/open \"$1\" --args --panel",
        @"bloodsnap-restart", bundle];
    [task launch];
    bs_log_ns(@"permission restart: relaunch scheduled, exiting");
    exit(0);
}
- (void)permissionPoll:(NSTimer *)timer {
    (void)timer;
    BOOL any_missing = NO;
    for (int kind = 1; kind <= 2; kind++) {
        if (!g_permission_missing[kind]) continue;
        if (bs_permission_granted(kind)) {
            g_permission_missing[kind] = NO;
            bs_log_ns([NSString stringWithFormat:
                @"permission result kind=%@ granted=1 restart_required=0",
                bs_permission_name(kind)]);
            if (g_permission_window && g_permission_window.isVisible &&
                g_permission_kind == kind)
                bs_permission_destroy_window();
            NSString *msg = kind == BS_PERM_AX
                ? BS_L(@"辅助功能权限已生效，无需重启",
                       @"Accessibility permission is active; no restart needed")
                : BS_L(@"屏幕录制权限已生效，无需重启",
                       @"Screen Recording permission is active; no restart needed");
            bs_app_toast((const uint8_t *)msg.UTF8String,
                         strlen(msg.UTF8String));
        } else {
            any_missing = YES;
        }
    }
    if (!any_missing && g_permission_timer) {
        [g_permission_timer invalidate];
        g_permission_timer = nil;
    }
}
@end
static BSPermissionTarget *g_permission_target = nil;

static void bs_permission_build_window(void) {
    if (g_permission_window) return;
    if (!g_permission_target)
        g_permission_target = [[BSPermissionTarget alloc] init];
    CGFloat W = 500, H = 262;
    g_permission_window = [[BSAppEscWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, W, H)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
        backing:NSBackingStoreBuffered defer:NO];
    g_permission_window.title = BS_L(@"BloodSnap 权限", @"BloodSnap Permissions");
    g_permission_window.level = NSModalPanelWindowLevel;
    g_permission_window.collectionBehavior =
        NSWindowCollectionBehaviorCanJoinAllSpaces |
        NSWindowCollectionBehaviorFullScreenAuxiliary;
    g_permission_window.releasedWhenClosed = NO;
    g_permission_window.hidesOnDeactivate = NO;
    NSView *content = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];
    g_permission_title = [NSTextField labelWithString:@""];
    g_permission_title.font = [NSFont boldSystemFontOfSize:20];
    g_permission_title.frame = NSMakeRect(24, H - 58, W - 48, 32);
    [content addSubview:g_permission_title];
    g_permission_body = [NSTextField labelWithString:@""];
    g_permission_body.font = [NSFont systemFontOfSize:14];
    g_permission_body.maximumNumberOfLines = 0;
    g_permission_body.lineBreakMode = NSLineBreakByWordWrapping;
    g_permission_body.frame = NSMakeRect(24, 82, W - 48, 112);
    [content addSubview:g_permission_body];
    struct { NSString *title; CGFloat x, w; SEL action; BOOL primary; }
    btns[3] = {
        {BS_L(@"稍后", @"Later"), 24, 104, @selector(permissionLater:), NO},
        {BS_L(@"重启 BloodSnap", @"Restart BloodSnap"), 140, 156,
         @selector(permissionRestart:), NO},
        {BS_L(@"打开系统设置", @"Open System Settings"), 308, 168,
         @selector(permissionOpenSettings:), YES},
    };
    for (int i = 0; i < 3; i++) {
        BSOpaqueButton *b = [BSOpaqueButton
            buttonWithFrame:NSMakeRect(btns[i].x, 24, btns[i].w, 42)
            title:btns[i].title target:g_permission_target
            action:btns[i].action];
        b.font = [NSFont systemFontOfSize:15];
        b.bsPrimary = btns[i].primary;
        [content addSubview:b];
    }
    g_permission_window.contentView = content;
}

static void bs_permission_show_prompt(int kind, NSString *context) {
    bs_permission_build_window();
    if (g_permission_window.isVisible && g_permission_kind == kind) {
        bs_log_ns([NSString stringWithFormat:
            @"permission prompt throttled kind=%@ context=%@ reason=visible",
            bs_permission_name(kind), context]);
        [NSApp activateIgnoringOtherApps:YES];
        [g_permission_window orderFrontRegardless];
        [g_permission_window makeKeyAndOrderFront:nil];
        bs_esc_state_changed();
        return;
    }
    g_permission_kind = kind;
    if (kind == BS_PERM_AX) {
        g_permission_title.stringValue =
            BS_L(@"需要辅助功能权限", @"Accessibility Permission Needed");
        g_permission_body.stringValue = BS_L(
            @"自动滚动需要辅助功能权限来发送滚动事件；手动滚动不需要。\n\n"
            @"点「打开系统设置」，在「隐私与安全性 → 辅助功能」里打开 "
            @"BloodSnap。授权后通常立即生效；如果仍提示没权限，"
            @"点「重启 BloodSnap」。",
            @"Auto-scroll needs Accessibility permission to send scroll "
            @"events; manual scrolling does not.\n\n"
            @"Click Open System Settings and enable BloodSnap under "
            @"Privacy & Security > Accessibility. It usually takes effect "
            @"immediately; if it still reports no permission, click "
            @"Restart BloodSnap.");
    } else {
        g_permission_title.stringValue =
            BS_L(@"需要屏幕录制权限", @"Screen Recording Permission Needed");
        g_permission_body.stringValue = BS_L(
            @"BloodSnap 的框选、全屏、OCR 和滚动截屏都需要屏幕录制权限，"
            @"截图只在本机处理。\n\n"
            @"点「打开系统设置」，在「隐私与安全性 → 屏幕录制」里打开 "
            @"BloodSnap。授权后通常立即生效；如果仍提示没权限，"
            @"点「重启 BloodSnap」。",
            @"Region, fullscreen, OCR and scroll capture all need Screen "
            @"Recording permission. Screenshots are processed only on this "
            @"Mac.\n\n"
            @"Click Open System Settings and enable BloodSnap under "
            @"Privacy & Security > Screen Recording. It usually takes "
            @"effect immediately; if it still reports no permission, "
            @"click Restart BloodSnap.");
    }
    [g_permission_window center];
    [NSApp activateIgnoringOtherApps:YES];
    [g_permission_window orderFrontRegardless];
    [g_permission_window makeKeyAndOrderFront:nil];
    bs_log_ns([NSString stringWithFormat:
        @"permission prompt shown kind=%@ context=%@ windowNumber=%ld visible=%d",
        bs_permission_name(kind), context,
        (long)g_permission_window.windowNumber,
        g_permission_window.isVisible]);
    bs_esc_state_changed();
}

static BOOL bs_permission_ensure(int kind, NSString *context) {
    if (kind != BS_PERM_SCREEN && kind != BS_PERM_AX) return NO;
    BOOL granted = bs_permission_granted(kind);
    bs_log_ns([NSString stringWithFormat:
        @"permission check kind=%@ context=%@ granted=%d",
        bs_permission_name(kind), context, granted]);
    if (granted) {
        g_permission_missing[kind] = NO;
        return YES;
    }
    g_permission_missing[kind] = YES;
    if (!g_permission_target)
        g_permission_target = [[BSPermissionTarget alloc] init];
    if (!g_permission_timer) {
        g_permission_timer = [NSTimer
            scheduledTimerWithTimeInterval:1.0 target:g_permission_target
            selector:@selector(permissionPoll:) userInfo:nil repeats:YES];
    }
    NSDate *last = g_permission_last_request[kind];
    BOOL should_request = !last ||
        [[NSDate date] timeIntervalSinceDate:last] >= 30.0;
    if (should_request) {
        g_permission_last_request[kind] = [NSDate date];
        bs_log_ns([NSString stringWithFormat:
            @"permission request kind=%@ context=%@",
            bs_permission_name(kind), context]);
        BOOL requested = NO;
        if (kind == BS_PERM_AX) {
            NSDictionary *opts = @{
                (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
            requested = AXIsProcessTrustedWithOptions(
                (__bridge CFDictionaryRef)opts);
        } else {
            requested = CGRequestScreenCaptureAccess();
        }
        BOOL now = bs_permission_granted(kind);
        bs_log_ns([NSString stringWithFormat:
            @"permission request result kind=%@ requested=%d granted=%d",
            bs_permission_name(kind), requested, now]);
        if (now) {
            g_permission_missing[kind] = NO;
            return YES;
        }
    } else {
        bs_log_ns([NSString stringWithFormat:
            @"permission request throttled kind=%@ context=%@ "
            @"reason=within_30s", bs_permission_name(kind), context]);
    }
    bs_permission_show_prompt(kind, context);
    return NO;
}
bool bs_app_request_permission(int kind) {
    return bs_permission_ensure(kind, @"blood-action");
}
static BOOL bs_permission_gate_action(int action, const char *source,
                                      int code, int32_t enqueue_a) {
    /* 贴图（剪贴板图片置顶）不抓屏，不查屏幕录制。 */
    if (action != BS_ACTION_PIN_CLIPBOARD &&
        !bs_permission_ensure(BS_PERM_SCREEN,
            [NSString stringWithFormat:@"%s action=%d", source, action]))
        return NO;
    /* URL rect 自动滚动（purpose=1）还要辅助功能；手动跟拍不需要。 */
    BOOL auto_long = action == BS_ACTION_LONG_CAPTURE && code == 8 &&
                     (enqueue_a % 16) == 1;
    if (auto_long &&
        !bs_permission_ensure(BS_PERM_AX,
            [NSString stringWithFormat:@"%s action=%d auto-scroll",
                                       source, action]))
        return NO;
    return YES;
}
static void bs_on_overlay(int overlay_action, BSRect rect, uint32_t disp,
                          double scale, void *ctx) {
    (void)ctx;
    bs_log_ns([NSString stringWithFormat:@"overlay action=%d rect=%.0f,%.0f %.0fx%.0f disp=%u scale=%.1f",
               overlay_action, rect.x, rect.y, rect.w, rect.h, disp, scale]);
    bs_enqueue(2, overlay_action, rect, disp, scale);
}
static void bs_on_capture(const uint8_t *png, size_t len, const char *error, void *ctx) {
    (void)ctx;
    if (error || !png || len == 0) {
        bs_log_ns([NSString stringWithFormat:@"capture error: %s", error ?: "empty"]);
        bs_enqueue(4, 1, (BSRect){0,0,0,0}, 0, 1);
        return;
    }
    g_png_stash = [NSData dataWithBytes:png length:len];
    bs_log_ns([NSString stringWithFormat:@"capture ok png=%zu bytes", len]);
    bs_enqueue(3, 0, (BSRect){0,0,0,0}, 0, 1);
}

/* ================= 菜单栏 ================= */
static void bs_show_panel(void);
static void bs_request_panel(NSString *via);
static BOOL bs_panel_is_visible(void);
static void bs_hide_panel_if_shown(void);
static NSMenu *g_status_menu = nil;
static BOOL g_menu_open = NO; /* 菜单打开时 Esc 归菜单，中央出口不抢 */
static void bs_refresh_menu_titles(void);
static void bs_show_status_menu(void) {
    if (!g_status_menu || !g_status_item) return;
    NSButton *btn = g_status_item.button;
    bs_refresh_menu_titles();
    bs_log_ns(@"status menu shown");
    [g_status_menu popUpMenuPositioningItem:nil
        atLocation:NSMakePoint(0, btn.bounds.size.height + 2)
            inView:btn];
}
@interface BSMenuTarget : NSObject <NSMenuDelegate>
@end
@implementation BSMenuTarget
- (void)menuWillOpen:(NSMenu *)menu { (void)menu; g_menu_open = YES; }
- (void)menuDidClose:(NSMenu *)menu { (void)menu; g_menu_open = NO; }
- (void)menuAction:(NSMenuItem *)sender {
    int tag = (int)sender.tag;
    if (tag == 9) { bs_show_panel(); return; }
    if (tag >= 100 && tag < 200) {
        /* 延迟子菜单：tag=100+kind*20+seconds，点选记住并开始 */
        int kind = (tag - 100) / 20;
        int seconds = (tag - 100) % 20;
        bs_delay_seconds_set(seconds);
        bs_refresh_menu_titles();
        bs_delayed_capture_start(seconds, "menu", kind);
        return;
    }
    if (tag >= 0 && tag < BS_ACTION_COUNT) {
        bs_dispatch_action(tag, "menu", 5);
        return;
    }
    bs_enqueue(5, tag, (BSRect){0,0,0,0}, 0, 1);
}
- (void)panelAction:(NSButton *)sender {
    int tag = (int)sender.tag;
    bs_log_ns([NSString stringWithFormat:@"panel button clicked tag=%d", tag]);
    /* 面板先让开（框选/OCR/滚动截屏要选区、全屏不能拍到面板），
       延迟 150ms 等窗口从合成器消失再走与热键相同的动作入口。
       隐藏即销毁（内存优化），重开重建。 */
    (void)sender;
    bs_hide_panel_if_shown();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        bs_dispatch_action(tag, "panel", 5);
    });
}
- (void)followAction:(NSButton *)sender {
    int tag = (int)sender.tag;
    bs_log_ns([NSString stringWithFormat:@"follow toolbar clicked tag=%d", tag]);
    /* 完成/保存/贴图/标注一步到位（tag 1/4/5/6 直达主循环出口），
       不再有完成后的第二步出口行（2026-12-30 用户令合并）。 */
    if (tag == 3 && !g_follow_auto_running &&
        !bs_permission_ensure(2, @"follow-auto")) {
        return; /* 已请求辅助功能并弹提示窗，手动跟拍继续可用 */
    }
    g_follow_action = tag;
}
- (void)statusClicked:(id)sender {
    (void)sender;
    NSEvent *e = NSApp.currentEvent;
    BOOL right = e.type == NSEventTypeRightMouseUp ||
        (e.modifierFlags & NSEventModifierFlagControl) != 0;
    bs_log_ns([NSString stringWithFormat:
        @"status item clicked right=%d type=%ld", right, (long)e.type]);
    /* 左键/右键/Ctrl 统一弹下拉菜单（2026-12-30 用户令：点菜单栏
       图标别直接弹出窗口）；操作面板从菜单项打开。 */
    bs_show_status_menu();
}
- (void)panelSettings:(id)sender {
    (void)sender;
    bs_hide_panel_if_shown();
    bs_app_show_settings();
}
- (void)panelQuit:(id)sender {
    (void)sender;
    bs_log_ns(@"quit from panel");
    bs_enqueue(5, 6, (BSRect){0,0,0,0}, 0, 1);
}
- (void)panelClosePins:(NSButton *)sender {
    bs_log_ns(@"panel button clicked tag=7 close pins");
    [sender.window orderOut:nil];
    bs_enqueue(5, 7, (BSRect){0,0,0,0}, 0, 1);
}
- (void)panelPermission:(NSButton *)sender {
    int kind = (int)sender.tag; /* 1 屏幕录制 2 辅助功能 */
    BOOL granted = bs_permission_granted(kind);
    bs_log_ns([NSString stringWithFormat:
        @"panel permission clicked kind=%@ granted=%d",
        bs_permission_name(kind), granted]);
    if (granted) return;
    /* 走主动请求全流程（同步排查结论）：只跳设置页不够——旧 adhoc
       时代 TCC 条目的 csreq 与现固定签名 designated requirement
       不匹配时，用户在设置里拨旧条目开关 app 仍不认。必须先
       AXIsProcessTrustedWithOptions(prompt) 让系统按现身份登记/
       刷新条目，再由提示窗直达设置页拨开关。 */
    bs_permission_ensure(kind, @"panel");
}
- (void)openPanelNotification:(NSNotification *)note {
    (void)note;
    bs_request_panel(@"distributed-notification");
}
@end
/* ---- 开窗多路冗余 ----
   根因（2026-12-29 实测）：app 已运行时 `open --args --panel` 不启动
   第二实例，LaunchServices 只激活已有实例、参数被吞，分布式通知
   转发代码根本没机会跑。修复三路：
   ①URL scheme bloodsnap://panel（首选，open 直达已运行实例）；
   ②open -n --args --panel 第二实例发分布式通知转发后退出；
   ③applicationShouldHandleReopen（再次 open app）开窗。
   本 app 无 [NSApp run]、手动泵事件，故 delegate + finishLaunching
   必须显式装，Apple Event 才有处落。 */
static BOOL g_pending_panel = NO;
static BOOL g_pending_settings = NO;
@class BSMenuTarget;
static BSMenuTarget *g_menu_target = nil;
static void bs_request_panel(NSString *via) {
    bs_log_ns([NSString stringWithFormat:@"panel requested via %@", via]);
    if (!g_menu_target) { g_pending_panel = YES; return; }
    bs_show_panel();
}
static void bs_hide_panel_if_shown(void);

/* ================= URL 动作触发 =================
   bloodsnap://panel                     操作面板（不受安全门限制）
   bloodsnap://settings                  设置窗（不受安全门限制）
   bloodsnap://action/capture|fullscreen|pin|ocr|long|cancel|esc
       esc = 模拟一次 Esc 按下走中央出口（诊断/验收，同受安全门）
       安全门：config.json url_actions_enabled=true 才生效（每次重读）。
       capture/ocr/long 可带 ?rect=x,y,w,h：全局屏幕点坐标，原点为
       主显示器左上角、y 向下（CGDisplayBounds 全局坐标）；内部按矩形
       中心所在显示器换算为显示器内点坐标并钳制，像素 = 点 × 该屏
       backingScaleFactor（Retina 2x 时 PNG 边长为点数 2 倍）。
       capture 可带 &out=copy|save|pin|annotate（默认 copy）。
       capture 可带 ?delay=3（1-30 秒）：延迟截图倒计时后走框选
       入口，截菜单下拉/系统提示用；倒计时中再触发同 URL = 取消。
       action/system[?delay=3][&rect=x,y,w,h]：系统 screencapture
       全屏（或 rect）-> 标注窗；delay 缺省 0 立即执行。
       long 带 rect 默认自动滚动，&mode=manual 进手动跟拍。
       无 rect 时与热键一致（出框选浮层等选区；fullscreen/pin 直达）。 */
static void bs_url_cancel(void) {
    BOOL did = NO;
    if (g_delay_timer) {
        bs_delayed_capture_cancel("url-cancel", YES);
        did = YES;
    }
    if (bs_overlay_is_open()) {
        bs_overlay_close();
        bs_enqueue(2, BS_OVERLAY_CANCEL, (BSRect){0,0,0,0}, 0, 1);
        bs_log_ns(@"url cancel: overlay closed");
        did = YES;
    }
    if (g_long_running) {
        g_cancel_flag = 1;
        bs_log_ns(@"url cancel: long capture cancel flag set");
        did = YES;
    }
    bs_hide_panel_if_shown();
    if (!did) bs_log_ns(@"url cancel: nothing to cancel (no-op)");
}
static void bs_handle_url(NSURL *u) {
    if (![u.scheme isEqualToString:@"bloodsnap"]) {
        bs_log_ns([NSString stringWithFormat:
            @"url ignored scheme=%@", u.scheme ?: @"(null)"]);
        return;
    }
    /* host 与 path 拼成段数组：bloodsnap://action/capture -> [action,capture] */
    NSMutableArray<NSString *> *segs = [NSMutableArray array];
    if (u.host.length) [segs addObject:u.host.lowercaseString];
    for (NSString *p in u.pathComponents)
        if (![p isEqualToString:@"/"] && p.length)
            [segs addObject:p.lowercaseString];
    NSString *head = segs.count ? segs[0] : @"";
    if ([head isEqualToString:@"panel"]) {
        bs_request_panel(@"url-scheme");
        return;
    }
    if ([head isEqualToString:@"menu"]) {
        /* bloodsnap://menu — 弹菜单栏下拉菜单（诊断/验收，与点击
           图标同路；只弹菜单不抓屏，不受 URL 动作安全门限制）。 */
        bs_log_ns(@"status menu requested via url-scheme");
        bs_show_status_menu();
        return;
    }
    if ([head isEqualToString:@"permission"] && segs.count >= 2) {
        /* bloodsnap://permission/accessibility|screen — 主动请求
           权限（prompt 按现签名身份登记 TCC 条目 + 提示窗直达
           设置页）。与 panel/settings 同级不受 URL 动作安全门
           限制：只弹系统授权框，不抓屏。 */
        int kind = [segs[1] isEqualToString:@"accessibility"]
            ? BS_PERM_AX : BS_PERM_SCREEN;
        bs_log_ns([NSString stringWithFormat:
            @"permission requested via url kind=%@",
            bs_permission_name(kind)]);
        bs_permission_ensure(kind, @"url");
        return;
    }
    if ([head isEqualToString:@"settings"]) {
        bs_log_ns(@"settings requested via url-scheme");
        if (!g_menu_target) { g_pending_settings = YES; return; }
        bs_app_show_settings();
        bs_log_ns(@"settings window shown via url");
        return;
    }
    if (![head isEqualToString:@"action"] || segs.count < 2) {
        bs_log_ns([NSString stringWithFormat:
            @"url rejected unknown route %@", u.absoluteString]);
        return;
    }
    NSString *name = segs[1];
    static NSDictionary<NSString *, NSNumber *> *action_map = nil;
    if (!action_map) action_map = @{
        @"capture": @0, @"fullscreen": @1, @"pin": @2,
        @"ocr": @3, @"long": @4,
    };
    BOOL is_cancel = [name isEqualToString:@"cancel"];
    BOOL is_esc = [name isEqualToString:@"esc"];
    BOOL is_system = [name isEqualToString:@"system"];
    NSNumber *action_num = action_map[name];
    if (!is_cancel && !is_esc && !is_system && !action_num) {
        bs_log_ns([NSString stringWithFormat:
            @"url action rejected unknown action=%@ url=%@",
            name, u.absoluteString]);
        return;
    }
    /* 安全门：每次 dispatch 时重读配置，改完不用重启 */
    if (!bs_url_actions_enabled()) {
        bs_log_ns([NSString stringWithFormat:
            @"url action rejected gate=off action=%@ "
            @"(config url_actions_enabled!=true)", name]);
        return;
    }
    if (is_cancel) {
        bs_log_ns(@"dispatch action=cancel source=url");
        bs_url_cancel();
        return;
    }
    if (is_esc) {
        bs_log_ns(@"dispatch action=esc source=url-sim");
        bs_esc_simulate_press();
        return;
    }
    int action = action_num ? action_num.intValue : -1;
    NSURLComponents *comp = [NSURLComponents componentsWithURL:u
                                       resolvingAgainstBaseURL:NO];
    NSMutableDictionary<NSString *, NSString *> *q =
        [NSMutableDictionary dictionary];
    for (NSURLQueryItem *item in comp.queryItems)
        if (item.name && item.value) q[item.name.lowercaseString] = item.value;
    NSString *rect_str = q[@"rect"];
    if (is_system) {
        int delay = q[@"delay"] ? q[@"delay"].intValue : 0;
        if (delay < 0 || delay > 30 ||
            (q[@"delay"] && ![q[@"delay"] isEqualToString:
                [NSString stringWithFormat:@"%d", delay]])) {
            bs_log_ns([NSString stringWithFormat:
                @"url action rejected bad delay=%@ action=system",
                q[@"delay"] ?: @"(none)"]);
            return;
        }
        g_system_rect = rect_str; /* nil=鼠标屏全屏 */
        if (delay > 0) bs_delayed_capture_start(delay, "url", 1);
        else bs_system_capture_fire();
        return;
    }
    if (q[@"delay"]) {
        int delay = q[@"delay"].intValue;
        if (action != BS_ACTION_CAPTURE_REGION || rect_str ||
            delay < 1 || delay > 30 ||
            ![q[@"delay"] isEqualToString:
                [NSString stringWithFormat:@"%d", delay]]) {
            bs_log_ns([NSString stringWithFormat:
                @"url action rejected bad delay=%@ action=%@ rect=%@",
                q[@"delay"], name, rect_str ?: @"(none)"]);
            return;
        }
        bs_delayed_capture_start(delay, "url", 0);
        return;
    }
    if (!rect_str) {
        if (q[@"out"])
            bs_log_ns(@"url note: out without rect ignored "
                      @"(overlay toolbar decides)");
        bs_dispatch_action(action, "url", 5);
        return;
    }
    if (action == BS_ACTION_CAPTURE_FULLSCREEN ||
        action == BS_ACTION_PIN_CLIPBOARD) {
        bs_log_ns([NSString stringWithFormat:
            @"url action rejected rect not supported action=%@", name]);
        return;
    }
    NSArray<NSString *> *parts = [rect_str componentsSeparatedByString:@","];
    double v[4] = {0, 0, 0, 0};
    BOOL rect_ok = parts.count == 4;
    if (rect_ok) {
        for (int i = 0; i < 4; i++) {
            NSScanner *sc = [NSScanner scannerWithString:parts[i]];
            if (![sc scanDouble:&v[i]] || !sc.isAtEnd ||
                !isfinite(v[i])) { rect_ok = NO; break; }
        }
    }
    if (!rect_ok || v[2] <= 0 || v[3] <= 0) {
        bs_log_ns([NSString stringWithFormat:
            @"url action rejected bad rect=%@ action=%@", rect_str, name]);
        return;
    }
    /* mode：仅滚动截屏 rect 路径，默认 auto（无人值守实测），
       mode=manual 进手动跟拍。编码进 purpose：1=自动 2=手动。 */
    NSString *mode = q[@"mode"] ? q[@"mode"].lowercaseString : nil;
    if (mode && ![mode isEqualToString:@"manual"] &&
        ![mode isEqualToString:@"auto"]) {
        bs_log_ns([NSString stringWithFormat:
            @"url action rejected bad mode=%@ action=%@", mode, name]);
        return;
    }
    if (mode && action != BS_ACTION_LONG_CAPTURE) {
        bs_log_ns([NSString stringWithFormat:
            @"url action rejected mode only for long action=%@", name]);
        return;
    }
    /* purpose: 1复制 2保存 3贴图 4标注 5OCR */
    int purpose = (action == BS_ACTION_OCR) ? 5 : 1;
    if (action == BS_ACTION_LONG_CAPTURE &&
        [mode isEqualToString:@"manual"])
        purpose = 2;
    NSString *out = q[@"out"] ? q[@"out"].lowercaseString : nil;
    if (out) {
        NSDictionary<NSString *, NSNumber *> *outs = @{
            @"copy": @1, @"save": @2, @"pin": @3, @"annotate": @4};
        if (action != BS_ACTION_CAPTURE_REGION || !outs[out]) {
            bs_log_ns([NSString stringWithFormat:
                @"url action rejected bad out=%@ action=%@", out, name]);
            return;
        }
        purpose = outs[out].intValue;
    }
    /* 全局点坐标 -> 显示器内点坐标：按矩形中心选屏，钳制进屏内 */
    double cx = v[0] + v[2] / 2, cy = v[1] + v[3] / 2;
    NSScreen *screen = nil;
    uint32_t disp = 0;
    CGRect disp_bounds = CGRectZero;
    for (NSScreen *s in [NSScreen screens]) {
        uint32_t did = [s.deviceDescription[@"NSScreenNumber"]
                           unsignedIntValue];
        CGRect b = CGDisplayBounds((CGDirectDisplayID)did);
        if (CGRectContainsPoint(b, CGPointMake(cx, cy))) {
            screen = s; disp = did; disp_bounds = b; break;
        }
    }
    if (!screen) {
        bs_log_ns([NSString stringWithFormat:
            @"url action rejected rect center %.0f,%.0f not on any display",
            cx, cy]);
        return;
    }
    BSRect local = {v[0] - disp_bounds.origin.x,
                    v[1] - disp_bounds.origin.y, v[2], v[3]};
    BSRect bounds = {0, 0, disp_bounds.size.width, disp_bounds.size.height};
    BSRect clamped = bs_rect_clamp(local, bounds, 1);
    double scale = screen.backingScaleFactor;
    bs_dispatch_action_ex(action, "url", 8, action * 16 + purpose,
        clamped, disp, scale,
        [NSString stringWithFormat:
            @" rect_global=%.0f,%.0f,%.0f,%.0f rect_local=%.0f,%.0f,%.0f,%.0f"
            @" disp=%u scale=%.1f out=%@ mode=%@",
            v[0], v[1], v[2], v[3],
            clamped.x, clamped.y, clamped.w, clamped.h,
            disp, scale, out ?: (action == BS_ACTION_OCR ? @"ocr-copy"
                                                          : @"copy"),
            mode ?: @"auto"]);
}
@interface BSAppDelegate : NSObject <NSApplicationDelegate>
@end
@implementation BSAppDelegate
- (void)applicationDidFinishLaunching:(NSNotification *)note {
    (void)note;
    bs_log_ns(@"app didFinishLaunching");
}
- (void)application:(NSApplication *)app openURLs:(NSArray<NSURL *> *)urls {
    (void)app;
    for (NSURL *u in urls) {
        bs_log_ns([NSString stringWithFormat:@"openURL %@", u.absoluteString]);
        bs_handle_url(u);
    }
}
- (BOOL)applicationShouldHandleReopen:(NSApplication *)app
                    hasVisibleWindows:(BOOL)flag {
    (void)app;
    bs_log_ns([NSString stringWithFormat:
        @"reopen hasVisibleWindows=%d", flag]);
    bs_request_panel(@"reopen");
    return NO;
}
- (void)handleGetURL:(NSAppleEventDescriptor *)event
      withReplyEvent:(NSAppleEventDescriptor *)reply {
    (void)reply;
    NSString *url = [[event paramDescriptorForKeyword:keyDirectObject]
                     stringValue];
    bs_log_ns([NSString stringWithFormat:@"appleEvent GetURL %@", url]);
    NSURL *u = url ? [NSURL URLWithString:url] : nil;
    if (u) bs_handle_url(u);
}
@end
static BSAppDelegate *g_app_delegate = nil;
static NSMutableArray<NSMenuItem *> *g_action_items = nil;
static NSMenuItem *g_delay_parent = nil;   /* 延迟截图父项（标题带当前秒数） */
static NSMenuItem *g_system_parent = nil;  /* 系统截图父项 */
static NSMutableArray<NSMenuItem *> *g_delay_items = nil; /* 两子菜单共 6 项 */

static void bs_refresh_menu_titles(void) {
    for (int i = 0; i < BS_ACTION_COUNT && i < (int)g_action_items.count; i++) {
        char disp[64];
        bs_chord_format_display(g_table.chords[i], disp, sizeof disp);
        NSString *name =
            [NSString stringWithUTF8String:bs_action_name(i)];
        g_action_items[i].title = [NSString stringWithFormat:@"%@  %@",
            name, [NSString stringWithUTF8String:disp]];
    }
    int delay = bs_delay_seconds();
    if (g_delay_parent)
        g_delay_parent.title = [NSString stringWithFormat:
            BS_L(@"延迟截图（%d 秒）", @"Delayed Capture (%ds)"), delay];
    if (g_system_parent)
        g_system_parent.title = [NSString stringWithFormat:
            BS_L(@"系统截图（延迟 %d 秒）", @"System Capture (%ds)"),
            delay];
    for (NSMenuItem *item in g_delay_items)
        item.state = ((item.tag - 100) % 20 == delay)
            ? NSControlStateValueOn : NSControlStateValueOff;
}
static void bs_panel_refresh_titles(void);
static void bs_on_hotkey_change(const BSHotkeyTable *table, void *ctx) {
    (void)table; (void)ctx;
    bs_refresh_menu_titles();
    bs_panel_refresh_titles();
    bs_log_ns(@"hotkeys changed, menu refreshed");
}

static void bs_build_menu(void) {
    g_menu_target = [[BSMenuTarget alloc] init];
    g_status_item = [[NSStatusBar systemStatusBar]
        statusItemWithLength:NSSquareStatusItemLength];
    /* 菜单栏模板图（icon B）：Resources/MenuBarTemplate{,@2x,@3x}.png
       手动 addRepresentation 并把每档 size 钉 18pt，Retina 按 backing
       scale 选档；template=YES 深浅菜单栏自动反色。失败回退 SF Symbol，
       再失败回退文字 BS。 */
    NSImage *icon = nil;
    {
        NSString *res = [NSBundle mainBundle].resourcePath;
        NSArray<NSString *> *names = @[@"MenuBarTemplate.png",
                                       @"MenuBarTemplate@2x.png",
                                       @"MenuBarTemplate@3x.png"];
        NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(18, 18)];
        NSMutableString *repInfo = [NSMutableString string];
        for (NSString *name in names) {
            NSString *path = [res stringByAppendingPathComponent:name];
            NSData *data = [NSData dataWithContentsOfFile:path];
            if (!data) continue;
            NSBitmapImageRep *rep =
                [[NSBitmapImageRep alloc] initWithData:data];
            if (!rep) continue;
            rep.size = NSMakeSize(18, 18);
            [img addRepresentation:rep];
            [repInfo appendFormat:@" %@=%ldx%ldpx", name,
             (long)rep.pixelsWide, (long)rep.pixelsHigh];
        }
        if (img.representations.count > 0) {
            icon = img;
            bs_log_ns([NSString stringWithFormat:
                @"menubar icon template reps=%lu%@",
                (unsigned long)img.representations.count, repInfo]);
        } else {
            bs_log_ns(@"menubar icon template missing, fallback SF Symbol");
        }
    }
    if (!icon)
        icon = [NSImage imageWithSystemSymbolName:@"camera.viewfinder"
                         accessibilityDescription:@"BloodSnap"];
    if (icon) { icon.template = YES; g_status_icon = icon; g_status_item.button.image = icon; }
    else g_status_item.button.title = @"BS";
    g_status_item.button.toolTip =
        BS_L(@"BloodSnap 小截图工具", @"BloodSnap screenshot tool");

    /* 左键/右键/Ctrl 统一出下拉菜单（五动作+打开操作面板+设置+退出，与面板
       同源同一 dispatch）；故不挂 statusItem.menu，改 button action
       按事件类型分流（statusClicked:）。 */
    NSMenu *menu = [[NSMenu alloc] init];
    menu.delegate = g_menu_target;
    g_action_items = [NSMutableArray array];
    for (int i = 0; i < BS_ACTION_COUNT; i++) {
        NSMenuItem *item = [[NSMenuItem alloc]
            initWithTitle:@"" action:@selector(menuAction:)
            keyEquivalent:@""];
        item.target = g_menu_target;
        item.tag = i;
        [menu addItem:item];
        [g_action_items addObject:item];
    }
    /* 延迟截图/系统截图：子菜单选 3/5/10 秒（共用 delay_seconds，
       记住上次选择，当前项打勾；点选即开始倒计时） */
    g_delay_items = [NSMutableArray array];
    for (int kind = 0; kind < 2; kind++) {
        NSMenuItem *parent = [[NSMenuItem alloc]
            initWithTitle:@"" action:nil keyEquivalent:@""];
        NSMenu *sub = [[NSMenu alloc] init];
        int opts[3] = {3, 5, 10};
        for (int i = 0; i < 3; i++) {
            NSMenuItem *item = [[NSMenuItem alloc]
                initWithTitle:[NSString stringWithFormat:
                    BS_L(@"%d 秒", @"%ds"), opts[i]]
                       action:@selector(menuAction:)
                keyEquivalent:@""];
            item.target = g_menu_target;
            item.tag = 100 + kind * 20 + opts[i];
            [sub addItem:item];
            [g_delay_items addObject:item];
        }
        parent.submenu = sub;
        [menu addItem:parent];
        if (kind == 0) g_delay_parent = parent;
        else g_system_parent = parent;
    }
    [menu addItem:[NSMenuItem separatorItem]];
    struct { NSString *title; int tag; } extra[] = {
        {BS_L(@"打开操作面板", @"Open Panel"), 9},
        {BS_L(@"设置…", @"Settings…"), 5},
        {BS_L(@"退出 BloodSnap", @"Quit BloodSnap"), 6},
    };
    for (int i = 0; i < 3; i++) {
        NSMenuItem *item = [[NSMenuItem alloc]
            initWithTitle:extra[i].title action:@selector(menuAction:)
            keyEquivalent:@""];
        item.target = g_menu_target;
        item.tag = extra[i].tag;
        [menu addItem:item];
    }
    g_status_menu = menu;
    g_status_item.button.target = g_menu_target;
    g_status_item.button.action = @selector(statusClicked:);
    [g_status_item.button
        sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];
    bs_refresh_menu_titles();
}

/* ================= 操作面板（紧凑窗，2026-12-30 重做） =================
   菜单栏点击出下拉菜单、面板从菜单项打开（五动作同源）；
   bloodsnap://panel 照常。顶部图标+名称+版本+设置/退出，五动作
   两列网格（图标+名称+当前热键小字，读 config 实时键位）+关闭
   贴图，底部授权状态行（缺项点击直达系统设置隐私页）。点击走
   bs_dispatch_action，与热键/菜单同一入口。 */
static NSWindow *g_panel = nil;
static NSMutableArray<NSButton *> *g_panel_buttons = nil;
static NSMutableArray<NSButton *> *g_panel_auth = nil;
static NSTimer *g_panel_auth_timer = nil;
static int g_panel_last_tcc = -1; /* -1 未采样 */
/* 网格顺序：框选/全屏/滚动/OCR/贴图/关闭贴图(tag 7) */
static const int kPanelGrid[6] = {0, 1, 4, 3, 2, 7};
static NSString *bs_panel_button_name(int tag) {
    switch (tag) {
        case 0: return BS_L(@"框选截图", @"Region");
        case 1: return BS_L(@"全屏截图", @"Fullscreen");
        case 2: return BS_L(@"贴图", @"Pin");
        case 3: return BS_L(@"OCR 取字", @"OCR");
        case 4: return BS_L(@"滚动截屏", @"Scroll Capture");
        case 7: return BS_L(@"关闭贴图", @"Close Pins");
        default: return @"?";
    }
}
static NSString *bs_panel_button_icon(int tag) {
    switch (tag) {
        case 0: return @"viewfinder";
        case 1: return @"arrow.up.left.and.arrow.down.right";
        case 2: return @"pin";
        case 3: return @"text.viewfinder";
        case 4: return @"scroll";
        case 7: return @"pin.slash";
        default: return @"camera";
    }
}
/* 面板授权状态行刷新（与设置窗/权限窗同口径 bs_app_permission_status
   = CGPreflightScreenCaptureAccess + AXIsProcessTrusted 原始值）。
   面板打开期间 1s 轮询（bs_show_panel 启动、隐藏自停）：用户去系统
   设置拨开关回来即变绿，不用重启 app。状态变化记一行日志。 */
static int bs_panel_refresh_auth(void) {
    int tcc = bs_app_permission_status();
    if (g_panel_last_tcc >= 0 && tcc != g_panel_last_tcc) {
        bs_log_ns([NSString stringWithFormat:
            @"permission state changed screen=%d->%d ax=%d->%d via=panel",
            (g_panel_last_tcc & 1) != 0, (tcc & 1) != 0,
            (g_panel_last_tcc & 2) != 0, (tcc & 2) != 0]);
    }
    g_panel_last_tcc = tcc;
    if (!g_panel_auth) return tcc;
    struct { NSString *name; BOOL granted; } rows[2] = {
        {BS_L(@"屏幕录制", @"Screen Recording"), (tcc & 1) != 0},
        {BS_L(@"辅助功能", @"Accessibility"), (tcc & 2) != 0},
    };
    for (int i = 0; i < 2 && i < (int)g_panel_auth.count; i++) {
        NSString *state = rows[i].granted
            ? BS_L(@"已授权", @"Granted")
            : BS_L(@"未授权", @"Not granted");
        NSString *full = [NSString stringWithFormat:@"● %@ %@",
                          rows[i].name, state];
        NSMutableAttributedString *t =
            [[NSMutableAttributedString alloc] initWithString:full];
        [t addAttribute:NSFontAttributeName
                  value:[NSFont systemFontOfSize:12]
                  range:NSMakeRange(0, full.length)];
        [t addAttribute:NSForegroundColorAttributeName
                  value:rows[i].granted
                      ? [NSColor colorWithSRGBRed:0.1 green:0.65
                                             blue:0.25 alpha:1]
                      : [NSColor colorWithSRGBRed:0.85 green:0.15
                                             blue:0.1 alpha:1]
                  range:NSMakeRange(0, 1)];
        NSMutableParagraphStyle *ps =
            [[NSMutableParagraphStyle alloc] init];
        ps.alignment = NSTextAlignmentCenter;
        [t addAttribute:NSParagraphStyleAttributeName value:ps
                  range:NSMakeRange(0, t.length)];
        g_panel_auth[i].attributedTitle = t;
        g_panel_auth[i].toolTip = rows[i].granted
            ? BS_L(@"已授权", @"Granted")
            : BS_L(@"点击打开系统设置隐私页",
                   @"Click to open the privacy settings page");
    }
    return tcc;
}
static void bs_panel_refresh_titles(void) {
    if (!g_panel_buttons) return;
    for (int i = 0; i < 6 && i < (int)g_panel_buttons.count; i++) {
        int tag = kPanelGrid[i];
        NSString *main = bs_panel_button_name(tag);
        NSString *sub;
        if (tag >= 0 && tag < BS_ACTION_COUNT) {
            char disp[64];
            bs_chord_format_display(g_table.chords[tag], disp, sizeof disp);
            sub = [NSString stringWithUTF8String:disp];
        } else {
            sub = BS_L(@"全部", @"All");
        }
        NSMutableAttributedString *t = [[NSMutableAttributedString alloc]
            initWithString:[NSString stringWithFormat:@"%@\n%@", main, sub]];
        [t addAttribute:NSFontAttributeName
                  value:[NSFont boldSystemFontOfSize:15]
                  range:NSMakeRange(0, main.length)];
        [t addAttribute:NSFontAttributeName
                  value:[NSFont systemFontOfSize:11]
                  range:NSMakeRange(main.length + 1, sub.length)];
        [t addAttribute:NSForegroundColorAttributeName
                  value:[NSColor secondaryLabelColor]
                  range:NSMakeRange(main.length + 1, sub.length)];
        NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
        ps.alignment = NSTextAlignmentCenter;
        ps.lineSpacing = 2;
        [t addAttribute:NSParagraphStyleAttributeName value:ps
                  range:NSMakeRange(0, t.length)];
        g_panel_buttons[i].attributedTitle = t;
    }
    bs_panel_refresh_auth();
}
static void bs_build_panel(void) {
    CGFloat W = 344, pad = 16, headerH = 44, cellH = 72, gap = 10;
    CGFloat cellW = (W - 2 * pad - gap) / 2;
    CGFloat gridH = 3 * cellH + 2 * gap;
    CGFloat footerH = 34;
    CGFloat H = pad + headerH + 12 + gridH + 12 + footerH + 14;
    g_panel = [[BSAppEscWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, W, H)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
        backing:NSBackingStoreBuffered defer:NO];
    g_panel.title = BS_L(@"BloodSnap 操作面板", @"BloodSnap Panel");
    g_panel.level = NSFloatingWindowLevel;
    g_panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                 NSWindowCollectionBehaviorFullScreenAuxiliary;
    g_panel.releasedWhenClosed = NO;
    g_panel.hidesOnDeactivate = NO;
    NSView *content = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, W, H)];
    CGFloat headerY = H - pad - headerH;
    NSImageView *iconView = [[NSImageView alloc]
        initWithFrame:NSMakeRect(pad, headerY + 4, 36, 36)];
    iconView.image = [NSApp applicationIconImage];
    iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
    [content addSubview:iconView];
    NSTextField *name = [NSTextField labelWithString:@"BloodSnap"];
    name.font = [NSFont boldSystemFontOfSize:17];
    name.frame = NSMakeRect(pad + 46, headerY + 20, 150, 22);
    [content addSubview:name];
    NSTextField *ver = [NSTextField labelWithString:@"0.3.13"];
    ver.font = [NSFont systemFontOfSize:12];
    ver.textColor = [NSColor secondaryLabelColor];
    ver.frame = NSMakeRect(pad + 46, headerY + 2, 150, 16);
    [content addSubview:ver];
    struct { NSString *icon; SEL action; NSString *tip; } headBtns[2] = {
        {@"gearshape", @selector(panelSettings:),
         BS_L(@"设置", @"Settings")},
        {@"power", @selector(panelQuit:), BS_L(@"退出", @"Quit")},
    };
    for (int i = 0; i < 2; i++) {
        BSOpaqueButton *b = [[BSOpaqueButton alloc] initWithFrame:
            NSMakeRect(W - pad - (2 - i) * 42 + 6, headerY + 4, 36, 36)];
        b.title = @"";
        b.image = [NSImage imageWithSystemSymbolName:headBtns[i].icon
                            accessibilityDescription:headBtns[i].tip];
        b.toolTip = headBtns[i].tip;
        b.target = g_menu_target;
        b.action = headBtns[i].action;
        [content addSubview:b];
    }
    g_panel_buttons = [NSMutableArray array];
    CGFloat gridTop = headerY - 12;
    for (int i = 0; i < 6; i++) {
        int col = i % 2, row = i / 2;
        CGFloat x = pad + col * (cellW + gap);
        CGFloat y = gridTop - (row + 1) * cellH - row * gap;
        BSOpaqueButton *b = [[BSOpaqueButton alloc]
            initWithFrame:NSMakeRect(x, y, cellW, cellH)];
        b.tag = kPanelGrid[i];
        b.image = [NSImage
            imageWithSystemSymbolName:bs_panel_button_icon(kPanelGrid[i])
            accessibilityDescription:bs_panel_button_name(kPanelGrid[i])];
        b.target = g_menu_target;
        b.action = kPanelGrid[i] == 7 ? @selector(panelClosePins:)
                                      : @selector(panelAction:);
        [content addSubview:b];
        [g_panel_buttons addObject:b];
    }
    g_panel_auth = [NSMutableArray array];
    for (int i = 0; i < 2; i++) {
        BSOpaqueButton *b = [[BSOpaqueButton alloc] initWithFrame:
            NSMakeRect(pad + i * (cellW + gap), 14, cellW, footerH)];
        b.tag = i + 1; /* 1 屏幕录制 2 辅助功能 */
        b.target = g_menu_target;
        b.action = @selector(panelPermission:);
        [content addSubview:b];
        [g_panel_auth addObject:b];
    }
    g_panel.contentView = content;
    bs_panel_refresh_titles();
}
/* 面板关即销毁（内存优化）：旧版面板常驻，关后图层/backing 仍占
   footprint（实测面板开 +18MB 关后不回落）；重开 bs_build_panel。 */
static void bs_destroy_panel(void) {
    if (g_panel_auth_timer) {
        [g_panel_auth_timer invalidate];
        g_panel_auth_timer = nil;
    }
    if (!g_panel) return;
    NSWindow *panel = g_panel;
    g_panel = nil;
    g_panel_buttons = nil;
    g_panel_auth = nil;
    g_panel_last_tcc = -1;
    [panel orderOut:nil];
    panel.contentView = nil;
    [panel close];
    bs_mem_relief("panel-closed");
}
static void bs_show_panel(void) {
    if (!g_panel) bs_build_panel();
    bs_panel_refresh_titles();
    [g_panel center];
    [NSApp activateIgnoringOtherApps:YES];
    [g_panel orderFrontRegardless];
    [g_panel makeKeyAndOrderFront:nil];
    int tcc = bs_panel_refresh_auth();
    bs_log_ns([NSString stringWithFormat:
        @"panel shown windowNumber=%ld visible=%d key=%d frame=%.0f,%.0f %.0fx%.0f "
        @"auth screen=%d ax=%d (CGPreflightScreenCaptureAccess=%d "
        @"AXIsProcessTrusted=%d)",
        (long)g_panel.windowNumber, g_panel.isVisible, g_panel.isKeyWindow,
        g_panel.frame.origin.x, g_panel.frame.origin.y,
        g_panel.frame.size.width, g_panel.frame.size.height,
        (tcc & 1) != 0, (tcc & 2) != 0,
        CGPreflightScreenCaptureAccess(), AXIsProcessTrusted()]);
    /* 授权状态 2s 轮询（CPU 优化）：仅面板可见期间，关面板即停表。 */
    if (!g_panel_auth_timer) {
        g_panel_auth_timer = [NSTimer
            scheduledTimerWithTimeInterval:2.0 repeats:YES
            block:^(NSTimer *timer) {
                if (!g_panel || !g_panel.isVisible) {
                    [timer invalidate];
                    g_panel_auth_timer = nil;
                    return;
                }
                bs_panel_refresh_auth();
            }];
        g_panel_auth_timer.tolerance = 0.5;
    }
    bs_esc_state_changed();
}
void bs_app_show_panel(void) { bs_show_panel(); }
static void bs_hide_panel_if_shown(void) {
    if (g_panel && g_panel.isVisible) {
        bs_destroy_panel();
        bs_log_ns(@"panel hidden (destroyed)");
        bs_esc_state_changed();
    }
}
static BOOL bs_panel_is_visible(void) {
    return g_panel && g_panel.isVisible;
}

int bs_app_init(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        bs_log_ns([NSString stringWithFormat:
            @"BloodSnap 0.3.13 lang=%@", bs_lang_is_zh() ? @"zh" : @"en"]);
        bs_log_ns([NSString stringWithFormat:@"launch args=%@ pid=%d",
            [[NSProcessInfo processInfo].arguments
                componentsJoinedByString:@" "],
            [NSProcessInfo processInfo].processIdentifier]);
        /* 单实例：已有 BloodSnap 在跑则本进程退出（避免热键被占/双菜单栏项） */
        NSString *bid = [NSBundle mainBundle].bundleIdentifier;
        if (bid) {
            NSArray *running = [NSRunningApplication
                runningApplicationsWithBundleIdentifier:bid];
            for (NSRunningApplication *app in running) {
                if (app.processIdentifier !=
                        [NSProcessInfo processInfo].processIdentifier) {
                    if ([[NSProcessInfo processInfo].arguments
                            containsObject:@"--panel"]) {
                        [[NSDistributedNotificationCenter defaultCenter]
                            postNotificationName:
                                @"com.waityan.bloodsnap.openPanel"
                            object:nil userInfo:nil
                            deliverImmediately:YES];
                        bs_log_ns(@"forwarded --panel via distributed "
                                  @"notification, exiting second instance");
                        /* 给 distnoted 留投递时间，防 exit 抢跑丢通知 */
                        [NSThread sleepForTimeInterval:0.35];
                    } else {
                        bs_log_ns(@"another BloodSnap instance running, exiting");
                    }
                    exit(0);
                }
            }
        }
        bs_hotkeys_defaults(&g_table);
        char cfg[1024];
        bs_default_config_path(cfg, sizeof cfg);
        int load_rc = bs_hotkeys_load_config(cfg, &g_table);
        bs_log_ns([NSString stringWithFormat:
            @"init config=%s load_rc=%d", cfg, load_rc]);
        bs_build_menu();
        g_app_delegate = [[BSAppDelegate alloc] init];
        NSApp.delegate = g_app_delegate;
        [[NSAppleEventManager sharedAppleEventManager]
            setEventHandler:g_app_delegate
                andSelector:@selector(handleGetURL:withReplyEvent:)
              forEventClass:kInternetEventClass andEventID:kAEGetURL];
        [NSApp finishLaunching];
        bs_log_ns(@"delegate installed, finishLaunching done");
        [[NSDistributedNotificationCenter defaultCenter]
            addObserver:g_menu_target
            selector:@selector(openPanelNotification:)
            name:@"com.waityan.bloodsnap.openPanel" object:nil];
        int tcc = bs_app_permission_status();
        bs_log_ns([NSString stringWithFormat:
            @"tcc_screen=%d tcc_ax=%d", tcc & 1, (tcc >> 1) & 1]);
        int ok = bs_hotkeys_register_all(&g_table, bs_on_hotkey, NULL,
                                         g_hotkey_status);
        for (int i = 0; i < BS_ACTION_COUNT; i++) {
            char disp[64];
            bs_chord_format_display(g_table.chords[i], disp, sizeof disp);
            bs_log_ns([NSString stringWithFormat:@"hotkey %@ %@ status=%d",
                [NSString stringWithUTF8String:bs_action_name(i)],
                [NSString stringWithUTF8String:disp], g_hotkey_status[i]]);
        }
        bs_log_ns([NSString stringWithFormat:@"init done registered=%d/5", ok]);
        if (g_pending_panel) {
            g_pending_panel = NO;
            bs_log_ns(@"showing pending panel from early URL/reopen");
            bs_show_panel();
        }
        if (g_pending_settings) {
            g_pending_settings = NO;
            bs_log_ns(@"showing pending settings from early URL");
            bs_app_show_settings();
        }
        bs_log_ns([NSString stringWithFormat:
            @"url_actions_enabled=%d", bs_url_actions_enabled()]);
        bs_esc_state_changed();
        if ([[NSProcessInfo processInfo].arguments
                containsObject:@"--selftest"]) {
            bs_log_ns(@"permission startup check suppressed reason=selftest");
        } else {
            bs_permission_ensure(1, @"startup");
            /* OCR 保温心跳（同步 OCRSnap）：防 Vision 编译缓存被系统
               回收后识别卡 30-60s。 */
            extern void bsocr_keepwarm_start(void);
            bsocr_keepwarm_start();
        }
        return ok;
    }
}
int bs_app_hotkey_status(int action) {
    if (action < 0 || action >= BS_ACTION_COUNT) return -1;
    return g_hotkey_status[action];
}
int bs_app_config_path(char *buf, size_t buf_len) {
    return bs_default_config_path(buf, buf_len);
}
bool bs_app_show_overlay(int32_t mode) {
    bs_log_ns([NSString stringWithFormat:@"overlay show mode=%d", mode]);
    bool ok = bs_overlay_show(bs_on_overlay, NULL, mode);
    if (!ok)
        bs_log_ns(@"dispatch rejected action=overlay "
                  @"reason=overlay_not_visible_after_show");
    return ok;
}
void bs_app_capture_rect(uint32_t display_id, double x, double y, double w,
                         double h, double scale) {
    bs_capture_rect_png(display_id, (BSRect){x, y, w, h}, scale,
                        bs_on_capture, NULL);
}
void bs_app_capture_fullscreen(void) {
    bs_capture_fullscreen_png(bs_on_capture, NULL);
}
uint64_t bs_app_png_len(void) { return g_png_stash ? g_png_stash.length : 0; }
uint64_t bs_app_take_png(uint8_t *buf, uint64_t cap) {
    if (!g_png_stash || cap < g_png_stash.length) return 0;
    memcpy(buf, g_png_stash.bytes, g_png_stash.length);
    uint64_t n = g_png_stash.length;
    g_png_stash = nil;
    bs_mem_relief("png-taken");
    return n;
}
void bs_app_show_settings(void) {
    bs_show_hotkey_settings(&g_table, bs_on_hotkey, NULL,
                            bs_on_hotkey_change, NULL);
}
void bs_app_display_origin(uint32_t display_id, double *x, double *y) {
    CGRect b = CGDisplayBounds((CGDirectDisplayID)display_id);
    *x = b.origin.x; *y = b.origin.y;
}
bool bs_app_escape_down(void) {
    return CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState,
                                 (CGKeyCode)53); /* kVK_Escape */
}
int64_t bs_app_now_ms(void);
void bs_app_sleep_ms(int32_t ms) {
    /* 分片睡眠并泵事件：长截图自动滚动 settle 550/700ms 期间
       Esc 轮询/跟拍按钮/URL cancel 不断档（旧 usleep 整段睡死，
       Esc 最迟 1.25s 才生效）。泵事件只入队/置标志，不重入
       Blood 主循环，安全。 */
    if (ms <= 0) return;
    int64_t deadline = bs_app_now_ms() + ms;
    for (;;) {
        bs_app_pump_events(); /* 内含 bs_esc_poll */
        int64_t remain = deadline - bs_app_now_ms();
        if (remain <= 0) break;
        usleep((useconds_t)(remain > 8 ? 8 : remain) * 1000);
    }
}
int64_t bs_app_now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* ================= 滚动截屏手动跟拍 UI =================
   用户定交互（2026-12-30）：先选区域 -> 点滚动截屏 -> 用户自己滚动
   -> 记录滚动的图 -> 拼图。边框画在 rect 外不进抓帧；工具条贴选区
   下方（放不下贴上方）；两窗 nonactivating floating，目标 app 保持
   前台、不 warp 不抢鼠标。按钮全部 BSOpaqueButton 实色（用户令）。 */
@interface BSFollowPanel : NSPanel
@end
@implementation BSFollowPanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

/* 边框视图：bounds = 选区外扩 12pt；描边在选区外 2pt 处（2pt 青绿），
   四角 L 形角标在选区外 5pt 处。全部落在选区之外，抓帧不含边框。 */
@interface BSFollowBorderView : NSView
@end
@implementation BSFollowBorderView
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSColor *teal = [NSColor colorWithSRGBRed:0 green:0.72 blue:0.62 alpha:1];
    NSRect sel = NSInsetRect(self.bounds, 12, 12); /* 选区本体（不画） */
    [teal setStroke];
    NSBezierPath *box = [NSBezierPath bezierPathWithRect:
        NSInsetRect(sel, -2, -2)];
    box.lineWidth = 2;
    [box stroke];
    /* 四角标：L 形，臂长 20pt，线宽 4，位于选区外 5pt 的角上 */
    CGFloat arm = 20;
    NSRect c = NSInsetRect(sel, -5, -5);
    NSPoint corners[4] = {
        NSMakePoint(NSMinX(c), NSMinY(c)), NSMakePoint(NSMaxX(c), NSMinY(c)),
        NSMakePoint(NSMinX(c), NSMaxY(c)), NSMakePoint(NSMaxX(c), NSMaxY(c))};
    CGFloat sx[4] = {1, -1, 1, -1}, sy[4] = {1, 1, -1, -1};
    for (int i = 0; i < 4; i++) {
        NSBezierPath *p = [NSBezierPath bezierPath];
        p.lineWidth = 4;
        p.lineCapStyle = NSLineCapStyleSquare;
        [p moveToPoint:NSMakePoint(corners[i].x + sx[i] * arm, corners[i].y)];
        [p lineToPoint:corners[i]];
        [p lineToPoint:NSMakePoint(corners[i].x, corners[i].y + sy[i] * arm)];
        [p stroke];
    }
}
@end

/* 工具条底：实色填充（alpha=1，深浅两套）+ 1pt 实色边框 + 圆角。 */
@interface BSFollowBarView : NSView
@end
@implementation BSFollowBarView
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    BOOL dark = [self.effectiveAppearance.name
        containsString:@"Dark"];
    NSColor *bg = dark
        ? [NSColor colorWithSRGBRed:38/255.0 green:38/255.0 blue:42/255.0 alpha:1]
        : [NSColor colorWithSRGBRed:245/255.0 green:245/255.0 blue:247/255.0 alpha:1];
    NSColor *border = dark
        ? [NSColor colorWithSRGBRed:90/255.0 green:90/255.0 blue:96/255.0 alpha:1]
        : [NSColor colorWithSRGBRed:190/255.0 green:190/255.0 blue:196/255.0 alpha:1];
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:
        NSInsetRect(self.bounds, 0.5, 0.5) xRadius:10 yRadius:10];
    [bg setFill];
    [p fill];
    [border setStroke];
    p.lineWidth = 1;
    [p stroke];
}
@end

static CGFloat bs_follow_bar_w(void) { return bs_lang_is_zh() ? 648 : 692; }
#define BS_FOLLOW_BAR_H 66
static NSPanel *g_follow_border = nil;
static NSPanel *g_follow_bar = nil;
static NSTextField *g_follow_height_label = nil;
static NSTextField *g_follow_hint_label = nil;
static BSOpaqueButton *g_follow_auto_btn = nil;
static NSMutableArray<NSButton *> *g_follow_row = nil;
static NSRect g_follow_rect_ak = {{0, 0}, {0, 0}}; /* AppKit 坐标选区 */
static BOOL g_avoid_active = NO; /* toast 避让 rect 是否生效 */
static BOOL g_follow_active = NO;
static id g_follow_dbl_monitor = nil; /* 跟拍双击完成监听 */

static BSOpaqueButton *bs_follow_button(NSString *title, CGFloat x,
                                        CGFloat w, int tag, BOOL primary,
                                        NSView *parent) {
    BSOpaqueButton *b = [BSOpaqueButton
        buttonWithFrame:NSMakeRect(x, 32, w, 28) title:title
                 target:g_menu_target action:@selector(followAction:)];
    b.tag = tag;
    b.font = [NSFont systemFontOfSize:13];
    b.bsPrimary = primary;
    [parent addSubview:b];
    return b;
}

/* 建工具条内容视图。live=YES 时登记全局 label/按钮组供 update/切行；
   证据渲染传 NO，靠 tag 找 label 填示例值。 */
static NSView *bs_build_follow_bar(BOOL live) {
    CGFloat barW = bs_follow_bar_w();
    NSView *bar = [[BSFollowBarView alloc]
        initWithFrame:NSMakeRect(0, 0, barW, BS_FOLLOW_BAR_H)];
    NSMutableArray<NSButton *> *followRow = [NSMutableArray array];
    /* 单行合并工具条：[自动滚动][标注][贴图][保存][已拼 Npx][取消]
       [完成复制]，完成复制（主按钮）最右一步到位。
       tag: 1完成复制 2取消 3自动 4保存 5贴图 6标注。英文文案更宽，
       按钮宽与条宽按语言取（bs_follow_bar_w）。 */
    BOOL zh = bs_lang_is_zh();
    CGFloat x = 10;
    BSOpaqueButton *autoBtn = bs_follow_button(
        BS_L(@"自动滚动", @"Auto Scroll"), x, zh ? 84 : 104, 3, NO, bar);
    [followRow addObject:autoBtn];
    x += (zh ? 84 : 104) + 6;
    struct { NSString *title; CGFloat w; int tag; } mid[3] = {
        {BS_L(@"标注", @"Annotate"), zh ? 56 : 84, 6},
        {BS_L(@"贴图", @"Pin"), zh ? 56 : 52, 5},
        {BS_L(@"保存", @"Save"), zh ? 56 : 60, 4},
    };
    for (int i = 0; i < 3; i++) {
        [followRow addObject:bs_follow_button(mid[i].title, x, mid[i].w,
                                              mid[i].tag, NO, bar)];
        x += mid[i].w + 6;
    }
    NSTextField *height = [NSTextField
        labelWithString:BS_L(@"已拼 —px", @"Stitched —px")];
    height.font = [NSFont monospacedDigitSystemFontOfSize:14
                                                  weight:NSFontWeightSemibold];
    height.alignment = NSTextAlignmentCenter;
    height.frame = NSMakeRect(x, 36, 150, 22);
    height.tag = 101;
    [bar addSubview:height];
    x += 156;
    [followRow addObject:bs_follow_button(BS_L(@"取消", @"Cancel"), x,
                                          zh ? 64 : 72, 2, NO, bar)];
    x += (zh ? 64 : 72) + 6;
    [followRow addObject:bs_follow_button(
        BS_L(@"完成复制", @"Done: Copy"), x, zh ? 126 : 112, 1, YES, bar)];
    /* 提示行（引导灰字 / 警告红字） */
    NSTextField *hint = [NSTextField labelWithString:BS_L(
        @"在选区内滚动，双击选区/回车/点完成复制一步到位，或保存/贴图/标注，Esc=取消",
        @"Scroll in the region; double-click it, Enter, or Done: Copy — or Save/Pin/Annotate. Esc cancels")];
    hint.font = [NSFont systemFontOfSize:12];
    hint.textColor = [NSColor secondaryLabelColor];
    hint.alignment = NSTextAlignmentCenter;
    hint.frame = NSMakeRect(10, 7, barW - 20, 18);
    hint.tag = 102;
    [bar addSubview:hint];
    if (live) {
        g_follow_height_label = height;
        g_follow_hint_label = hint;
        g_follow_auto_btn = autoBtn;
        g_follow_row = followRow;
    }
    return bar;
}

void bs_app_follow_show(double x, double y, double w, double h) {
    /* 全局左上原点 -> AppKit 左下原点 */
    CGFloat mainH = NSMaxY([NSScreen screens].firstObject.frame);
    NSRect rectAK = NSMakeRect(x, mainH - (y + h), w, h);
    g_follow_rect_ak = rectAK;
    if (!g_follow_border) {
        g_follow_border = [[BSFollowPanel alloc]
            initWithContentRect:NSZeroRect
            styleMask:NSWindowStyleMaskBorderless |
                      NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        g_follow_border.title =
            BS_L(@"BloodSnap 跟拍边框", @"BloodSnap Follow Frame");
        g_follow_border.level = NSFloatingWindowLevel;
        g_follow_border.collectionBehavior =
            NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorFullScreenAuxiliary;
        g_follow_border.backgroundColor = [NSColor clearColor];
        g_follow_border.opaque = NO;
        g_follow_border.hasShadow = NO;
        g_follow_border.ignoresMouseEvents = YES;
        g_follow_border.releasedWhenClosed = NO;
        g_follow_border.hidesOnDeactivate = NO;
        g_follow_border.contentView = [[BSFollowBorderView alloc]
            initWithFrame:NSZeroRect];
    }
    if (!g_follow_bar) {
        g_follow_bar = [[BSFollowPanel alloc]
            initWithContentRect:NSMakeRect(0, 0, bs_follow_bar_w(),
                                           BS_FOLLOW_BAR_H)
            styleMask:NSWindowStyleMaskBorderless |
                      NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        g_follow_bar.title =
            BS_L(@"BloodSnap 跟拍工具条", @"BloodSnap Follow Toolbar");
        g_follow_bar.level = NSFloatingWindowLevel;
        g_follow_bar.collectionBehavior =
            NSWindowCollectionBehaviorCanJoinAllSpaces |
            NSWindowCollectionBehaviorFullScreenAuxiliary;
        g_follow_bar.backgroundColor = [NSColor clearColor];
        g_follow_bar.opaque = NO;
        g_follow_bar.hasShadow = YES;
        g_follow_bar.releasedWhenClosed = NO;
        g_follow_bar.hidesOnDeactivate = NO;
        g_follow_bar.contentView = bs_build_follow_bar(YES);
    }
    /* 边框窗 = 选区外扩 12pt，描边/角标全在选区外 */
    NSRect borderFrame = NSInsetRect(rectAK, -12, -12);
    [g_follow_border setFrame:borderFrame display:YES];
    g_follow_border.contentView.frame =
        NSMakeRect(0, 0, borderFrame.size.width, borderFrame.size.height);
    [g_follow_border.contentView setNeedsDisplay:YES];
    /* 工具条贴选区下方，放不下贴上方；x 以选区中心对齐后钳进可见区 */
    NSScreen *screen = [NSScreen mainScreen];
    for (NSScreen *s in [NSScreen screens])
        if (NSPointInRect(NSMakePoint(NSMidX(rectAK), NSMidY(rectAK)),
                          s.frame)) { screen = s; break; }
    NSRect vis = screen.visibleFrame;
    CGFloat barY = NSMinY(rectAK) - BS_FOLLOW_BAR_H - 8;
    const char *placement = "below";
    if (barY < NSMinY(vis) + 4) {
        barY = NSMaxY(rectAK) + 8;
        placement = "above";
    }
    if (barY + BS_FOLLOW_BAR_H > NSMaxY(vis) - 4) {
        barY = NSMaxY(vis) - BS_FOLLOW_BAR_H - 4;
        placement = "clamped-overlap";
    }
    CGFloat barX = NSMidX(rectAK) - bs_follow_bar_w() / 2;
    barX = MAX(NSMinX(vis) + 4,
               MIN(barX, NSMaxX(vis) - bs_follow_bar_w() - 4));
    [g_follow_bar setFrame:NSMakeRect(barX, barY, bs_follow_bar_w(),
                                      BS_FOLLOW_BAR_H) display:YES];
    bs_app_follow_set_auto(false);
    if (g_follow_height_label)
        g_follow_height_label.stringValue =
            BS_L(@"已拼 —px", @"Stitched —px");
    g_follow_action = 0;
    g_follow_active = YES;
    g_avoid_active = YES;
    /* 临时窗登记：抓帧 filter 只排除它们（边框本在选区外，工具条
       钳位重叠选区时也不进帧）；普通窗不登记、保留进图。 */
    bs_transient_mark(g_follow_border, @"follow-border");
    bs_transient_mark(g_follow_bar, @"follow-toolbar");
    [g_follow_border orderFrontRegardless];
    [g_follow_bar orderFrontRegardless];
    /* 跟拍态双击选区内 = 完成复制。边框窗不吃鼠标、点击直达目标
       app，只能全局监听左键双击（鼠标事件全局监听不需辅助功能
       授权；双击同时作用于目标 app 不可避免，与同类工具一致）。
       工具条区域双击不算（钳位重叠选区时防误触按钮区）。 */
    if (!g_follow_dbl_monitor) {
        g_follow_dbl_monitor = [NSEvent
            addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown
            handler:^(NSEvent *e) {
                if (!g_follow_active || e.clickCount < 2) return;
                NSPoint loc = [NSEvent mouseLocation];
                if (!NSPointInRect(loc, g_follow_rect_ak)) return;
                if (g_follow_bar && g_follow_bar.isVisible &&
                    NSPointInRect(loc, g_follow_bar.frame)) return;
                bs_log_ns([NSString stringWithFormat:
                    @"follow double_click finish action=copy "
                    @"loc=%.0f,%.0f", loc.x, loc.y]);
                g_follow_action = 1; /* 完成复制 */
            }];
    }
    bs_log_ns([NSString stringWithFormat:
        @"follow ui shown rect_ak=%.0f,%.0f %.0fx%.0f bar=%.0f,%.0f "
        @"placement=%s frontmost=%@",
        rectAK.origin.x, rectAK.origin.y, rectAK.size.width,
        rectAK.size.height, barX, barY, placement,
        NSWorkspace.sharedWorkspace.frontmostApplication.localizedName
            ?: @"?"]);
    bs_esc_state_changed();
}

void bs_app_avoid_rect(double x, double y, double w, double h) {
    CGFloat mainH = NSMaxY([NSScreen screens].firstObject.frame);
    g_follow_rect_ak = NSMakeRect(x, mainH - (y + h), w, h);
    g_avoid_active = YES;
}

void bs_app_follow_hide(void) {
    g_follow_auto_running = NO;
    if (g_follow_dbl_monitor) {
        [NSEvent removeMonitor:g_follow_dbl_monitor];
        g_follow_dbl_monitor = nil;
    }
    /* 跟拍窗关即销毁（内存优化），下次跟拍重建 */
    for (NSPanel *win in @[g_follow_border ?: (id)[NSNull null],
                           g_follow_bar ?: (id)[NSNull null]]) {
        if ((id)win == [NSNull null]) continue;
        [win orderOut:nil];
        bs_transient_unmark(win);
        win.contentView = nil;
        [win close];
    }
    g_follow_border = nil;
    g_follow_bar = nil;
    g_follow_height_label = nil;
    g_follow_hint_label = nil;
    g_follow_auto_btn = nil;
    g_follow_row = nil;
    g_follow_active = NO;
    g_avoid_active = NO;
    g_follow_action = 0;
    bs_log_ns(@"follow ui hidden");
    bs_esc_state_changed();
}

void bs_app_follow_update(int32_t height_px) {
    if (g_follow_height_label)
        g_follow_height_label.stringValue =
            [NSString stringWithFormat:
            BS_L(@"已拼 %dpx", @"Stitched %dpx"), height_px];
}

void bs_app_follow_hint(const uint8_t *utf8, size_t len, bool is_warn) {
    NSString *text = [[NSString alloc] initWithBytes:utf8 length:len
                                            encoding:NSUTF8StringEncoding];
    if (!text || !g_follow_hint_label) return;
    g_follow_hint_label.stringValue = text;
    g_follow_hint_label.textColor = is_warn
        ? [NSColor colorWithSRGBRed:0.85 green:0.15 blue:0.1 alpha:1]
        : [NSColor secondaryLabelColor];
    g_follow_hint_label.font = [NSFont systemFontOfSize:12
        weight:is_warn ? NSFontWeightSemibold : NSFontWeightRegular];
    bs_log_ns([NSString stringWithFormat:@"follow hint warn=%d %@",
               is_warn, text]);
}

void bs_app_follow_set_auto(bool running) {
    g_follow_auto_running = running;
    if (g_follow_auto_btn) {
        g_follow_auto_btn.title = running
            ? BS_L(@"停止自动", @"Stop Auto")
            : BS_L(@"自动滚动", @"Auto Scroll");
        [g_follow_auto_btn setNeedsDisplay:YES];
    }
}

int bs_app_follow_poll(void) {
    int a = g_follow_action;
    g_follow_action = 0;
    return a;
}

bool bs_app_key_down(int32_t keycode) {
    return CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState,
                                 (CGKeyCode)keycode);
}

/* ================= debug 帧转储 ================= */
bool bs_app_debug_dump_enabled(void) {
    const char *env = getenv("BLOODSNAP_DEBUG_DUMP_FRAMES");
    if (env && env[0]) {
        return strcmp(env, "1") == 0 || strcmp(env, "true") == 0 ||
               strcmp(env, "yes") == 0;
    }
    char cfg[1024];
    if (bs_default_config_path(cfg, sizeof cfg) <= 0) return false;
    NSData *data = [NSData dataWithContentsOfFile:
        [NSString stringWithUTF8String:cfg]];
    if (!data) return false;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0
                                               error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return false;
    id v = obj[@"debug_dump_frames"];
    return [v isKindOfClass:[NSNumber class]] && [v boolValue];
}

void bs_app_dump_frame(const uint8_t *px, uint64_t px_len, int32_t w,
                       int32_t h, int32_t seq, const uint8_t *note,
                       size_t note_len) {
    @autoreleasepool {
        NSString *dir = [[NSHomeDirectory()
            stringByAppendingPathComponent:@"Library/Logs"]
            stringByAppendingPathComponent:@"BloodSnap-frames"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
            withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *name = [NSString stringWithFormat:@"frame-%04d.png", seq];
        uint64_t cap = (uint64_t)w * h * 4 + 65536;
        uint8_t *buf = malloc(cap);
        uint64_t n = bs_app_png_from_rgba(px, px_len, w, h, buf, cap);
        BOOL ok = NO;
        if (n > 0)
            ok = [[NSData dataWithBytes:buf length:n]
                writeToFile:[dir stringByAppendingPathComponent:name]
                 atomically:YES];
        free(buf);
        NSString *noteStr = [[NSString alloc] initWithBytes:note
            length:note_len encoding:NSUTF8StringEncoding] ?: @"";
        NSDateFormatter *f = [[NSDateFormatter alloc] init];
        f.dateFormat = @"yyyy-MM-dd HH:mm:ss";
        NSString *line = [NSString stringWithFormat:@"%@ seq=%d file=%@ "
            @"%dx%d ok=%d %@\n", [f stringFromDate:[NSDate date]], seq,
            name, w, h, ok, noteStr];
        NSString *logPath = [dir stringByAppendingPathComponent:
            @"matched.log"];
        bs_append_line_to_file(logPath, line); /* 同日志防崩路径 */
        if (seq == 0)
            bs_log_ns([NSString stringWithFormat:
                @"debug frame dump on dir=%@", dir]);
    }
}

/* ================= toast ================= */
static NSPanel *g_toast = nil;
void bs_app_toast(const uint8_t *utf8, size_t len) {
    NSString *text = [[NSString alloc] initWithBytes:utf8 length:len
                                            encoding:NSUTF8StringEncoding];
    if (!text) return;
    bs_log_ns([NSString stringWithFormat:@"toast: %@", text]);
    if (g_toast) {
        [g_toast orderOut:nil];
        bs_transient_unmark(g_toast);
        g_toast.contentView = nil;
        [g_toast close];
        g_toast = nil;
    }
    NSTextField *label = [NSTextField labelWithString:text];
    label.font = [NSFont systemFontOfSize:13];
    label.textColor = [NSColor whiteColor];
    label.maximumNumberOfLines = 3;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    NSSize sz = [label sizeThatFits:NSMakeSize(520, 90)];
    CGFloat w = MIN(MAX(sz.width + 32, 180), 560);
    CGFloat h = MIN(sz.height + 24, 120);
    label.frame = NSMakeRect(16, 12, w - 32, h - 24);
    NSRect screen = [NSScreen mainScreen].visibleFrame;
    NSRect frame = NSMakeRect(NSMidX(screen) - w / 2,
                              NSMinY(screen) + 90, w, h);
    /* 跟拍中 toast 不得盖住选区（会进抓帧污染对齐）：盖住则挪到顶部，
       顶部也盖住则只记日志不显示（工具条提示行 carries 同文案）。 */
    if (g_avoid_active && NSIntersectsRect(frame, g_follow_rect_ak)) {
        frame.origin.y = NSMaxY(screen) - h - 24;
        if (NSIntersectsRect(frame, g_follow_rect_ak)) {
            bs_log_ns(@"toast suppressed during follow (would cover rect)");
            return;
        }
    }
    g_toast = [[NSPanel alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
        backing:NSBackingStoreBuffered defer:NO];
    g_toast.title = BS_L(@"BloodSnap 提示", @"BloodSnap");
    g_toast.level = NSFloatingWindowLevel;
    g_toast.opaque = NO;
    g_toast.backgroundColor = [NSColor clearColor];
    g_toast.hasShadow = YES;
    g_toast.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                 NSWindowCollectionBehaviorFullScreenAuxiliary;
    NSView *content = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, w, h)];
    content.wantsLayer = YES;
    content.layer.backgroundColor =
        [NSColor colorWithWhite:0.08 alpha:1.0].CGColor; /* 实色，不半透明 */
    content.layer.cornerRadius = 10;
    [content addSubview:label];
    g_toast.contentView = content;
    bs_transient_mark(g_toast, @"toast"); /* 临时窗：抓屏排除 */
    [g_toast orderFrontRegardless];
    NSPanel *panel = g_toast;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (g_toast == panel) {
            [panel orderOut:nil];
            bs_transient_unmark(panel);
            panel.contentView = nil;
            [panel close];
            g_toast = nil;
            bs_mem_relief("toast-closed");
        }
    });
}


/* 识别中菜单栏图标变沙漏（同步 OCRSnap hourglass 状态），完恢复。 */
void bs_app_set_ocr_busy(bool busy) {
    if (!g_status_item || !g_status_item.button) return;
    if (busy) {
        NSImage *img = [NSImage imageWithSystemSymbolName:@"hourglass"
            accessibilityDescription:@"OCR"];
        if (img) { img.template = YES; g_status_item.button.image = img; }
    } else if (g_status_icon) {
        g_status_item.button.image = g_status_icon;
    }
}
/* OCR 结果 toast（同步 OCRSnap 格式）：已复制 · 耗时 · 字数｜预览
   （预览压平换行截 22 字），不把全文糊在 toast 上。 */
void bs_app_ocr_toast(const uint8_t *utf8, size_t len, int64_t ms) {
    NSString *text = [[NSString alloc] initWithBytes:utf8 length:len
        encoding:NSUTF8StringEncoding];
    if (!text) return;
    NSString *flat = [text stringByReplacingOccurrencesOfString:@"\n"
                                                     withString:@" "];
    NSString *preview = flat.length > 22
        ? [[flat substringToIndex:22] stringByAppendingString:@"…"]
        : flat;
    NSString *msg = [NSString stringWithFormat:
        BS_L(@"已复制 · %.2fs · %lu 字｜%@",
             @"Copied · %.2fs · %lu chars | %@"),
        ms / 1000.0, (unsigned long)text.length, preview];
    bs_app_toast((const uint8_t *)msg.UTF8String, strlen(msg.UTF8String));
}

/* ================= RGBA -> PNG ================= */
uint64_t bs_app_png_from_rgba(const uint8_t *px, uint64_t px_len, int32_t w,
                              int32_t h, uint8_t *buf, uint64_t cap) {
    if (w <= 0 || h <= 0 || px_len < (uint64_t)w * h * 4) return 0;
    @autoreleasepool {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
            initWithBitmapDataPlanes:NULL pixelsWide:w pixelsHigh:h
            bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
            colorSpaceName:NSDeviceRGBColorSpace
            bitmapFormat:NSBitmapFormatAlphaNonpremultiplied
            bytesPerRow:w * 4 bitsPerPixel:32];
        if (!rep) return 0;
        memcpy(rep.bitmapData, px, (size_t)w * h * 4);
        NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG
                                        properties:@{}];
        if (!png || png.length > cap) return 0;
        memcpy(buf, png.bytes, png.length);
        return png.length;
    }
}

extern int bsocr_redact_scan(const uint8_t *imageBytes, size_t imageLen,
                             uint8_t *out, size_t outCap, size_t *outLen);

/* ================= 标注窗 =================
 * 工具栏：8 工具 + 10 色板 + 5 线宽 + 撤销/重做 + 完成复制/保存/贴图/取消。
 * 画布：底图 RGBA + AnnDoc，预览与导出同走 ann_render + 中文 shim。
 * 拖拽中向量预览（不重渲染全图），松手提交后全图重渲染。
 */
@interface BSAnnotateController : NSObject <NSWindowDelegate, NSTextFieldDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSImage *currentImage;
@property (nonatomic, weak) NSView *canvasView;
@property (nonatomic, strong) NSMutableArray<NSButton *> *toolButtons;
@property (nonatomic, strong) NSMutableArray<NSButton *> *colorButtons;
@property (nonatomic, strong) NSButton *undoBtn;
@property (nonatomic, strong) NSButton *redoBtn;
@property (nonatomic, strong) NSButton *redactBtn;
@property (nonatomic, strong) NSTextField *textField;
- (instancetype)initWithPNG:(NSData *)png scale:(double)scale;
- (void)show;
- (NSImage *)renderedImage;
- (NSData *)finalPNG;
- (void)finishWithExit:(int)exitMode;
- (NSPoint)imagePointForViewPoint:(NSPoint)p view:(NSView *)view;
- (void)canvasMouseDown:(NSPoint)imgPt view:(NSView *)view
             clickCount:(NSInteger)clickCount;
- (BOOL)canvasKeyDown:(NSEvent *)e;
- (void)evidenceSetupTextEdit;
- (void)evidenceSetupRectEllipse;
- (void)evidenceUndoRectEllipse;
- (void)evidenceNewTextViaClick;
- (void)evidenceCommitTextEdit;
- (NSString *)evidenceAutoRedact;
- (void)canvasMouseDragged:(NSPoint)imgPt shift:(BOOL)shift;
- (void)canvasMouseUp:(NSPoint)imgPt shift:(BOOL)shift;
- (void)drawPreviewInView:(NSView *)view;
- (void)doUndo:(id)sender;
- (void)doRedo:(id)sender;
@end

@interface BSCanvasView : NSView
@property (nonatomic, weak) BSAnnotateController *owner;
@end

static BSAnnotateController *g_annotate = nil;

@implementation BSAnnotateController {
    AnnDoc *_doc;
    AnnImage _base;      /* RGBA px owned */
    double _scale;
    int _tool;
    AnnColor _color;
    float _widthPt;
    BOOL _dragging;
    BOOL _shiftDown; /* 拖拽中 Shift: 椭圆锁正圆 */
    BOOL _filled; /* 矩形/椭圆填充模式(默认描边) */
    NSMutableArray<NSButton *> *_fillButtons;
    NSPoint _dragStartImg, _dragCurImg;
    int _selectedText;      /* 选中文字件下标, -1 无 */
    int _selectedMosaic;    /* 选中马赛克件下标(单击选中/Delete 删), -1 无 */
    int _mosaicCandidate;   /* mouseDown 命中的马赛克件, 无拖拽松手才选中 */
    BOOL _redacting;        /* 自动脱敏扫描进行中, 防重复点击 */
    int _editingIndex;      /* 编辑中文字件下标, -1 新建/无 */
    int _moveIndex;         /* 拖动中文字件下标, -1 无 */
    NSPoint _moveOffset;    /* 抓取点相对文字左上偏移(图 px) */
    BOOL _moveChanged;
    float _snapX, _snapY, _snapFont;
    AnnColor _snapColor;
    NSString *_snapText;
    BOOL _editStyleTouched;
    NSMutableArray<NSValue *> *_stroke; /* image px points */
    BOOL _finished;
}
- (instancetype)initWithPNG:(NSData *)png scale:(double)scale {
    self = [super init];
    if (!self) return nil;
    _scale = scale > 0 ? scale : 1;
    _tool = ANN_RECT;
    _selectedText = -1; _editingIndex = -1; _moveIndex = -1;
    _selectedMosaic = -1; _mosaicCandidate = -1;
    /* 标注默认（设置窗标注组）：颜色/线宽/描边填充，打开时初始化 */
    {
        int ci = 0, wi = 1; bool filled = false;
        bs_annotate_defaults(&ci, &wi, &filled);
        _color = ANN_PALETTE[ci];
        _widthPt = ANN_WIDTHS[wi];
        _filled = filled;
        bs_log_ns([NSString stringWithFormat:
            @"annotate defaults color_index=%d width_index=%d filled=%d",
            ci, wi, filled]);
    }
    _doc = ann_doc_new();
    /* decode PNG -> RGBA */
    NSBitmapImageRep *rep = [NSBitmapImageRep imageRepWithData:png];
    if (!rep) return nil;
    int w = (int)rep.pixelsWide, h = (int)rep.pixelsHigh;
    _base.w = w; _base.h = h;
    _base.px = malloc((size_t)w * h * 4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef cg = CGBitmapContextCreate(_base.px, w, h, 8, w * 4, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    CGImageRef img = rep.CGImage;
    if (!cg || !img) return nil;
    CGContextDrawImage(cg, CGRectMake(0, 0, w, h), img);
    CGContextRelease(cg);
    for (size_t i = 3; i < (size_t)w * h * 4; i += 4) _base.px[i] = 255;

    /* window sizing: image points fit into 1100x760 */
    double iw = w / _scale, ih = h / _scale;
    double fit = MIN(1.0, MIN(1100 / iw, 700 / ih));
    CGFloat cw = MAX(iw * fit, bs_lang_is_zh() ? 880 : 1060), ch = ih * fit; /* 工具条描边/填充+英文文案留位 */
    CGFloat toolbarH = 96; /* 上行图标+文字 h42（2026-12-31 加图标） */
    NSRect frame = NSMakeRect(0, 0, cw, ch + toolbarH);
    _window = [[BSAppEscWindow alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                  NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    _window.title = BS_L(@"BloodSnap 标注", @"BloodSnap Annotate");
    _window.releasedWhenClosed = NO;
    _window.delegate = self;
    NSView *content = _window.contentView;

    BSCanvasView *canvas = [[BSCanvasView alloc]
        initWithFrame:NSMakeRect(0, 0, cw, ch)];
    canvas.owner = self;
    canvas.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [content addSubview:canvas];
    _canvasView = canvas;

    NSView *bar = [[NSView alloc]
        initWithFrame:NSMakeRect(0, ch, cw, toolbarH)];
    bar.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:bar];
    [self buildToolbar:bar width:cw];
    [self refreshImage];
    return self;
}
- (NSButton *)barButton:(NSString *)title x:(CGFloat)x y:(CGFloat)y
                      w:(CGFloat)w action:(SEL)sel tag:(NSInteger)tag
                   parent:(NSView *)parent {
    return [self barButton:title icon:nil x:x y:y w:w h:26
                    action:sel tag:tag parent:parent];
}
/* 图标版（2026-12-31 用户「标注的，加图标」）：SF Symbols 单色模板图，
   BSOpaqueButton 按文字色染色（选中蓝底白图标、深浅色自动适配），
   实色底规矩不变。h>=40 图标上+文字下，h26 图标左+文字右。
   tooltip=标题，图标认错时悬停可核。 */
- (NSButton *)barButton:(NSString *)title icon:(NSString *)icon
                      x:(CGFloat)x y:(CGFloat)y w:(CGFloat)w h:(CGFloat)h
                 action:(SEL)sel tag:(NSInteger)tag
                 parent:(NSView *)parent {
    BSOpaqueButton *b = [BSOpaqueButton
        buttonWithFrame:NSMakeRect(x, y, w, h)
                  title:title target:self action:sel];
    if (icon) {
        NSImage *img = [NSImage imageWithSystemSymbolName:icon
                             accessibilityDescription:title];
        if (img) { img.template = YES; b.image = img; }
        else bs_log_ns([NSString stringWithFormat:
            @"annotate icon missing symbol=%@", icon]);
    }
    b.toolTip = title;
    b.tag = tag;
    b.font = [NSFont systemFontOfSize:12];
    b.refusesFirstResponder = YES; /* 编辑文字时点工具条不失焦提交 */
    [parent addSubview:b];
    return b;
}
- (void)buildToolbar:(NSView *)bar width:(CGFloat)cw {
    /* 椭圆排矩形旁（2026-12-30 用户追加）; tag=AnnTool 枚举值 */
    NSArray<NSString *> *tools = @[
        BS_L(@"矩形", @"Rect"), BS_L(@"椭圆", @"Ellipse"),
        BS_L(@"箭头", @"Arrow"), BS_L(@"画笔", @"Pen"),
        BS_L(@"马赛克", @"Mosaic"), BS_L(@"文字", @"Text"),
        BS_L(@"序号", @"Number"), BS_L(@"高亮", @"Highlight")];
    NSArray<NSString *> *toolIcons = @[
        @"rectangle", @"oval", @"arrow.up.right", @"pencil",
        @"checkerboard.rectangle", @"textformat", @"1.circle",
        @"highlighter"];
    CGFloat toolW = bs_lang_is_zh() ? 52 : 68;
    const int toolTags[ANN_TOOL_COUNT] = {ANN_RECT, ANN_ELLIPSE, ANN_ARROW,
        ANN_PEN, ANN_MOSAIC, ANN_TEXT, ANN_NUMBER, ANN_HIGHLIGHT};
    _toolButtons = [NSMutableArray array];
    CGFloat x = 8;
    for (int i = 0; i < ANN_TOOL_COUNT; i++) {
        NSButton *b = [self barButton:tools[i] icon:toolIcons[i]
                                    x:x y:48 w:toolW h:42
                               action:@selector(pickTool:) tag:toolTags[i]
                               parent:bar];
        b.buttonType = NSButtonTypePushOnPushOff;
        [_toolButtons addObject:b];
        x += toolW + 4;
    }
    _toolButtons[0].state = NSControlStateValueOn;
    /* 描边|填充切换（矩形/椭圆; 2026-12-30 用户追加） */
    _fillButtons = [NSMutableArray array];
    NSArray<NSString *> *fillNames = @[BS_L(@"描边", @"Stroke"),
                                       BS_L(@"填充", @"Fill")];
    NSArray<NSString *> *fillIcons = @[@"square.dashed", @"square.fill"];
    CGFloat fillW = bs_lang_is_zh() ? 48 : 58;
    x += 6;
    for (int i = 0; i < 2; i++) {
        NSButton *b = [self barButton:fillNames[i] icon:fillIcons[i]
                                    x:x y:48 w:fillW h:42
                               action:@selector(pickFill:) tag:i parent:bar];
        b.buttonType = NSButtonTypePushOnPushOff;
        if ((i == 1) == _filled) b.state = NSControlStateValueOn;
        [_fillButtons addObject:b];
        x += fillW + 4;
    }
    /* colors on second row, positioned after width buttons below */
    CGFloat colorX = 8 + 36 + ANN_WIDTHS_COUNT * 38 + 14;
    _colorButtons = [NSMutableArray array];
    x = colorX;
    for (int i = 0; i < ANN_PALETTE_COUNT; i++) {
        NSButton *b = [[NSButton alloc]
            initWithFrame:NSMakeRect(x, 13, 20, 20)];
        b.bordered = NO;
        b.title = @"";
        b.tag = i;
        b.target = self;
        b.action = @selector(pickColor:);
        b.refusesFirstResponder = YES;
        AnnColor c = ANN_PALETTE[i];
        b.wantsLayer = YES;
        b.layer.backgroundColor = [NSColor colorWithRed:c.r/255.0
            green:c.g/255.0 blue:c.b/255.0 alpha:1].CGColor;
        b.layer.cornerRadius = 4;
        b.layer.borderWidth = 1;
        b.layer.borderColor = [NSColor separatorColor].CGColor;
        if (c.r == _color.r && c.g == _color.g && c.b == _color.b) {
            /* 默认选中色（设置窗标注组）：实色粗边框标示 */
            b.layer.borderWidth = 2.5;
            b.layer.borderColor =
                [NSColor colorWithSRGBRed:0 green:0.4 blue:0.8 alpha:1].CGColor;
        }
        [_colorButtons addObject:b];
        [bar addSubview:b];
        x += 24;
    }
    /* second row: widths, undo/redo, exits */
    x = 8;
    NSTextField *wl = [NSTextField
        labelWithString:BS_L(@"线宽", @"Width")];
    wl.frame = NSMakeRect(x, 12, 40, 20);
    wl.font = [NSFont systemFontOfSize:12];
    [bar addSubview:wl];
    x += 36;
    for (int i = 0; i < ANN_WIDTHS_COUNT; i++) {
        NSButton *b = [self barButton:
            [NSString stringWithFormat:@"%g", ANN_WIDTHS[i]]
            x:x y:10 w:34 action:@selector(pickWidth:) tag:i parent:bar];
        b.buttonType = NSButtonTypePushOnPushOff;
        if (ANN_WIDTHS[i] == _widthPt) b.state = NSControlStateValueOn;
        x += 38;
    }
    x = colorX + ANN_PALETTE_COUNT * 24 + 10;
    CGFloat undoW = bs_lang_is_zh() ? 64 : 78; /* EN Undo/Redo+图标防折行 */
    _undoBtn = [self barButton:BS_L(@"撤销", @"Undo")
                          icon:@"arrow.uturn.backward"
                             x:x y:10 w:undoW h:26
                        action:@selector(doUndo:) tag:0 parent:bar];
    x += undoW + 4;
    _redoBtn = [self barButton:BS_L(@"重做", @"Redo")
                          icon:@"arrow.uturn.forward"
                             x:x y:10 w:undoW h:26
                        action:@selector(doRedo:) tag:0 parent:bar];
    x += undoW + 8;
    /* 自动脱敏（借鉴批B）: OCR 扫底图敏感串, 整批加马赛克 */
    _redactBtn = [self barButton:BS_L(@"自动脱敏", @"Auto Redact")
        icon:@"eye.slash"
        x:x y:10 w:(bs_lang_is_zh() ? 92 : 124) h:26
        action:@selector(doAutoRedact:) tag:0 parent:bar];
    _redactBtn.toolTip = BS_L(
        @"本地 OCR 扫描邮箱/卡号/IP/API key/手机号/身份证并打马赛克，不外发",
        @"Local OCR scan for email/card/IP/API key/phone/ID and mosaic them; nothing leaves this Mac");
    /* exits right-aligned */
    NSArray<NSString *> *exits = @[BS_L(@"取消", @"Cancel"),
        BS_L(@"贴图", @"Pin"), BS_L(@"保存", @"Save"),
        BS_L(@"完成复制", @"Done: Copy")];
    NSArray<NSString *> *exitIcons = @[@"xmark", @"pin",
        @"square.and.arrow.down", @"doc.on.doc"];
    CGFloat ex = cw - 8;
    for (NSInteger i = 3; i >= 0; i--) {
        CGFloat bw = (i == 3) ? (bs_lang_is_zh() ? 84 : 104)
                              : (bs_lang_is_zh() ? 60 : 68);
        ex -= bw;
        /* tag=exitMode: 取消3 贴图2 保存1 完成复制0（按钮反序后
           勿用数组下标当 tag，否则完成复制会走取消） */
        NSButton *b = [self barButton:exits[i] icon:exitIcons[i]
                                    x:ex y:48 w:bw h:42
                               action:@selector(exitClicked:) tag:3 - i
                               parent:bar];
        b.autoresizingMask = NSViewMinXMargin;
        if (i == 3) { b.keyEquivalent = @"\r";
                      ((BSOpaqueButton *)b).bsPrimary = YES; }
        ex -= 6;
    }
    [self refreshUndoState];
}
/* 线宽档 -> 字号(pt): 2->14 3->20 5->28 8->36 12->48。
   文字新建/编辑改字号都跟随工具条线宽档（明说实现）。 */
- (float)fontPtForWidth:(float)w {
    if (w <= 2) return 14;
    if (w <= 3) return 20;
    if (w <= 5) return 28;
    if (w <= 8) return 36;
    return 48;
}
- (void)applyStyleToSelectedText {
    int idx = _editingIndex >= 0 ? _editingIndex : _selectedText;
    if (idx < 0 || idx >= ann_doc_count(_doc)) return;
    const AnnItem *cur = ann_doc_item(_doc, idx);
    if (!cur || cur->tool != ANN_TEXT) return;
    AnnItem it = *cur;
    it.color = _color;
    it.font_size = [self fontPtForWidth:_widthPt] * (float)_scale;
    if (_editingIndex >= 0) {
        _editStyleTouched = YES;
        /* 编辑中改样式先只更新输入框呈现, 提交时一并入 replace */
        _textField.font = [NSFont systemFontOfSize:
            [self fontPtForWidth:_widthPt]];
        _textField.textColor = [NSColor colorWithRed:_color.r/255.0
            green:_color.g/255.0 blue:_color.b/255.0 alpha:1];
        return;
    }
    ann_doc_replace(_doc, idx, &it);
    [self refreshImage];
}
- (void)pickTool:(NSButton *)sender {
    _tool = (int)sender.tag;
    bs_log_ns([NSString stringWithFormat:@"annotate tool=%d (%@)",
        _tool, sender.title]);
    for (NSButton *b in _toolButtons)
        b.state = (b == sender) ? NSControlStateValueOn : NSControlStateValueOff;
}
- (void)pickFill:(NSButton *)sender {
    _filled = sender.tag == 1;
    for (NSButton *b in _fillButtons)
        b.state = (b == sender) ? NSControlStateValueOn
                                : NSControlStateValueOff;
    bs_log_ns(_filled ? @"annotate fill mode=filled"
                      : @"annotate fill mode=stroke");
}
- (void)pickColor:(NSButton *)sender {
    _color = ANN_PALETTE[sender.tag];
    for (NSButton *b in _colorButtons) {
        BOOL sel = (b == sender);
        b.layer.borderWidth = sel ? 2.5 : 1;
        b.layer.borderColor = sel
            ? [NSColor colorWithSRGBRed:0 green:0.4 blue:0.8 alpha:1].CGColor
            : [NSColor separatorColor].CGColor;
    }
    [self applyStyleToSelectedText];
}
- (void)pickWidth:(NSButton *)sender {
    _widthPt = ANN_WIDTHS[sender.tag];
    for (NSView *v in sender.superview.subviews)
        if ([v isKindOfClass:[NSButton class]] && v != sender &&
            ((NSButton *)v).action == @selector(pickWidth:))
            ((NSButton *)v).state = NSControlStateValueOff;
    sender.state = NSControlStateValueOn;
    [self applyStyleToSelectedText];
}
- (void)refreshUndoState {
    _undoBtn.enabled = ann_can_undo(_doc) != 0;
    _redoBtn.enabled = ann_can_redo(_doc) != 0;
}
- (void)doUndo:(id)sender { (void)sender; _selectedText = -1;
    _selectedMosaic = -1;
    ann_undo(_doc); [self refreshImage]; }
- (void)doRedo:(id)sender { (void)sender; _selectedText = -1;
    _selectedMosaic = -1;
    ann_redo(_doc); [self refreshImage]; }

/* ---- 自动脱敏（借鉴批B）----
 * 底图 PNG -> bsocr_redact_scan(子进程 Vision + 敏感串扫描) ->
 * TSV 命中框 -> 整批 ANN_MOSAIC 入文档(一条撤销命令)。
 * 全程本地; 日志/toast 只报分类计数, 不记命中文本。 */
- (int)applyRedactTSV:(NSString *)tsv counts:(int *)counts
              skipped:(int *)skipped {
    for (int i = 0; i < ANN_SENS_COUNT; i++) counts[i] = 0;
    *skipped = 0;
    NSArray<NSString *> *lines =
        [tsv componentsSeparatedByString:@"\n"];
    AnnItem *items = malloc(sizeof(AnnItem) * MAX(lines.count, 1));
    int n = 0;
    for (NSString *line in lines) {
        NSArray<NSString *> *f =
            [line componentsSeparatedByString:@"\t"];
        if (f.count != 5) continue;
        int kind = -1;
        for (int i = 0; i < ANN_SENS_COUNT; i++)
            if ([f[0] isEqualToString:
                    [NSString stringWithUTF8String:
                        ann_sens_kind_name(i)]]) kind = i;
        if (kind < 0) continue;
        float x = [f[1] floatValue], y = [f[2] floatValue];
        float w = [f[3] floatValue], h = [f[4] floatValue];
        if (w < 2 || h < 2) continue;
        /* 已被现有马赛克覆盖的跳过(重复点击不叠层) */
        BOOL covered = NO;
        for (int i = 0; i < ann_doc_count(_doc) && !covered; i++) {
            const AnnItem *it = ann_doc_item(_doc, i);
            if (!it || it->tool != ANN_MOSAIC) continue;
            float ix = MAX(0, MIN(x + w, MAX(it->x0, it->x1)) -
                              MAX(x, MIN(it->x0, it->x1)));
            float iy = MAX(0, MIN(y + h, MAX(it->y0, it->y1)) -
                              MAX(y, MIN(it->y0, it->y1)));
            if (ix * iy > 0.7f * w * h) covered = YES;
        }
        if (covered) { (*skipped)++; continue; }
        AnnItem it; ann_item_defaults(&it, ANN_MOSAIC);
        it.x0 = x; it.y0 = y; it.x1 = x + w; it.y1 = y + h;
        /* 块边长随字高: 太小笔画可辨, 太大糊出框外(渲染只在框内) */
        float blk = MAX(8 * (float)_scale,
                        MIN(h * 0.6f, 32 * (float)_scale));
        it.mosaic_block = MAX(2, (int)lroundf(blk));
        items[n++] = it;
        counts[kind]++;
    }
    int added = 0;
    if (n > 0 && ann_doc_add_batch(_doc, items, n) >= 0) {
        added = n;
        _selectedMosaic = -1;
        [self refreshImage];
    } else {
        for (int i = 0; i < ANN_SENS_COUNT; i++) counts[i] = 0;
    }
    free(items);
    return added;
}
- (void)doAutoRedact:(id)sender {
    (void)sender;
    if (_redacting || _finished) return;
    if (_textField) [self commitText:_textField];
    uint64_t cap = (uint64_t)_base.w * _base.h * 4 + 65536;
    uint8_t *buf = malloc(cap);
    uint64_t len = bs_app_png_from_rgba(_base.px,
        (uint64_t)_base.w * _base.h * 4, _base.w, _base.h, buf, cap);
    NSData *png = len ? [NSData dataWithBytes:buf length:len] : nil;
    free(buf);
    if (!png) return;
    _redacting = YES;
    _redactBtn.enabled = NO;
    bs_log_ns(@"annotate auto-redact start");
    dispatch_async(dispatch_get_global_queue(
        QOS_CLASS_USER_INITIATED, 0), ^{
        uint8_t *out = malloc(262144);
        size_t outLen = 0;
        int rc = bsocr_redact_scan(png.bytes, png.length,
                                   out, 262144, &outLen);
        NSString *tsv = rc == 0
            ? [[NSString alloc] initWithBytes:out length:outLen
                                     encoding:NSUTF8StringEncoding]
            : nil;
        free(out);
        dispatch_async(dispatch_get_main_queue(), ^{
            _redacting = NO;
            _redactBtn.enabled = YES;
            if (_finished) return;
            if (rc != 0 || !tsv) {
                NSString *msg = BS_L(
                    @"自动脱敏失败：OCR 引擎异常，请重试",
                    @"Auto redact failed: OCR engine error, please retry");
                bs_app_toast((const uint8_t *)msg.UTF8String,
                             strlen(msg.UTF8String));
                bs_log_ns([NSString stringWithFormat:
                    @"annotate auto-redact failed rc=%d", rc]);
                return;
            }
            int counts[ANN_SENS_COUNT], skipped = 0;
            int added = [self applyRedactTSV:tsv counts:counts
                                     skipped:&skipped];
            bs_log_ns([NSString stringWithFormat:
                @"annotate auto-redact added=%d skipped=%d email=%d "
                @"card=%d ip=%d apikey=%d phone=%d idcard=%d",
                added, skipped, counts[ANN_SENS_EMAIL],
                counts[ANN_SENS_CARD], counts[ANN_SENS_IP],
                counts[ANN_SENS_APIKEY], counts[ANN_SENS_PHONE],
                counts[ANN_SENS_IDCARD]]);
            NSString *msg;
            if (added == 0 && skipped == 0) {
                msg = BS_L(@"未发现敏感信息（邮箱/卡号/IP/API key/手机号/身份证）",
                           @"No sensitive info found (email/card/IP/API key/phone/ID)");
            } else if (added == 0) {
                msg = BS_L(@"敏感区域已全部打码，未重复添加",
                           @"All sensitive regions already redacted");
            } else {
                NSArray<NSString *> *names = @[
                    BS_L(@"邮箱", @"email"), BS_L(@"银行卡", @"card"),
                    @"IP", @"API key",
                    BS_L(@"手机号", @"phone"), BS_L(@"身份证", @"ID")];
                NSMutableArray<NSString *> *parts = [NSMutableArray array];
                for (int i = 0; i < ANN_SENS_COUNT; i++)
                    if (counts[i] > 0)
                        [parts addObject:[NSString stringWithFormat:
                            @"%@ %d", names[i], counts[i]]];
                msg = [NSString stringWithFormat:BS_L(
                    @"已脱敏 %d 处（%@），可撤销或单击马赛克后 Delete 删除",
                    @"Redacted %d (%@); undo, or click a mosaic and press Delete"),
                    added, [parts componentsJoinedByString:@" · "]];
            }
            bs_app_toast((const uint8_t *)msg.UTF8String,
                         strlen(msg.UTF8String));
        });
    });
}

/* render base+doc (+Chinese text shim) into NSImage */
- (AnnImage)renderedBuffer {
    AnnImage out = {_base.w, _base.h, malloc((size_t)_base.w * _base.h * 4)};
    ann_render(&_base, _doc, &out);
    for (int i = 0; i < ann_doc_count(_doc); i++) {
        const AnnItem *it = ann_doc_item(_doc, i);
        if (it && it->tool == ANN_TEXT && it->text &&
            ann_shim_text_needs_coretext(it->text))
            ann_shim_draw_text(&out, it->x0, it->y0, it->text,
                               it->color, it->font_size);
    }
    return out;
}
- (NSImage *)renderedImage {
    AnnImage out = [self renderedBuffer];
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL pixelsWide:out.w pixelsHigh:out.h
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO
        colorSpaceName:NSDeviceRGBColorSpace
        bitmapFormat:NSBitmapFormatAlphaNonpremultiplied
        bytesPerRow:out.w * 4 bitsPerPixel:32];
    memcpy(rep.bitmapData, out.px, (size_t)out.w * out.h * 4);
    free(out.px);
    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(out.w, out.h)];
    [img addRepresentation:rep];
    return img;
}
- (NSData *)finalPNG {
    AnnImage out = [self renderedBuffer];
    uint64_t cap = (uint64_t)out.w * out.h * 4 + 65536;
    uint8_t *buf = malloc(cap);
    uint64_t n = bs_app_png_from_rgba(out.px, (uint64_t)out.w * out.h * 4,
                                      out.w, out.h, buf, cap);
    free(out.px);
    NSData *d = n ? [NSData dataWithBytes:buf length:n] : nil;
    free(buf);
    return d;
}
- (void)refreshImage {
    _currentImage = [self renderedImage];
    [_canvasView setNeedsDisplay:YES];
    [self refreshUndoState];
}
- (void)show {
    [_window center];
    [NSApp activateIgnoringOtherApps:YES];
    [_window makeKeyAndOrderFront:nil];
}
/* canvas mouse handling (called by BSCanvasView, image px coords) */
- (NSPoint)imagePointForViewPoint:(NSPoint)p view:(NSView *)view {
    double iw = _base.w, ih = _base.h;
    double fit = MIN(view.bounds.size.width / iw,
                     view.bounds.size.height / ih);
    double ox = (view.bounds.size.width - iw * fit) / 2;
    double oy = (view.bounds.size.height - ih * fit) / 2;
    /* NSImageView proportional: image centered, y up in view coords */
    double ix = (p.x - ox) / fit;
    double iy = ih - (p.y - oy) / fit;
    return NSMakePoint(MAX(0, MIN(iw, ix)), MAX(0, MIN(ih, iy)));
}
/* 文字件命中框(图 px): 按字号测宽, 四周留 6px 抓取边距 */
- (NSRect)textBoundsForItem:(const AnnItem *)it {
    NSString *t = it->text ? [NSString stringWithUTF8String:it->text] : @"";
    NSFont *f = [NSFont systemFontOfSize:MAX(it->font_size, 8)];
    CGFloat w = [t sizeWithAttributes:@{NSFontAttributeName: f}].width;
    return NSMakeRect(it->x0 - 6, it->y0 - 6,
                      MAX(w, 20) + 12, it->font_size * 1.35 + 12);
}
- (int)hitTextAt:(NSPoint)imgPt {
    for (int i = ann_doc_count(_doc) - 1; i >= 0; i--) {
        const AnnItem *it = ann_doc_item(_doc, i);
        if (it && it->tool == ANN_TEXT &&
            NSPointInRect(imgPt, [self textBoundsForItem:it]))
            return i;
    }
    return -1;
}
- (int)hitMosaicAt:(NSPoint)imgPt {
    for (int i = ann_doc_count(_doc) - 1; i >= 0; i--) {
        const AnnItem *it = ann_doc_item(_doc, i);
        if (it && it->tool == ANN_MOSAIC &&
            imgPt.x >= MIN(it->x0, it->x1) &&
            imgPt.x <= MAX(it->x0, it->x1) &&
            imgPt.y >= MIN(it->y0, it->y1) &&
            imgPt.y <= MAX(it->y0, it->y1))
            return i;
    }
    return -1;
}
- (void)snapshotItem:(const AnnItem *)it {
    _snapX = it->x0; _snapY = it->y0; _snapFont = it->font_size;
    _snapColor = it->color;
    _snapText = it->text ? [NSString stringWithUTF8String:it->text] : @"";
}
- (void)canvasMouseDown:(NSPoint)imgPt view:(NSView *)view
             clickCount:(NSInteger)clickCount {
    if (_textField) [self commitText:_textField]; /* 点别处=失焦确认 */
    int hit = [self hitTextAt:imgPt];
    if (hit >= 0) {
        _selectedText = hit;
        if (clickCount >= 2) {
            [self beginEditTextAtIndex:hit view:view];
        } else {
            const AnnItem *it = ann_doc_item(_doc, hit);
            [self snapshotItem:it];
            _moveIndex = hit; _moveChanged = NO;
            _moveOffset = NSMakePoint(imgPt.x - it->x0, imgPt.y - it->y0);
            [_canvasView setNeedsDisplay:YES];
        }
        return;
    }
    _selectedText = -1;
    /* 马赛克单击选中(Delete 删): 仅拖拽类工具, 文字/序号点击
       语义不变; 真拖拽仍是画新件, 松手无位移才选中 */
    _mosaicCandidate = (_tool == ANN_TEXT || _tool == ANN_NUMBER)
        ? -1 : [self hitMosaicAt:imgPt];
    if (_mosaicCandidate < 0) _selectedMosaic = -1;
    if (_tool == ANN_NUMBER) {
        AnnItem it; ann_item_defaults(&it, ANN_NUMBER);
        it.x0 = imgPt.x; it.y0 = imgPt.y; it.color = _color;
        it.font_size = (float)(15 * _scale);
        ann_doc_add(_doc, &it);
        [self refreshImage];
        return;
    }
    if (_tool == ANN_TEXT) { [self beginTextAt:imgPt view:view]; return; }
    _dragging = YES;
    _dragStartImg = imgPt; _dragCurImg = imgPt;
    _stroke = [NSMutableArray arrayWithObject:[NSValue valueWithPoint:imgPt]];
}
- (void)canvasMouseDragged:(NSPoint)imgPt shift:(BOOL)shift {
    _shiftDown = shift;
    if (_moveIndex >= 0) {
        float nx = imgPt.x - _moveOffset.x, ny = imgPt.y - _moveOffset.y;
        const AnnItem *it = ann_doc_item(_doc, _moveIndex);
        if (it && (fabs(nx - it->x0) >= 1 || fabs(ny - it->y0) >= 1)) {
            ann_doc_set_pos_transient(_doc, _moveIndex, nx, ny);
            _moveChanged = YES;
            [self refreshImage];
        }
        return;
    }
    if (!_dragging) return;
    _dragCurImg = imgPt;
    if (_tool == ANN_PEN || _tool == ANN_HIGHLIGHT) {
        NSPoint last = _stroke.lastObject.pointValue;
        if (hypot(imgPt.x - last.x, imgPt.y - last.y) >= 2)
            [_stroke addObject:[NSValue valueWithPoint:imgPt]];
    }
    [_canvasView setNeedsDisplay:YES];
}
- (void)canvasMouseUp:(NSPoint)imgPt shift:(BOOL)shift {
    _shiftDown = shift;
    if (_moveIndex >= 0) {
        if (_moveChanged) {
            AnnItem before; ann_item_defaults(&before, ANN_TEXT);
            before.x0 = _snapX; before.y0 = _snapY;
            before.font_size = _snapFont; before.color = _snapColor;
            before.text = (char *)_snapText.UTF8String;
            ann_doc_commit_replace(_doc, _moveIndex, &before);
            bs_log_ns([NSString stringWithFormat:
                @"annotate text moved idx=%d", _moveIndex]);
        }
        _moveIndex = -1; _moveChanged = NO;
        [self refreshImage];
        return;
    }
    if (!_dragging) return;
    _dragging = NO;
    _dragCurImg = imgPt;
    if (_mosaicCandidate >= 0 &&
        fabs(imgPt.x - _dragStartImg.x) < 3 &&
        fabs(imgPt.y - _dragStartImg.y) < 3) {
        _selectedMosaic = _mosaicCandidate;
        _mosaicCandidate = -1;
        _stroke = nil;
        bs_log_ns([NSString stringWithFormat:
            @"annotate mosaic selected idx=%d", _selectedMosaic]);
        [_canvasView setNeedsDisplay:YES];
        return;
    }
    _mosaicCandidate = -1;
    _selectedMosaic = -1;
    AnnItem it; ann_item_defaults(&it, (AnnTool)_tool);
    it.color = _color;
    it.width = _widthPt * (float)_scale;
    if (_tool == ANN_PEN || _tool == ANN_HIGHLIGHT) {
        if (_tool == ANN_HIGHLIGHT) {
            it.width = MAX(it.width, (float)(10 * _scale));
            it.color.a = 110;
        }
        int n = (int)_stroke.count;
        float *pts = malloc(sizeof(float) * 2 * MAX(n, 1));
        for (int i = 0; i < n; i++) {
            NSPoint p = _stroke[i].pointValue;
            pts[2*i] = p.x; pts[2*i+1] = p.y;
        }
        it.pts = pts; it.npts = n;
        ann_doc_add(_doc, &it);
        free(pts);
    } else {
        it.x0 = _dragStartImg.x; it.y0 = _dragStartImg.y;
        it.x1 = imgPt.x; it.y1 = imgPt.y;
        if (_tool == ANN_ELLIPSE && _shiftDown) {
            /* Shift 锁正圆: 边长取两轴较大者, 保留拖拽方向 */
            float side = MAX(fabs(it.x1 - it.x0), fabs(it.y1 - it.y0));
            it.x1 = it.x0 + (it.x1 >= it.x0 ? side : -side);
            it.y1 = it.y0 + (it.y1 >= it.y0 ? side : -side);
        }
        if (_tool == ANN_MOSAIC) it.mosaic_block = (int)(12 * _scale);
        if (_tool == ANN_RECT || _tool == ANN_ELLIPSE) it.filled = _filled ? 1 : 0;
        if (fabs(it.x1 - it.x0) >= 2 || fabs(it.y1 - it.y0) >= 2)
            ann_doc_add(_doc, &it);
    }
    _stroke = nil;
    [self refreshImage];
}
- (void)drawPreviewInView:(NSView *)view {
    if (!_dragging && _selectedText < 0 && _selectedMosaic < 0) return;
    double iw = _base.w, ih = _base.h;
    double fit = MIN(view.bounds.size.width / iw,
                     view.bounds.size.height / ih);
    double ox = (view.bounds.size.width - iw * fit) / 2;
    double oy = (view.bounds.size.height - ih * fit) / 2;
    /* image px -> view pt (y flip) */
    #define VP(p) NSMakePoint(ox + (p).x * fit, oy + (ih - (p).y) * fit)
    NSColor *col = [NSColor colorWithRed:_color.r/255.0 green:_color.g/255.0
                                    blue:_color.b/255.0 alpha:0.9];
    [col setStroke];
    NSBezierPath *path = [NSBezierPath bezierPath];
    path.lineWidth = MAX(_widthPt * fit * _scale, 1);
    if (_tool == ANN_ELLIPSE) {
        NSPoint cur = _dragCurImg;
        if (_shiftDown) {
            float side = MAX(fabs(cur.x - _dragStartImg.x),
                             fabs(cur.y - _dragStartImg.y));
            cur.x = _dragStartImg.x + (cur.x >= _dragStartImg.x ? side : -side);
            cur.y = _dragStartImg.y + (cur.y >= _dragStartImg.y ? side : -side);
        }
        NSPoint a = VP(_dragStartImg), b = VP(cur);
        [path appendBezierPathWithOvalInRect:
            NSMakeRect(MIN(a.x,b.x), MIN(a.y,b.y),
                       fabs(a.x-b.x), fabs(a.y-b.y))];
    } else if (_tool == ANN_RECT || _tool == ANN_MOSAIC) {
        NSPoint a = VP(_dragStartImg), b = VP(_dragCurImg);
        [path appendBezierPathWithRect:NSMakeRect(MIN(a.x,b.x), MIN(a.y,b.y),
            fabs(a.x-b.x), fabs(a.y-b.y))];
    } else if (_tool == ANN_ARROW) {
        [path moveToPoint:VP(_dragStartImg)];
        [path lineToPoint:VP(_dragCurImg)];
    } else if ((_tool == ANN_PEN || _tool == ANN_HIGHLIGHT) &&
               _stroke.count > 0) {
        [path moveToPoint:VP(_stroke[0].pointValue)];
        for (NSValue *v in _stroke) [path lineToPoint:VP(v.pointValue)];
        if (_tool == ANN_HIGHLIGHT) {
            [[col colorWithAlphaComponent:0.45] setStroke];
            path.lineWidth = MAX(10 * _scale * fit, 4);
        }
    }
    if (_filled && (_tool == ANN_RECT || _tool == ANN_ELLIPSE))
        [path fill];
    else
        [path stroke];
    if (_selectedText >= 0 && _selectedText < ann_doc_count(_doc)) {
        const AnnItem *sel = ann_doc_item(_doc, _selectedText);
        if (sel && sel->tool == ANN_TEXT) {
            NSRect b = [self textBoundsForItem:sel];
            NSPoint a = VP(NSMakePoint(b.origin.x, b.origin.y));
            NSPoint c = VP(NSMakePoint(NSMaxX(b), NSMaxY(b)));
            NSBezierPath *box = [NSBezierPath bezierPathWithRect:
                NSMakeRect(MIN(a.x, c.x), MIN(a.y, c.y),
                           fabs(c.x - a.x), fabs(c.y - a.y))];
            [[NSColor colorWithSRGBRed:0 green:0.45 blue:0.9 alpha:1]
                setStroke];
            box.lineWidth = 1.5;
            CGFloat dash[2] = {5, 3};
            [box setLineDash:dash count:2 phase:0];
            [box stroke];
        }
    }
    if (_selectedMosaic >= 0 &&
        _selectedMosaic < ann_doc_count(_doc)) {
        const AnnItem *sel = ann_doc_item(_doc, _selectedMosaic);
        if (sel && sel->tool == ANN_MOSAIC) {
            NSPoint a = VP(NSMakePoint(MIN(sel->x0, sel->x1),
                                       MIN(sel->y0, sel->y1)));
            NSPoint c = VP(NSMakePoint(MAX(sel->x0, sel->x1),
                                       MAX(sel->y0, sel->y1)));
            NSBezierPath *box = [NSBezierPath bezierPathWithRect:
                NSMakeRect(MIN(a.x, c.x), MIN(a.y, c.y),
                           fabs(c.x - a.x), fabs(c.y - a.y))];
            [[NSColor colorWithSRGBRed:0 green:0.45 blue:0.9 alpha:1]
                setStroke];
            box.lineWidth = 1.5;
            CGFloat dash[2] = {5, 3};
            [box setLineDash:dash count:2 phase:0];
            [box stroke];
        }
    }
    #undef VP
}
- (NSTextField *)makeTextFieldAt:(NSPoint)imgPt view:(NSView *)view
                        fontPt:(CGFloat)fontPt color:(AnnColor)color {
    double iw = _base.w, ih = _base.h;
    double fit = MIN(view.bounds.size.width / iw,
                     view.bounds.size.height / ih);
    double ox = (view.bounds.size.width - iw * fit) / 2;
    double oy = (view.bounds.size.height - ih * fit) / 2;
    NSPoint vp = NSMakePoint(ox + imgPt.x * fit, oy + (ih - imgPt.y) * fit);
    CGFloat fh = fontPt * fit * _scale + 14;
    NSTextField *f = [[NSTextField alloc]
        initWithFrame:NSMakeRect(vp.x, vp.y - fh + 6, 300, fh)];
    f.placeholderString = BS_L(@"输入文字，回车确认，Esc 退出标注",
        @"Type text, Enter to confirm, Esc exits annotate");
    f.target = self;
    f.action = @selector(commitText:);
    f.delegate = self;
    f.font = [NSFont systemFontOfSize:fontPt * fit * _scale];
    f.textColor = [NSColor colorWithRed:color.r/255.0 green:color.g/255.0
                                   blue:color.b/255.0 alpha:1];
    f.backgroundColor = [NSColor colorWithWhite:1 alpha:0.96];
    f.drawsBackground = YES;
    f.bordered = YES;
    [view addSubview:f];
    [_window makeFirstResponder:f];
    return f;
}
- (void)beginTextAt:(NSPoint)imgPt view:(NSView *)view {
    if (_textField) [self commitText:_textField];
    _editingIndex = -1;
    _dragStartImg = imgPt;
    _textField = [self makeTextFieldAt:imgPt view:view
        fontPt:[self fontPtForWidth:_widthPt] color:_color];
    bs_log_ns(@"annotate text input shown");
}
/* 双击已放文字: 原地编辑, 预填原文/原色/原字号 */
- (void)beginEditTextAtIndex:(int)idx view:(NSView *)view {
    if (_textField) [self commitText:_textField];
    const AnnItem *it = ann_doc_item(_doc, idx);
    if (!it || it->tool != ANN_TEXT) return;
    [self snapshotItem:it];
    _editingIndex = idx;
    _editStyleTouched = NO;
    _selectedText = idx;
    _color = it->color;
    _textField = [self makeTextFieldAt:NSMakePoint(it->x0, it->y0)
        view:view fontPt:it->font_size / (float)_scale color:it->color];
    _textField.stringValue = _snapText;
    NSText *ed = [_window fieldEditor:YES forObject:_textField];
    [ed setSelectedRange:NSMakeRange(_snapText.length, 0)];
    bs_log_ns([NSString stringWithFormat:
        @"annotate text edit begin idx=%d", idx]);
}
- (void)commitText:(NSTextField *)sender {
    if (!_textField || sender != _textField) return;
    NSString *text = sender.stringValue;
    int idx = _editingIndex;
    /* 先清状态再移除: removeFromSuperview 会同步触发失焦回调重入,
       状态未清会把同一文字再新建一件（证据图重复文字根因）。 */
    _textField = nil;
    _editingIndex = -1;
    sender.delegate = nil;
    [sender removeFromSuperview];
    if (idx >= 0) {
        if (text.length == 0) {
            ann_doc_delete(_doc, idx);
            _selectedText = -1;
            bs_log_ns(@"annotate text edit emptied -> deleted");
        } else {
            AnnItem it; ann_item_defaults(&it, ANN_TEXT);
            it.x0 = _snapX; it.y0 = _snapY;
            it.color = _color;
            /* 编辑中动过线宽档才改字号, 否则保留原字号 */
            it.font_size = _editStyleTouched
                ? [self fontPtForWidth:_widthPt] * (float)_scale
                : _snapFont;
            it.text = (char *)text.UTF8String;
            ann_doc_replace(_doc, idx, &it);
            _selectedText = idx;
            bs_log_ns([NSString stringWithFormat:
                @"annotate text edited idx=%d", idx]);
        }
    } else if (text.length > 0) {
        AnnItem it; ann_item_defaults(&it, ANN_TEXT);
        it.x0 = _dragStartImg.x; it.y0 = _dragStartImg.y;
        it.color = _color;
        it.font_size = [self fontPtForWidth:_widthPt] * (float)_scale;
        it.text = (char *)text.UTF8String;
        _selectedText = ann_doc_add(_doc, &it);
    }
    [_window makeFirstResponder:_canvasView];
    [self refreshImage];
}
- (void)cancelTextEdit {
    if (!_textField) return;
    NSTextField *f = _textField;
    _textField = nil;
    _editingIndex = -1;   /* 文档未动, 即还原 */
    f.delegate = nil;
    [f removeFromSuperview];
    [_window makeFirstResponder:_canvasView];
    [_canvasView setNeedsDisplay:YES];
    bs_log_ns(@"annotate text edit cancelled (restored)");
}
/* 失焦确认 */
- (void)controlTextDidEndEditing:(NSNotification *)note {
    if (note.object == _textField) [self commitText:_textField];
}
/* Esc 退出标注窗（用户令「退出当前操作」：文字编辑中一次 Esc
   直接退出，finishWithExit 内先还原编辑不落字，不做两段式） */
- (BOOL)control:(NSControl *)control textView:(NSTextView *)tv
    doCommandBySelector:(SEL)sel {
    (void)tv;
    if (control == _textField && sel == @selector(cancelOperation:)) {
        bs_esc_exit_topmost("key");
        return YES;
    }
    return NO;
}
/* Esc 退出标注窗（中央出口）；选中文字 Delete 删除 */
- (BOOL)canvasKeyDown:(NSEvent *)e {
    if (e.keyCode == 53) {
        bs_esc_exit_topmost("key");
        return YES;
    }
    if (_textField) return NO;
    if (e.keyCode == 51 || e.keyCode == 117) {
        if (_selectedText >= 0) {
            ann_doc_delete(_doc, _selectedText);
            bs_log_ns([NSString stringWithFormat:
                @"annotate text deleted idx=%d", _selectedText]);
            _selectedText = -1;
            _selectedMosaic = -1;
            [self refreshImage];
            return YES;
        }
        if (_selectedMosaic >= 0 &&
            _selectedMosaic < ann_doc_count(_doc)) {
            ann_doc_delete(_doc, _selectedMosaic);
            bs_log_ns([NSString stringWithFormat:
                @"annotate mosaic deleted idx=%d", _selectedMosaic]);
            _selectedMosaic = -1;
            [self refreshImage];
            return YES;
        }
    }
    return NO;
}
/* 离屏证据: 放一件文字并进入编辑态（改后文案已填入输入框） */
- (void)evidenceSetupTextEdit {
    AnnItem it; ann_item_defaults(&it, ANN_TEXT);
    it.x0 = 120 * _scale; it.y0 = 150 * _scale;
    it.color = ANN_PALETTE[0];
    it.font_size = 20 * (float)_scale;
    it.text = (char *)(bs_lang_is_zh() ? "原始文字 old" : "old text");
    int idx = ann_doc_add(_doc, &it);
    [self refreshImage];
    [self beginEditTextAtIndex:idx view:_canvasView];
    _textField.stringValue = BS_L(@"编辑后文字 edited 双击可改",
        @"edited text, double-click to edit");
}
- (void)evidenceSetupRectEllipse {
    /* 四格: 描边矩形/填充矩形/描边椭圆/填充椭圆 */
    struct { AnnTool tool; int filled; float x, y; int color; } cells[4] = {
        {ANN_RECT, 0, 60, 100, 0}, {ANN_RECT, 1, 470, 100, 3},
        {ANN_ELLIPSE, 0, 60, 300, 4}, {ANN_ELLIPSE, 1, 470, 300, 5}};
    for (int i = 0; i < 4; i++) {
        AnnItem it; ann_item_defaults(&it, cells[i].tool);
        /* 证据底图 900x560 图 px, 坐标直接用图 px 不乘 scale */
        it.x0 = cells[i].x; it.y0 = cells[i].y;
        it.x1 = cells[i].x + 330;
        it.y1 = cells[i].y + 150;
        it.width = 6;
        it.color = ANN_PALETTE[cells[i].color];
        it.filled = cells[i].filled;
        ann_doc_add(_doc, &it);
    }
    [self refreshImage];
}
- (void)evidenceUndoRectEllipse {
    for (int i = 0; i < 4; i++) ann_undo(_doc);
    [self refreshImage];
}
- (void)evidenceNewTextViaClick {
    /* 走真实路径: 点文字工具按钮(tag 核对) -> 画布点击出输入框
       -> 填字回车落字。日志 tool=4 + text input shown 为证。 */
    for (NSButton *b in _toolButtons)
        if (b.tag == ANN_TEXT) [self pickTool:b];
    [self canvasMouseDown:NSMakePoint(120, 470) view:_canvasView
               clickCount:1];
    if (_textField) {
        _textField.stringValue = BS_L(@"新文字落字 new text", @"new text");
        [self commitText:_textField];
    }
    bs_log_ns([NSString stringWithFormat:
        @"annotate evidence new-text doc_count=%d", ann_doc_count(_doc)]);
}
- (void)evidenceCommitTextEdit {
    if (_textField) [self commitText:_textField];
}
/* 自动脱敏离屏证据（借鉴批B）: 底图含 8 处假敏感串 + 普通数字行,
   走真实扫描(bsocr_redact_scan 子进程 Vision) + 整批马赛克,
   再验整批一次撤销/重做 + 单击选中 Delete 删除一件后撤销恢复。
   返回摘要串供 selftest 日志; 期望 added=8
   (email1 card1 ip1 apikey2 phone2 idcard1), 普通行 0 命中。 */
- (NSString *)evidenceAutoRedact {
    uint64_t cap = (uint64_t)_base.w * _base.h * 4 + 65536;
    uint8_t *buf = malloc(cap);
    uint64_t len = bs_app_png_from_rgba(_base.px,
        (uint64_t)_base.w * _base.h * 4, _base.w, _base.h, buf, cap);
    NSData *png = len ? [NSData dataWithBytes:buf length:len] : nil;
    free(buf);
    if (!png) return @"auto-redact evidence png_encode_failed";
    uint8_t *out = malloc(262144);
    size_t outLen = 0;
    int rc = bsocr_redact_scan(png.bytes, png.length, out, 262144, &outLen);
    NSString *tsv = rc == 0
        ? [[NSString alloc] initWithBytes:out length:outLen
                                 encoding:NSUTF8StringEncoding]
        : nil;
    free(out);
    if (rc != 0 || !tsv)
        return [NSString stringWithFormat:
            @"auto-redact evidence scan_failed rc=%d", rc];
    int counts[ANN_SENS_COUNT], skipped = 0;
    int before = ann_doc_count(_doc);
    int added = [self applyRedactTSV:tsv counts:counts skipped:&skipped];
    int afterAdd = ann_doc_count(_doc);
    ann_undo(_doc);
    int afterUndo = ann_doc_count(_doc);
    ann_redo(_doc);
    int afterRedo = ann_doc_count(_doc);
    [self refreshImage];
    /* 单击第一件马赛克中心选中 -> Delete 删除 -> 撤销恢复 */
    int deleteOk = 0;
    for (int i = 0; i < ann_doc_count(_doc); i++) {
        const AnnItem *it = ann_doc_item(_doc, i);
        if (!it || it->tool != ANN_MOSAIC) continue;
        NSPoint c = NSMakePoint((it->x0 + it->x1) / 2,
                                (it->y0 + it->y1) / 2);
        [self canvasMouseDown:c view:_canvasView clickCount:1];
        [self canvasMouseUp:c shift:NO];
        if (_selectedMosaic == i) {
            NSEvent *del = [NSEvent
                keyEventWithType:NSEventTypeKeyDown
                        location:NSZeroPoint modifierFlags:0
                       timestamp:0 windowNumber:0 context:nil
                      characters:@"\177"
     charactersIgnoringModifiers:@"\177" isARepeat:NO keyCode:51];
            if ([self canvasKeyDown:del] &&
                ann_doc_count(_doc) == afterRedo - 1) {
                ann_undo(_doc);
                [self refreshImage];
                deleteOk = ann_doc_count(_doc) == afterRedo;
            }
        }
        break;
    }
    return [NSString stringWithFormat:
        @"auto-redact evidence added=%d skipped=%d email=%d card=%d "
        @"ip=%d apikey=%d phone=%d idcard=%d doc_before=%d "
        @"doc_after_add=%d doc_after_undo=%d doc_after_redo=%d "
        @"delete_ok=%d",
        added, skipped, counts[ANN_SENS_EMAIL], counts[ANN_SENS_CARD],
        counts[ANN_SENS_IP], counts[ANN_SENS_APIKEY],
        counts[ANN_SENS_PHONE], counts[ANN_SENS_IDCARD],
        before, afterAdd, afterUndo, afterRedo, deleteOk];
}
- (void)exitClicked:(NSButton *)sender { [self finishWithExit:(int)sender.tag]; }
- (void)finishWithExit:(int)exitMode {
    if (_finished) return;
    if (_textField && exitMode != 3) [self commitText:_textField];
    else if (_textField) [self cancelTextEdit];
    _finished = YES;
    if (exitMode != 3) {
        NSData *png = [self finalPNG];
        if (png) {
            if (exitMode == 0) {
                bs_png_copy_to_clipboard(png.bytes, png.length);
                bs_log_ns(@"annotate exit=copy");
            } else if (exitMode == 1) {
                char out[1024];
                if (bs_png_save_to_file(png.bytes, png.length, NULL,
                                        out, sizeof out))
                    bs_log_ns([NSString stringWithFormat:
                        @"annotate exit=save %s", out]);
            } else if (exitMode == 2) {
                int id = bs_pin_create_image(png.bytes, png.length,
                                             -1, -1, 1.0 / _scale);
                bs_log_ns([NSString stringWithFormat:
                    @"annotate exit=pin id=%d", id]);
            }
        }
    } else bs_log_ns(@"annotate exit=cancel");
    [_window orderOut:nil];
    _window.contentView = nil;
    [_window close];
    _window = nil;
    _currentImage = nil;
    bs_enqueue(6, exitMode, (BSRect){0,0,0,0}, 0, 1);
    if (g_annotate == self) g_annotate = nil;
    bs_esc_state_changed();
    bs_mem_relief("annotate-closed");
}
- (void)windowWillClose:(NSNotification *)note {
    (void)note;
    [self finishWithExit:3];
}
- (void)dealloc {
    if (_doc) ann_doc_free(_doc);
    free(_base.px);
}
@end

@implementation BSCanvasView
- (BOOL)acceptsFirstResponder { return YES; }
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    [[NSColor windowBackgroundColor] setFill];
    NSRectFill(self.bounds);
    NSImage *img = _owner.currentImage;
    if (img) {
        double iw = img.size.width, ih = img.size.height;
        double fit = MIN(self.bounds.size.width / iw,
                         self.bounds.size.height / ih);
        NSRect r = NSMakeRect((self.bounds.size.width - iw * fit) / 2,
                              (self.bounds.size.height - ih * fit) / 2,
                              iw * fit, ih * fit);
        [img drawInRect:r fromRect:NSZeroRect
              operation:NSCompositingOperationCopy fraction:1];
    }
    [_owner drawPreviewInView:self];
}
- (void)mouseDown:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    [_owner canvasMouseDown:[_owner imagePointForViewPoint:p view:self]
                       view:self clickCount:e.clickCount];
    /* 文字工具/双击编辑已建输入框并聚焦: 不得抢回第一响应者,
       否则输入框失焦空提交瞬间消失（2026-12-30 文字用不了根因） */
    if (!_owner.textField) [self.window makeFirstResponder:self];
}
- (void)mouseDragged:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    [_owner canvasMouseDragged:[_owner imagePointForViewPoint:p view:self]
                         shift:(e.modifierFlags & NSEventModifierFlagShift) != 0];
    [self setNeedsDisplay:YES];
}
- (void)mouseUp:(NSEvent *)e {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    [_owner canvasMouseUp:[_owner imagePointForViewPoint:p view:self]
                    shift:(e.modifierFlags & NSEventModifierFlagShift) != 0];
}
- (void)keyDown:(NSEvent *)e {
    NSString *chars = e.charactersIgnoringModifiers;
    if ([_owner canvasKeyDown:e]) return;
    if ((e.modifierFlags & NSEventModifierFlagCommand) &&
        [chars isEqualToString:@"z"]) {
        if (e.modifierFlags & NSEventModifierFlagShift) [_owner doRedo:nil];
        else [_owner doUndo:nil];
        return;
    }
    [super keyDown:e];
}
@end

bool bs_app_annotate(const uint8_t *png, size_t png_len, double scale) {
    if (g_annotate) {
        [g_annotate show];
        bs_esc_state_changed();
        return false;
    }
    NSData *data = [NSData dataWithBytes:png length:png_len];
    g_annotate = [[BSAnnotateController alloc] initWithPNG:data scale:scale];
    if (!g_annotate) return false;
    [g_annotate show];
    bs_log_ns(@"annotate window opened");
    bs_esc_state_changed();
    return true;
}


/* ================= Esc 全状态退出（2026-12-30 用户令） =================
   「按 esc 要退出当前的截图操作」：任一状态 Esc 立即退出该操作
   并复位。非 key/目标 app 前台时本地 keyDown 到不了，靠全局
   轮询 bs_app_escape_down（CGEventSourceKeyState，无需辅助功能
   授权）边沿检测；本地按键快路径与轮询共用同一出口+闩锁，
   一次按下只退最上层一个状态、按住不连发（keyDown 自动重复
   与轮询双到都吞），松开再按才退下一层。
   优先级：跟拍 > 框选浮层 > 标注 > 权限窗 > 设置 > 面板 > 贴图。
   轮询 NSTimer 30ms 仅有状态时运行（common modes，拖拽 tracking
   中也走），无状态停表；wait_event/pump_events/sleep 分片另有
   bs_esc_poll 兜底，长截图循环不断档。跟拍 Esc 只置 cancel
   标志交 Blood 循环收尾（手动=取消丢弃、自动中=停自动回跟拍、
   URL 自动=停并保留已拼，语义与工具条提示一致），Blood 侧
   已删自有 Esc 轮询防双重取消。 */
static NSTimer *g_esc_timer = nil;
static BOOL g_esc_prev_down = NO;
static BOOL g_esc_handled = NO; /* 本次按下已处理，松开才清 */
static BOOL g_esc_in_exit = NO;

/* OCR 引擎自重启守卫：截图操作进行中不重启（贴图/面板不算） */
bool bs_app_capture_active(void) {
    return g_delay_timer != nil || g_follow_active || g_long_running ||
           bs_overlay_is_open() ||
           (g_annotate && g_annotate.window.isVisible);
}
static BOOL bs_esc_any_state(void) {
    return g_delay_timer != nil || g_follow_active || g_long_running ||
           bs_overlay_is_open() ||
           (g_annotate && g_annotate.window.isVisible) ||
           (g_permission_window && g_permission_window.isVisible) ||
           bs_settings_is_visible() ||
           (g_panel && g_panel.isVisible) ||
           bs_pin_count() > 0;
}
static void bs_esc_refresh_timer(void) {
    if (bs_esc_any_state()) {
        if (!g_esc_timer) {
            /* 状态打开时 Esc 若已按住，不立即退出：要求松开再按 */
            g_esc_prev_down = bs_app_escape_down();
            g_esc_handled = g_esc_prev_down;
            g_esc_timer = [NSTimer
                timerWithTimeInterval:0.03 repeats:YES
                block:^(NSTimer *timer) { (void)timer; bs_esc_poll(); }];
            g_esc_timer.tolerance = 0.005;
            [[NSRunLoop mainRunLoop] addTimer:g_esc_timer
                                      forMode:NSRunLoopCommonModes];
        }
    } else if (g_esc_timer) {
        [g_esc_timer invalidate];
        g_esc_timer = nil;
    }
}
void bs_esc_state_changed(void) { bs_esc_refresh_timer(); }

/* 真正退最上层一个状态，日志 esc_exit state=<...>。 */
static BOOL bs_esc_exit_internal(const char *source) {
    if (g_esc_in_exit) return YES;
    g_esc_in_exit = YES;
    BOOL did = YES;
    if (g_delay_timer) {
        bs_log_ns([NSString stringWithFormat:
            @"esc_exit state=delayed_capture source=%s remaining=%d",
            source, g_delay_remaining]);
        bs_delayed_capture_cancel("esc", YES);
    } else if (g_follow_active || g_long_running) {
        bs_log_ns([NSString stringWithFormat:
            @"esc_exit state=follow source=%s detail=%s auto=%d "
            @"follow_active=%d",
            source,
            g_follow_auto_running ? "auto_stop"
                : (g_follow_active ? "manual_cancel" : "long_cancel"),
            g_follow_auto_running, g_follow_active]);
        g_cancel_flag = 1; /* Blood 循环读到收尾：follow_hide+复位 */
    } else if (bs_overlay_is_open()) {
        bs_log_ns([NSString stringWithFormat:
            @"esc_exit state=overlay source=%s selection=%d",
            source, bs_overlay_has_selection()]);
        bs_overlay_close();
        bs_enqueue(2, BS_OVERLAY_CANCEL, (BSRect){0,0,0,0}, 0, 1);
    } else if (g_annotate && g_annotate.window.isVisible) {
        bs_log_ns([NSString stringWithFormat:
            @"esc_exit state=annotate source=%s detail=%s",
            source, g_annotate.textField ? "text_editing" : "window"]);
        [g_annotate finishWithExit:3]; /* 内含还原文字编辑+入队6 */
    } else if (g_permission_window && g_permission_window.isVisible) {
        bs_log_ns([NSString stringWithFormat:
            @"esc_exit state=permission source=%s kind=%@",
            source, bs_permission_name(g_permission_kind)]);
        bs_permission_destroy_window();
    } else if (bs_settings_is_visible()) {
        int rc = bs_settings_esc();
        bs_log_ns([NSString stringWithFormat:
            @"esc_exit state=settings source=%s detail=%s",
            source, rc == 1 ? "recording_cancelled" : "closed"]);
        did = rc != 0;
    } else if (g_panel && g_panel.isVisible) {
        bs_log_ns([NSString stringWithFormat:
            @"esc_exit state=panel source=%s", source]);
        bs_destroy_panel();
    } else if (bs_pin_count() > 0) {
        int id = bs_pin_close_topmost();
        bs_log_ns([NSString stringWithFormat:
            @"esc_exit state=pin source=%s pin_id=%d remaining=%d",
            source, id, bs_pin_count()]);
        did = id != 0;
    } else {
        did = NO;
    }
    g_esc_in_exit = NO;
    bs_esc_refresh_timer(); /* 还有下层状态则轮询继续，闩锁防连环 */
    return did;
}
static BOOL bs_esc_modifiers_down(void) {
    CGEventFlags f = CGEventSourceFlagsState(
        kCGEventSourceStateCombinedSessionState);
    return (f & (kCGEventFlagMaskCommand | kCGEventFlagMaskAlternate |
                 kCGEventFlagMaskControl | kCGEventFlagMaskShift)) != 0;
}
bool bs_esc_exit_topmost(const char *source) {
    if (g_esc_handled) return true; /* 同一次按下双到/自动重复 */
    g_esc_handled = YES;
    g_esc_prev_down = YES;
    if (g_menu_open || NSApp.modalWindow) {
        /* Esc 归菜单/modal sheet 本身，不抢退下层状态 */
        bs_log_ns(@"esc ignored reason=menu_or_modal");
        return true;
    }
    if (bs_esc_modifiers_down()) {
        bs_log_ns(@"esc ignored reason=modifiers");
        return true;
    }
    BOOL did = bs_esc_exit_internal(source);
    if (!did) { /* 无状态：不留闩锁，下一次 Esc 照常 */
        g_esc_handled = NO;
        g_esc_prev_down = bs_app_escape_down();
    }
    return did;
}
bool bs_esc_simulate_press(void) {
    g_esc_handled = NO;
    g_esc_prev_down = NO;
    BOOL did = bs_esc_exit_internal("url-sim");
    if (!did) bs_log_ns(@"esc_exit state=none source=url-sim");
    g_esc_handled = bs_app_escape_down();
    g_esc_prev_down = g_esc_handled;
    return did;
}
void bs_esc_poll(void) {
    bs_esc_refresh_timer();
    BOOL down = bs_app_escape_down();
    if (!down) {
        g_esc_prev_down = NO;
        g_esc_handled = NO;
        return;
    }
    if (g_esc_prev_down || g_esc_handled) {
        g_esc_prev_down = YES; /* 按住不连发 */
        return;
    }
    g_esc_prev_down = YES;
    if (!bs_esc_any_state()) return;
    g_esc_handled = YES;
    if (g_menu_open || NSApp.modalWindow) {
        bs_log_ns(@"esc ignored reason=menu_or_modal");
        return;
    }
    if (bs_esc_modifiers_down()) {
        bs_log_ns(@"esc ignored reason=modifiers");
        return;
    }
    bs_esc_exit_internal("poll");
}

/* ================= 自验证据（离屏，不抢前台、不触发 TCC） ================= */
/* 自动脱敏证据底图: 假敏感串 8 处 + 普通数字行(不应命中)。
   全部为公开测试形态假数据, 非真实个人信息。 */
static NSData *bs_redact_test_png(void) {
    int w = 1100, h = 620;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef cg = CGBitmapContextCreate(NULL, w, h, 8, w * 4, cs,
        (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(cs);
    if (!cg) return nil;
    CGContextSetRGBFillColor(cg, 1, 1, 1, 1);
    CGContextFillRect(cg, CGRectMake(0, 0, w, h));
    NSArray<NSString *> *lines = @[
        @"Email: zhang.san@example.com",
        @"Phone: 13800138000   Backup: 139 1234 5678",
        @"Card: 6222 0212 3456 7894",
        @"ID: 110101199003071233",
        @"Server: 192.168.1.100",
        @"Key: sk-abc123XYZ456def789GHI012jkl345",
        @"AWS: AKIAIOSFODNN7EXAMPLE",
        @"Order: 2026123100012345   Amount: 12345.67",
        @"Date: 2026-12-31   Version: 10.0.26   Count: 987654",
        @"BadCard: 4111111111111112   Tel2: 12345678901",
    ];
    CTFontRef font = CTFontCreateWithName(CFSTR("Helvetica"), 30, NULL);
    CGColorRef black = CGColorCreateGenericRGB(0, 0, 0, 1);
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSAttributedString *as = [[NSAttributedString alloc]
            initWithString:lines[i] attributes:@{
                (__bridge NSString *)kCTFontAttributeName:
                    (__bridge id)font,
                (__bridge NSString *)kCTForegroundColorAttributeName:
                    (__bridge id)black,
            }];
        CTLineRef line = CTLineCreateWithAttributedString(
            (__bridge CFAttributedStringRef)as);
        CGContextSetTextPosition(cg, 40, h - 70 - (CGFloat)i * 56);
        CTLineDraw(line, cg);
        CFRelease(line);
    }
    CFRelease(font);
    CGColorRelease(black);
    CGImageRef img = CGBitmapContextCreateImage(cg);
    CGContextRelease(cg);
    if (!img) return nil;
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:img];
    CGImageRelease(img);
    return [rep representationUsingType:NSBitmapImageFileTypePNG
                             properties:@{}];
}
static NSData *bs_synthetic_png(void) {
    int w = 900, h = 560;
    uint8_t *px = malloc((size_t)w * h * 4);
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            uint8_t *p = px + ((size_t)y * w + x) * 4;
            p[0] = 240; p[1] = 244; p[2] = 248; p[3] = 255;
            if (y < 64) { p[0] = 28; p[1] = 78; p[2] = 160; }
            if (x > 60 && x < 840 && y > 110 && (y % 56) < 22) {
                p[0] = 70; p[1] = 80; p[2] = 95;
            }
        }
    uint64_t cap = (uint64_t)w * h * 4 + 65536;
    uint8_t *buf = malloc(cap);
    uint64_t n = bs_app_png_from_rgba(px, (uint64_t)w * h * 4, w, h, buf, cap);
    free(px);
    NSData *d = n ? [NSData dataWithBytes:buf length:n] : nil;
    free(buf);
    return d;
}
static bool bs_render_view_png(NSView *view, NSString *path) {
    NSBitmapImageRep *rep =
        [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    if (!rep) return false;
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:rep];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG
                                    properties:@{}];
    return png && [png writeToFile:path atomically:YES];
}
/* 深浅两档证据：指定外观 + 实色窗底渲染，核按钮对比度。 */
static bool bs_render_view_png_dark(NSView *view, NSString *path, BOOL dark) {
    view.appearance = [NSAppearance appearanceNamed:
        dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
    view.wantsLayer = YES;
    CGColorRef oldBg = view.layer.backgroundColor;
    view.layer.backgroundColor = dark
        ? [NSColor colorWithSRGBRed:30/255.0 green:30/255.0 blue:32/255.0 alpha:1].CGColor
        : [NSColor colorWithSRGBRed:236/255.0 green:236/255.0 blue:238/255.0 alpha:1].CGColor;
    [view layoutSubtreeIfNeeded];
    [view displayIfNeeded];
    bool ok = bs_render_view_png(view, path);
    view.layer.backgroundColor = oldBg;
    view.appearance = nil;
    return ok;
}
/* 跟拍态离屏证据：忙碌底图 + 选区内容 + 边框（选区外）+ 工具条。
   深色档同时展示滚太快红字提示态。不计入 selftest mask。 */
static bool bs_follow_render_evidence(NSString *path, BOOL dark) {
    NSView *root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 760, 540)];
    /* 忙碌底图：彩色块证明边框/工具条实色不透底 */
    NSArray<NSColor *> *cols = @[
        [NSColor colorWithSRGBRed:0.85 green:0.35 blue:0.3 alpha:1],
        [NSColor colorWithSRGBRed:0.2 green:0.55 blue:0.85 alpha:1],
        [NSColor colorWithSRGBRed:0.3 green:0.75 blue:0.45 alpha:1],
        [NSColor colorWithSRGBRed:0.9 green:0.7 blue:0.2 alpha:1]];
    for (int i = 0; i < 8; i++) {
        NSView *blk = [[NSView alloc] initWithFrame:
            NSMakeRect((i % 4) * 190, (i / 4) * 270, 190, 270)];
        blk.wantsLayer = YES;
        blk.layer.backgroundColor = cols[i % 4].CGColor;
        [root addSubview:blk];
    }
    /* 选区内容（模拟长网页） */
    NSRect sel = NSMakeRect(90, 150, 580, 300);
    NSView *content = [[NSView alloc] initWithFrame:sel];
    content.wantsLayer = YES;
    content.layer.backgroundColor = (dark
        ? [NSColor colorWithSRGBRed:0.13 green:0.13 blue:0.15 alpha:1]
        : [NSColor whiteColor]).CGColor;
    [root addSubview:content];
    for (int i = 0; i < 9; i++) {
        NSTextField *line = [NSTextField labelWithString:
            [NSString stringWithFormat:BS_L(
                @"长网页内容行 %d — 在选区内滚动，新内容从底部进入拼接",
                @"Long page line %d - scroll in the region, new content stitches in at the bottom"),
                i + 1]];
        line.font = [NSFont systemFontOfSize:15];
        line.textColor = dark ? [NSColor whiteColor] : [NSColor blackColor];
        line.frame = NSMakeRect(24, 300 - 44 - i * 32, 540, 22);
        [content addSubview:line];
    }
    /* 边框（选区外扩 12）+ 工具条（选区下方） */
    BSFollowBorderView *border = [[BSFollowBorderView alloc]
        initWithFrame:NSInsetRect(sel, -12, -12)];
    [root addSubview:border];
    NSView *bar = bs_build_follow_bar(NO);
    bar.frame = NSMakeRect(NSMidX(sel) - bs_follow_bar_w() / 2,
                           NSMinY(sel) - BS_FOLLOW_BAR_H - 8,
                           bs_follow_bar_w(), BS_FOLLOW_BAR_H);
    [root addSubview:bar];
    NSTextField *height = (NSTextField *)[bar viewWithTag:101];
    if (height) height.stringValue =
        BS_L(@"已拼 2480px", @"Stitched 2480px");
    NSTextField *hint = (NSTextField *)[bar viewWithTag:102];
    if (hint && dark) {
        hint.stringValue = BS_L(@"滚太快，请向上滚回一点再慢滚",
            @"Too fast - scroll back a little, then go slower");
        hint.textColor = [NSColor colorWithSRGBRed:0.85 green:0.15
                                              blue:0.1 alpha:1];
        hint.font = [NSFont systemFontOfSize:12
                                      weight:NSFontWeightSemibold];
    }
    NSTextField *title = [NSTextField labelWithString:dark
        ? BS_L(@"滚动截屏跟拍态（深色，滚太快红字提示）",
               @"Scroll capture follow mode (dark, too-fast warning)")
        : BS_L(@"滚动截屏跟拍态（浅色）：边框在选区外，工具条贴选区下方",
               @"Scroll capture follow mode (light): frame outside region, toolbar below")];
    title.font = [NSFont boldSystemFontOfSize:16];
    title.textColor = [NSColor whiteColor];
    title.frame = NSMakeRect(24, 540 - 40, 700, 26);
    [root addSubview:title];
    return bs_render_view_png_dark(root, path, dark);
}
int bs_app_selftest_evidence(const uint8_t *dir, size_t dir_len) {
    @autoreleasepool {
        NSString *dirPath = [[NSString alloc] initWithBytes:dir length:dir_len
            encoding:NSUTF8StringEncoding];
        [[NSFileManager defaultManager] createDirectoryAtPath:dirPath
            withIntermediateDirectories:YES attributes:nil error:nil];
        int mask = 0;
        if (g_status_item && g_status_item.button) mask |= 1;
        char cfg[1024];
        bs_default_config_path(cfg, sizeof cfg);
        /* 配置文件：不存在则写一份默认（与首次运行落盘行为一致） */
        if (![[NSFileManager defaultManager]
                fileExistsAtPath:[NSString stringWithUTF8String:cfg]])
            bs_hotkeys_save_config(cfg, &g_table);
        if ([[NSFileManager defaultManager]
                fileExistsAtPath:[NSString stringWithUTF8String:cfg]])
            mask |= 2;
        /* 标注窗离屏证据：建窗不 show，cacheDisplay 全窗内容 */
        NSData *png = bs_synthetic_png();
        BSAnnotateController *ann =
            [[BSAnnotateController alloc] initWithPNG:png scale:2.0];
        if (ann) {
            NSView *annContent = ann.window.contentView;
            BOOL annOk = bs_render_view_png_dark(annContent,
                [dirPath stringByAppendingPathComponent:
                    @"annotate-window.png"], NO);
            annOk = bs_render_view_png_dark(annContent,
                [dirPath stringByAppendingPathComponent:
                    @"annotate-window-dark.png"], YES) && annOk;
            /* 标注工具条单独一张（content 最后一个子视图即工具栏） */
            NSView *bar = annContent.subviews.lastObject;
            if (bar) {
                annOk = bs_render_view_png_dark(bar,
                    [dirPath stringByAppendingPathComponent:
                        @"annotate-toolbar.png"], NO) && annOk;
                annOk = bs_render_view_png_dark(bar,
                    [dirPath stringByAppendingPathComponent:
                        @"annotate-toolbar-dark.png"], YES) && annOk;
            }
            if (annOk) mask |= 4;
            /* 矩形+椭圆同图证据（不计入 mask）: 先画两件渲染产物,
               再撤销两件恢复干净底图给文字编辑证据 */
            [ann evidenceSetupRectEllipse];
            NSData *re = [ann finalPNG];
            if (re) [re writeToFile:
                [dirPath stringByAppendingPathComponent:
                    @"annotate-rect-ellipse.png"] atomically:YES];
            [ann evidenceUndoRectEllipse];
            /* 文字编辑态 + 编辑后产物证据（不计入 mask） */
            [ann evidenceSetupTextEdit];
            bs_render_view_png_dark(annContent,
                [dirPath stringByAppendingPathComponent:
                    @"annotate-text-edit.png"], NO);
            [ann evidenceCommitTextEdit];
            [ann evidenceNewTextViaClick];
            NSData *edited = [ann finalPNG];
            if (edited) [edited writeToFile:
                [dirPath stringByAppendingPathComponent:
                    @"annotate-text-edited.png"] atomically:YES];
        }
        /* 自动脱敏证据（借鉴批B, 不计入 mask）: 假敏感串底图 ->
           真实扫描整批马赛克 -> 产物图 + 整窗图(按钮可见) */
        {
            BSAnnotateController *ann2 = [[BSAnnotateController alloc]
                initWithPNG:bs_redact_test_png() scale:1.0];
            if (ann2) {
                NSString *summary = [ann2 evidenceAutoRedact];
                bs_log_ns([NSString stringWithFormat:
                    @"selftest %@", summary]);
                NSData *redacted = [ann2 finalPNG];
                if (redacted) [redacted writeToFile:
                    [dirPath stringByAppendingPathComponent:
                        @"annotate-auto-redact.png"] atomically:YES];
                bs_render_view_png_dark(ann2.window.contentView,
                    [dirPath stringByAppendingPathComponent:
                        @"annotate-auto-redact-window.png"], NO);
            }
        }
        /* 设置窗离屏证据（深浅两档） */
        NSString *settingsPath = [dirPath stringByAppendingPathComponent:
            @"settings-window.png"];
        NSString *settingsDarkPath = [dirPath stringByAppendingPathComponent:
            @"settings-window-dark.png"];
        if (bs_settings_render_evidence_dark(settingsPath.UTF8String,
                &g_table, (void *)bs_on_hotkey, NULL, false) &&
            bs_settings_render_evidence_dark(settingsDarkPath.UTF8String,
                &g_table, (void *)bs_on_hotkey, NULL, true))
            mask |= 8;
        /* 操作面板离屏证据：建窗不 show，五按钮齐才置位（深浅两档） */
        if (!g_panel) bs_build_panel();
        if (g_panel && g_panel_buttons.count == 6 &&
            bs_render_view_png_dark(g_panel.contentView,
                [dirPath stringByAppendingPathComponent:
                    @"panel-window.png"], NO) &&
            bs_render_view_png_dark(g_panel.contentView,
                [dirPath stringByAppendingPathComponent:
                    @"panel-window-dark.png"], YES))
            mask |= 16;
        /* 框选工具条离屏证据（忙碌底图，深浅两档；不计入 mask） */
        bs_overlay_render_evidence(
            [dirPath stringByAppendingPathComponent:
                @"overlay-toolbar.png"].UTF8String, false);
        bs_overlay_render_evidence(
            [dirPath stringByAppendingPathComponent:
                @"overlay-toolbar-dark.png"].UTF8String, true);
        /* 跟拍态边框+工具条离屏证据（深浅两档；不计入 mask） */
        bs_follow_render_evidence(
            [dirPath stringByAppendingPathComponent:
                @"follow-toolbar.png"], NO);
        bs_follow_render_evidence(
            [dirPath stringByAppendingPathComponent:
                @"follow-toolbar-dark.png"], YES);
        /* 保存格式/默认动作/标注默认离线核查（不改用户 config）：
           合成图按 png/jpg 各写一份进证据目录核文件头。 */
        {
            char out[1024];
            BOOL jpgOk = bs_save_selftest_format(
                png.bytes, png.length, dirPath.UTF8String, true,
                out, sizeof out);
            BOOL pngOk = bs_save_selftest_format(
                png.bytes, png.length, dirPath.UTF8String, false,
                out, sizeof out);
            int ci = 0, wi = 1; bool filled = false;
            bs_annotate_defaults(&ci, &wi, &filled);
            bs_log_ns([NSString stringWithFormat:
                @"selftest settings lang=%@ default_action=%d "
                @"annotate_color=%d annotate_width=%d annotate_filled=%d "
                @"save_jpg_ok=%d save_png_ok=%d",
                bs_lang_is_zh() ? @"zh" : @"en",
                bs_default_overlay_action(), ci, wi, filled,
                jpgOk, pngOk]);
        }
        /* 日志写失败注入（0.3.10 崩溃修复）：/dev/full 写必失败
           ENOSPC，旧 writeData 在此抛异常崩 app；新路径须返回 NO
           且进程存活。正常临时文件追加须成功。不计入 mask。 */
        {
            BOOL fullOk = bs_append_line_to_file(@"/dev/full",
                                                 @"injected\n");
            NSString *tmpLog = [dirPath stringByAppendingPathComponent:
                @"log-append-test.log"];
            BOOL tmpOk = bs_append_line_to_file(tmpLog, @"line1\n") &&
                         bs_append_line_to_file(tmpLog, @"line2\n");
            bs_log_ns([NSString stringWithFormat:
                @"selftest log_write_failure_injected dev_full_ok=%d "
                @"tmp_append_ok=%d survived=1", fullOk, tmpOk]);
        }
        int tcc = bs_app_permission_status();
        bs_log_ns([NSString stringWithFormat:
            @"selftest tcc screen_recording=%d accessibility=%d",
            tcc & 1, (tcc >> 1) & 1]);
        bs_log_ns([NSString stringWithFormat:
            @"selftest evidence mask=%d dir=%@", mask, dirPath]);
        return mask;
    }
}
