/* bs_app.h — BloodSnap 集成层 C ABI（Blood 主程序调用）。
 *
 * 架构：Blood 主程序跑事件循环，ObjC 侧（菜单栏/Carbon 热键/框选浮层/
 * 抓图回调/标注窗）只往事件队列投递事件，Blood 用 bs_app_wait_event
 * 取事件后分发到各模块（贴图/OCR/拼接在 Blood 侧编排，标注窗 UI 在
 * 本层用 annotate C 核心）。避免 C 回调进 Blood。
 *
 * 事件码：
 *   1 HOTKEY   a=动作 id（BS_ACTION_*）
 *   2 OVERLAY  a=BS_OVERLAY_*，rect/display/scale 有效
 *   3 PNG_READY 抓图 PNG 已入 stash，bs_app_take_png 取走
 *   4 PNG_ERROR a=1，错误文本已记日志
 *   5 MENU     a=动作 id 0..4 / 5 设置 / 6 退出 / 7 关闭全部贴图 / 8 关于
 *   6 ANNOTATE_CLOSED a=出口（0 复制 1 保存 2 贴图 3 取消）
 *   7 SETTINGS_CLOSED（预留）
 *   8 URL_RECT a=动作*16+purpose（1复制2保存3贴图4标注5OCR；
 *     滚动截屏 action=4 时 purpose 1=自动（默认）2=手动跟拍，
 *     由 URL &mode=manual 决定），
 *     rect/display/scale 有效（显示器内点坐标，已由全局点坐标换算）
 */
#ifndef BS_APP_H
#define BS_APP_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif

/* 初始化 NSApplication(accessory,无 Dock 图标)+菜单栏+读配置+注册五热键。
   返回注册成功个数 0..5，-1 失败。日志写 ~/Library/Logs/BloodSnap.log。 */
int bs_app_init(void);
/* 第 action 个热键注册 OSStatus（0 成功）。 */
int bs_app_hotkey_status(int action);
/* 配置文件路径写入 buf，返回长度。 */
int bs_app_config_path(char *buf, size_t buf_len);

/* 阻塞泵 runloop 直到有事件。返回事件码，参数经 out 指针回填。 */
int bs_app_wait_event(int32_t *a, double *x, double *y, double *w, double *h,
                      uint32_t *display_id, double *scale);

/* 弹框选浮层（结果以 OVERLAY 事件回来）。mode: 0 普通 / 1 OCR 直达
   （回车直接识别）/ 2 滚动截屏直达（回车进跟拍）。已开返回 false。 */
bool bs_app_show_overlay(int32_t mode);
/* 抓图（结果以 PNG_READY/PNG_ERROR 事件回来）。 */
void bs_app_capture_rect(uint32_t display_id, double x, double y, double w,
                         double h, double scale);
void bs_app_capture_fullscreen(void);
/* 取走 stash 的 PNG：先 bs_app_png_len，再拷入 buf。取走后清空。 */
uint64_t bs_app_png_len(void);
uint64_t bs_app_take_png(uint8_t *buf, uint64_t cap);

/* 打开标注窗（PNG 字节 + 截图 scale）。出口在本层完成复制/保存/贴图，
   关闭后投递 ANNOTATE_CLOSED。已开返回 false。 */
bool bs_app_annotate(const uint8_t *png, size_t png_len, double scale);
/* 快捷键设置窗（capture 模块实现，改键自动重注册+落盘+菜单文案同步）。 */
void bs_app_show_settings(void);
/* 操作面板五按钮窗（GUI 触发面，点击与热键同一动作入口）。 */
void bs_app_show_panel(void);
/* TCC 只读自查（不弹窗）：bit0 屏幕录制 bit1 辅助功能。 */
int bs_app_permission_status(void);
/* 主动请求权限（用户令 2026-12-30「遇到没权限，就请求」）：
   kind=1 屏幕录制 CGRequestScreenCaptureAccess，kind=2 辅助功能
   AXIsProcessTrustedWithOptions(prompt=true)；无权限时另弹自家
   实色提示窗（打开系统设置直达对应隐私页/重启 BloodSnap/稍后）。
   已授权返回 true；未授权已请求并提示、返回 false，调用方中止本次
   动作不静默失败。提示窗同运行节流：已显示只置前，关闭后动作
   触发可再提示；系统请求弹窗 30 秒内不重复发。 */
bool bs_app_request_permission(int kind);
/* 浮层提示（OCR 结果预览等），自动消失。 */
void bs_app_toast(const uint8_t *utf8, size_t len);
/* 写一行日志（时间戳自动加）。 */
void bs_app_log(const uint8_t *utf8, size_t len);
/* RGBA -> PNG 字节写入 buf，返回长度，0 失败。buf 需足够大（w*h*4+65536）。 */
uint64_t bs_app_png_from_rgba(const uint8_t *px, uint64_t px_len, int32_t w,
                              int32_t h, uint8_t *buf, uint64_t cap);
/* 显示器全局原点（左上原点点坐标，长截图 scs_create 坐标换算用）。 */
void bs_app_display_origin(uint32_t display_id, double *x, double *y);
/* Esc 是否正被按下（长截图循环取消轮询，无需 runloop）。 */
bool bs_app_escape_down(void);
/* 非阻塞泵一轮事件队列（长截图循环内让 URL cancel 能送达）。 */
void bs_app_pump_events(void);
/* 长截图运行标记 + URL cancel 标志（begin 清标志，cancel_requested 读后清）。 */
void bs_app_long_begin(void);
void bs_app_long_end(void);
/* 长截图前清场：隐藏本 app 全部可见窗（操作面板/标注/设置/贴图/toast，
   它们是 floating 层，会盖住 rect 中心把滚动事件吃掉、也会进抓帧）。
   rect 为全局左上原点点坐标。置前真解：CGWindowList 找 rect 中心点下
   最上层非本 app 普通窗，取 owner PID 激活该 app（deactivate 本 app
   不够——URL 触发时 open 激活本 app 后 deactivate 前台仍记本 app，
   2026-12-30 00:42 实测 front_ok=0 必拦），轮询 frontmost 至多 800ms
   核实（日志 target_app/target_pid/frontmost_before/after/front_ok）。
   返回隐藏窗数；激活失败且 exempt_url_rect=0（热键/面板/菜单路径）
   返回 -1 主程序中止提示先点击目标窗口；exempt_url_rect=1（URL 带
   rect 触发）豁免继续（日志 front_gate=exempt-url，滚动事件按光标下
   窗口路由，warp 到 rect 中心后落点仍是目标窗）。
   restore 逐窗恢复显示（幂等，long_end 也会兜底恢复）。 */
int bs_app_long_prepare(double x, double y, double w, double h,
                        int exempt_url_rect);
int bs_app_long_restore(void);
bool bs_app_cancel_requested(void);
/* 睡眠毫秒（长截图等滚动停稳）。 */
void bs_app_sleep_ms(int32_t ms);
int64_t bs_app_now_ms(void); /* 单调毫秒,轮询计时 */
/* 任意键是否正被按下（跟拍态回车=完成复制/Esc=取消轮询，keycode 为
   Carbon 虚拟键码：Return=36 Esc=53；目标 app 前台时也能读）。 */
bool bs_app_key_down(int32_t keycode);

/* ===== 滚动截屏手动跟拍 UI（2026-12-30 用户定交互） =====
   边框窗：2pt 青绿描边+四角标画在 rect 外侧（不进抓帧），
   ignoresMouseEvents。工具条窗贴选区下方（放不下贴上方）：
   [完成][取消][已拼 Npx][自动滚动]，完成切出口行
   [复制][保存][贴图][标注][返回]。两窗均为 nonactivating floating，
   目标 app 保持前台、不抢鼠标。rect 为全局左上原点点坐标。 */
void bs_app_follow_show(double x, double y, double w, double h);
/* 仅登记抓帧 rect 供 toast 避让（URL 自动模式无跟拍 UI 时用，
   toast 不得盖住 rect 进抓帧）；bs_app_follow_hide 清除。 */
void bs_app_avoid_rect(double x, double y, double w, double h);
void bs_app_follow_hide(void);
/* 已拼高度实时更新（px，高水位不回退由主程序保证）。 */
void bs_app_follow_update(int32_t height_px);
/* 工具条提示行：is_warn 时红字（如滚太快提示），否则灰字引导。 */
void bs_app_follow_hint(const uint8_t *utf8, size_t len, bool is_warn);
/* 自动滚动运行态：按钮文案 自动滚动<->停止自动。 */
void bs_app_follow_set_auto(bool running);
/* 取走工具条动作（读后清）：0 无 1 完成复制 2 取消 3 自动滚动开关
   4 保存 5 贴图 6 标注。（完成/返回切行在本层处理，不上报。） */
int bs_app_follow_poll(void);

/* debug 帧转储开关：config.json "debug_dump_frames":true 或环境变量
   BLOODSNAP_DEBUG_DUMP_FRAMES=1（环境变量优先），默认关。 */
bool bs_app_debug_dump_enabled(void);
/* 逐帧 PNG 落 ~/Library/Logs/BloodSnap-frames/frame-%04d.png，
   并往同目录 matched.log 追加一行 seq+note（matched/shift 等）。 */
void bs_app_dump_frame(const uint8_t *px, uint64_t px_len, int32_t w,
                       int32_t h, int32_t seq, const uint8_t *note,
                       size_t note_len);
/* 自验：离屏渲染标注窗+设置窗证据 PNG 到 dir，核菜单栏项与配置文件。
   返回位掩码：1 菜单栏项在 2 配置文件在 4 标注证据成 8 设置证据成
   16 操作面板证据成。 */
int bs_app_selftest_evidence(const uint8_t *dir, size_t dir_len);

#ifdef __cplusplus
}
#endif
#endif
/* bs_shim.m 集成补丁：离屏渲染设置窗（不激活不置前）。 */
struct BSHotkeyTableFwd;
bool bs_settings_render_evidence(const char *path, void *table,
                                 void *hotkey_cb, void *hotkey_ctx);
bool bs_settings_render_evidence_dark(const char *path, void *table,
                                      void *hotkey_cb, void *hotkey_ctx,
                                      bool dark);
bool bs_overlay_render_evidence(const char *path, bool dark);
