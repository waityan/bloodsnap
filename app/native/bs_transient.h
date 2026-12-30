/* bs_transient.h — 临时窗登记与抓屏过滤（ObjC 内部头，不进 C ABI）。
 *
 * 2026-12-30 用户报「操作面板，我截图不了」：旧抓屏把本 app 全部窗口
 * 都放进 SCContentFilter excludingWindows，面板/设置/标注/贴图全被
 * 挖掉，截自己面板产物里没有面板。
 *
 * 新规矩：只排除「临时窗」——框选浮层（overlay）、toast、跟拍边框
 * （follow-border）、跟拍工具条（follow-toolbar）。它们是抓屏过程
 * 本身的 UI，进图即污染。操作面板/设置/标注/贴图/权限提示窗都是
 * 普通窗，必须能被截进图（权限窗同理保留：用户截它无妨，它盖住
 * 目标时与任何普通窗一样是画面的一部分，不特殊排除）。
 *
 * 识别方式：建窗/显示时 bs_transient_mark 登记 windowNumber -> role
 * （并写 window.identifier=bloodsnap.transient.<role> 供排查），抓屏
 * 时按 SCWindow.windowID == NSWindow.windowNumber 对照排除。不靠
 * 标题匹配——标题有中英两版且会改文案，windowNumber 是硬对照。
 * 关闭/销毁临时窗时 bs_transient_unmark，防 windowNumber 被新窗复用
 * 后误排除；抓屏快照时还会剔除已不在 NSApp.windows 里的陈旧登记。
 *
 * 实现在 bs_shim.m；bs_app.m（跟拍/toast 建窗、长截图清场豁免）与
 * ScrollCaptureShim.m（跟拍抓帧 filter）共用本头。
 */
#ifndef BS_TRANSIENT_H
#define BS_TRANSIENT_H

#import <AppKit/AppKit.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

/* 登记/注销临时窗。role 为短英文名：overlay/toast/follow-border/
   follow-toolbar。须在主线程调用（建窗处都在主线程）。 */
void bs_transient_mark(NSWindow *window, NSString *role);
void bs_transient_unmark(NSWindow *window);
/* 该窗是否已登记为临时窗。 */
BOOL bs_transient_is_marked(NSWindow *window);
/* 该窗登记的 role，未登记返回 nil（长截图清场只豁免跟拍窗用，
   toast 仍隐藏防吃滚动事件，不再靠中英标题识别）。 */
NSString *bs_transient_role(NSWindow *window);

/* 抓屏前在调用线程取登记快照（windowNumber -> role），剔除陈旧项。
   SCShareableContent 回调在任意队列，filter 构建只读快照不碰登记表。 */
NSDictionary<NSNumber *, NSString *> *bs_transient_snapshot(void);

/* 按快照构建只排除临时窗的 filter，并记一行日志：
   capture filter context=<ctx> excluded=[overlay,toast] kept_own=2
       kept=[BloodSnap 操作面板,...]
   kept_own = 本 app 在 content.windows 中未被排除的窗口数（面板等
   普通窗应在此列）。logEveryTime=NO 时同一行内容只记一次（滚动
   抓帧高频调用防刷日志；排除/保留集合变化时自动再记）。 */
SCContentFilter *bs_capture_filter(SCShareableContent *content,
                                   SCDisplay *display,
                                   NSDictionary<NSNumber *, NSString *> *snapshot,
                                   NSString *context, BOOL logEveryTime);

#endif /* BS_TRANSIENT_H */
