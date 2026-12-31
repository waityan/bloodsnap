/* bs_capture.h — Blood 小截图工具「截图外壳」模块 C ABI。
 *
 * 分层:
 *   纯逻辑(无 AppKit 依赖,VM/Mac 均可测): 选区几何 + 快捷键表/冲突/序列化
 *   ObjC shim(bs_shim.m): Carbon 全局快捷键、框选浮层、ScreenCaptureKit 抓图、
 *                          剪贴板/保存、快捷键录制设置窗、配置落盘
 * Blood 侧经 extern service 调本头文件符号(见 blood/capture.blood)。
 *
 * 坐标约定(全模块统一):
 *   选区矩形 = 所在显示器内的「点(point)」坐标,左上原点,y 向下
 *              (与 CGDisplayBounds / ScreenCaptureKit sourceRect 一致)。
 *   AppKit 全局坐标(左下原点)只在 shim 内部出现,出 shim 前已转换。
 *   像素矩形 = 点矩形 * backingScaleFactor,向外取整(不裁掉边缘像素)。
 */
#ifndef BS_CAPTURE_H
#define BS_CAPTURE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ================= 选区几何(纯逻辑) ================= */

typedef struct { double x, y; } BSPoint;
typedef struct { double x, y, w, h; } BSRect;          /* 点,左上原点 */
typedef struct { int32_t x, y, w, h; } BSIntRect;      /* 像素 */

/* 微调手柄:0..7 顺时针 NW,N,NE,E,SE,S,SW,W;BS_HANDLE_MOVE=框内拖动 */
enum {
    BS_HANDLE_NW = 0, BS_HANDLE_N, BS_HANDLE_NE, BS_HANDLE_E,
    BS_HANDLE_SE, BS_HANDLE_S, BS_HANDLE_SW, BS_HANDLE_W,
    BS_HANDLE_MOVE = 8, BS_HANDLE_NONE = -1
};

/* 两对角点 -> 规范矩形(w/h 非负) */
BSRect bs_rect_normalize(double x1, double y1, double x2, double y2);
/* 钳制进 bounds:先缩尺寸再移位置,结果必在 bounds 内;min_size 为最小边长(点) */
BSRect bs_rect_clamp(BSRect r, BSRect bounds, double min_size);
/* 整体移动并钳制(尺寸不变) */
BSRect bs_rect_move(BSRect r, double dx, double dy, BSRect bounds);
/* 方向键微移 = bs_rect_move 的语义别名(步长由调用方定,普通 1 点/Shift 10 点) */
BSRect bs_rect_nudge(BSRect r, double dx, double dy, BSRect bounds);
/* 拖手柄改尺寸:对边固定,结果钳制进 bounds 且边长 >= min_size,不翻转 */
BSRect bs_rect_resize(BSRect r, int handle, double dx, double dy,
                      BSRect bounds, double min_size);
/* 点命中哪个手柄(tolerance 点);未命中手柄但在框内 -> BS_HANDLE_MOVE;框外 -> NONE */
int bs_hit_handle(BSRect r, BSPoint p, double tolerance);
bool bs_point_in_rect(BSRect r, BSPoint p);
bool bs_rect_is_valid(BSRect r); /* w>0 && h>0 且有限 */
/* 贴边吸附:在 targets 中找与 v 距离 <= threshold 的最近值。
   命中返回其下标且 *out_value=该目标值(精确贴边);未命中返回 -1
   且 *out_value=v。has_exclude 时跳过与 exclude 精确相等的目标
   (手柄微调时动边不吸自己的对边)。threshold<=0 视为禁用。 */
int bs_snap_nearest(double v, const double *targets, int count,
                    double threshold, double exclude, bool has_exclude,
                    double *out_value);
/* 点矩形 -> 像素矩形(scale=backingScaleFactor,向外取整) */
BSIntRect bs_rect_to_pixels(BSRect r, double scale);
/* AppKit 全局矩形(左下原点) -> 显示器内左上原点点矩形。
   display_frame_appkit 为该 NSScreen.frame。 */
BSRect bs_rect_appkit_to_display(BSRect r_appkit, BSRect display_frame_appkit);
/* 反向:显示器内左上原点 -> AppKit 全局 */
BSRect bs_rect_display_to_appkit(BSRect r, BSRect display_frame_appkit);

/* ================= 快捷键(纯逻辑) ================= */

/* 全局动作:集成岗把各模块动作挂到这张表上(见 README「注册新动作」) */
enum {
    BS_ACTION_CAPTURE_REGION = 0,   /* 框选截图 */
    BS_ACTION_CAPTURE_FULLSCREEN,   /* 全屏截图 */
    BS_ACTION_PIN_CLIPBOARD,        /* 贴图(剪贴板图片置顶) */
    BS_ACTION_OCR,                  /* OCR 取字 */
    BS_ACTION_LONG_CAPTURE,         /* 长截图 */
    BS_ACTION_COUNT
};

/* 修饰键位(本模块自有位,shim 内转 Carbon cmdKey/shiftKey/optionKey/controlKey) */
enum {
    BS_MOD_CMD   = 1u << 0,
    BS_MOD_SHIFT = 1u << 1,
    BS_MOD_OPT   = 1u << 2,
    BS_MOD_CTRL  = 1u << 3
};

typedef struct {
    uint32_t keycode;    /* macOS 虚拟键码(kVK_ANSI_*,与键盘布局无关的位置码) */
    uint32_t modifiers;  /* BS_MOD_* 位组合 */
} BSChord;

typedef struct { BSChord chords[BS_ACTION_COUNT]; } BSHotkeyTable;

/* 默认键位(避开系统占用,理由见 README/REPORT):
   框选 ⌃⌥A / 全屏 ⌃⌥S / 贴图 ⌃⌥V / OCR ⌃⌥T / 长截图 ⌃⌥L */
void bs_hotkeys_defaults(BSHotkeyTable *table);
void bs_hotkeys_reset_defaults(BSHotkeyTable *table); /* 恢复默认 = defaults */

bool bs_chord_equal(BSChord a, BSChord b);
/* 合法性:已知键码;字母/数字/标点须带至少一个修饰键;F1-F19 可裸键;
   Esc/Return/Tab/Space/Delete/方向键即使带修饰也拒绝(浮层内要用/系统占用)。
   返回 NULL=合法,否则静态原因串。 */
const char *bs_chord_validate(BSChord chord);
/* 与已知系统组合冲突 -> 静态描述串(如 "系统截图 ⌘⇧4");无冲突 -> NULL */
const char *bs_chord_system_conflict(BSChord chord);
/* 与表中其他动作冲突 -> 冲突动作 id;无 -> -1(不与自身比) */
int bs_hotkey_find_conflict(const BSHotkeyTable *table, int action, BSChord chord);

/* 设置某动作键位:成功 0;1=与本工具其他动作冲突;2=系统组合冲突;3=不合法。
   失败时表不修改(不静默覆盖),冲突细节用上面两个函数取。 */
int bs_hotkey_set(BSHotkeyTable *table, int action, BSChord chord);

/* 动作名(中文,设置界面用)/ 配置键名(英文,落盘用) */
const char *bs_action_name(int action);
const char *bs_action_config_key(int action);

/* 格式化:"ctrl+opt+a"(落盘/解析用) 与 "⌃⌥A"(界面显示用)。
   返回写入长度(不含 NUL),buf 不足返回 -1。 */
int bs_chord_format_ascii(BSChord chord, char *buf, size_t buf_len);
int bs_chord_format_display(BSChord chord, char *buf, size_t buf_len);
/* 解析 "ctrl+opt+a" / "cmd+shift+4" / "f1"(大小写不敏感,顺序任意)。
   成功 true。 */
bool bs_chord_parse(const char *text, BSChord *out);

/* 配置序列化(JSON):{"version":1,"hotkeys":{"capture_region":"ctrl+opt+a",...}}
   返回写入长度,buf 不足 -1。建议 buf >= 512。 */
int bs_hotkeys_serialize(const BSHotkeyTable *table, char *buf, size_t buf_len);
/* 解析配置:缺失动作保留 table 现值(调用前先 defaults);未知键忽略;
   不合法/系统冲突/内部冲突的条目不生效并计数。返回被拒绝条目数(0=全好),
   text 为 NULL/空返回 -1。 */
int bs_hotkeys_parse(const char *text, BSHotkeyTable *table);

/* ================= ObjC shim(bs_shim.m,仅 macOS) ================= */

#ifdef __APPLE__

/* 快捷键触发回调(主线程 runloop 上调用) */
typedef void (*BSHotkeyCallback)(int action, void *ctx);
/* 注册整表:逐动作 RegisterEventHotKey(Carbon,无需辅助功能/TCC 授权)。
   status_out[BS_ACTION_COUNT] 回填每动作 OSStatus(0=成功,
   -9878 eventHotKeyExistsErr=已被其他程序占用)。
   返回成功个数。重复调用先注销旧表(改键后重注册走此路)。 */
int bs_hotkeys_register_all(const BSHotkeyTable *table,
                            BSHotkeyCallback cb, void *ctx,
                            int32_t *status_out);
void bs_hotkeys_unregister_all(void);

/* 配置持久化:默认路径 ~/Library/Application Support/BloodSnap/config.json
   (目录不存在自动建)。load:文件不存在返回 1 且 table=默认;成功 0;
   有条目被拒绝返回拒绝数(>0,见 bs_hotkeys_parse);读失败 -1。 */
int bs_default_config_path(char *buf, size_t buf_len);
int bs_hotkeys_load_config(const char *path, BSHotkeyTable *table);
/* 落盘时保留配置里已有的 url_actions_enabled 等额外键,不冲掉安全门。 */
int bs_hotkeys_save_config(const char *path, const BSHotkeyTable *table);

/* URL 动作安全门:config.json 的 "url_actions_enabled" 布尔,默认关。
   enabled 每次调用都重读配置文件(改完不用重启);set 合并写回,
   保留 hotkeys 等已有键。成功 true。 */
bool bs_url_actions_enabled(void);
bool bs_url_actions_set_enabled(bool enabled);

/* 通用/标注设置（config.json 合并写回，旧 config 无键用默认值）：
   save_dir 字符串（默认 ~/Pictures/BloodSnap）、
   save_format "png"|"jpg"（JPG 质量 0.85）、
   default_action "copy"|"save"|"pin"（框选回车默认出口）、
   annotate_color_index 0..9 / annotate_width_index 0..4 /
   annotate_filled 布尔（标注窗打开时初始化）。 */
int bs_default_overlay_action(void); /* BS_OVERLAY_COPY/SAVE/PIN */
/* 延迟截图秒数（config delay_seconds，3|5|10，默认 3；延迟/系统截图共用） */
int bs_delay_seconds(void);
bool bs_delay_seconds_set(int seconds);
void bs_annotate_defaults(int *color_index, int *width_index, bool *filled);
/* 自验：把 PNG 字节按指定格式写进 dir 并核文件头（jpg=FFD8）。 */
bool bs_save_selftest_format(const uint8_t *png, size_t png_len,
                             const char *dir, bool jpg,
                             char *out_path, size_t out_path_len);

/* 框选浮层确认动作(工具条按钮/回车) */
enum {
    BS_OVERLAY_COPY = 0,  /* 复制到剪贴板(回车默认) */
    BS_OVERLAY_SAVE,      /* 保存文件 */
    BS_OVERLAY_PIN,       /* 贴图置顶(交贴图模块) */
    BS_OVERLAY_ANNOTATE,  /* 标注(交标注模块) */
    BS_OVERLAY_OCR,       /* OCR 取字(交 OCR 模块) */
    BS_OVERLAY_LONG,      /* 以此选区长截图(交拼接模块) */
    BS_OVERLAY_CANCEL     /* Esc/取消,rect 无效 */
};
typedef void (*BSOverlayCallback)(int overlay_action, BSRect rect_points,
                                  uint32_t display_id, double scale, void *ctx);
/* 浮层模式（触发来源）：回车/双击的直达出口由模式决定，不靠默认动作
   设置兜底。OCR 直达回车=BS_OVERLAY_OCR 直接识别到剪贴板
   （2026-12-31 用户「选择后 enter 就开始识别」）；滚动直达回车=
   BS_OVERLAY_LONG 进跟拍；普通框选回车走默认动作设置。 */
enum {
    BS_OVERLAY_MODE_NORMAL = 0,
    BS_OVERLAY_MODE_OCR = 1,
    BS_OVERLAY_MODE_SCROLL = 2
};
/* 在鼠标所在显示器弹框选浮层:拖拽选区/拖边拖角微调/方向键微移(Shift=10点)/
   尺寸提示/悬停窗口高亮(单击选整窗)/Esc 取消/回车复制。
   必须在主线程调用;浮层关闭后回调。同一时刻只开一个,已开返回 false。 */
bool bs_overlay_show(BSOverlayCallback cb, void *ctx, int mode);
bool bs_overlay_is_open(void);
bool bs_overlay_has_selection(void); /* Esc 日志区分选区前/后 */
void bs_overlay_close(void); /* 不回调 */
/* 内存回收（2026-12-30 内存优化）：动作收尾后异步
   malloc_zone_pressure_relief，把已释放的大块 malloc 页还给系统，
   防 footprint/RSS 在动作后长期停在峰值。reason 只进日志。 */
void bs_mem_relief(const char *reason);
/* 释放冻结帧（跟拍开始/取消时调用；选区产物裁切后内部自动释放）。 */
void bs_frozen_release(const char *reason);

/* 抓图结果回调:PNG 字节(回调内有效,需留存请拷贝);error 非 NULL 时 bytes 为空。
   在主队列回调。首次调用会触发系统「屏幕录制」TCC 授权弹窗(用户最后一步)。 */
typedef void (*BSCaptureCallback)(const uint8_t *png, size_t png_len,
                                  const char *error, void *ctx);
/* 抓指定显示器内点矩形(ScreenCaptureKit,只排除临时窗:框选浮层/
   toast/跟拍边框/跟拍工具条;面板/设置/标注/贴图等普通窗进图) */
void bs_capture_rect_png(uint32_t display_id, BSRect rect_points, double scale,
                         BSCaptureCallback cb, void *ctx);
/* 抓鼠标所在显示器全屏 */
void bs_capture_fullscreen_png(BSCaptureCallback cb, void *ctx);

/* PNG 字节 -> 剪贴板(NSPasteboardTypePNG);成功 true */
bool bs_png_copy_to_clipboard(const uint8_t *png, size_t png_len);
/* PNG 字节 -> 文件;path=NULL 用 config save_dir + save_format
   (默认 ~/Pictures/BloodSnap/shot-YYYYMMDD-HHMMSS.png，目录自动建)。
   实际路径写入 out_path。成功 true。 */
bool bs_png_save_to_file(const uint8_t *png, size_t png_len, const char *path,
                         char *out_path, size_t out_path_len);

/* 快捷键设置窗:五动作录制控件(点一下按下新组合即绑定)、冲突提示不覆盖、
   恢复默认按钮;每次成功变更自动:更新表 -> 重注册 -> 落盘默认配置路径,
   并回调 on_change(可为 NULL)。table 由调用方持有,须活过窗口期。 */
/* 设置窗 Esc 出口（中央 bs_esc 调用）：is_visible 供轮询启停判定
   （挂着选目录 sheet 时不算，Esc 先归 sheet）；esc 返回
   0 无窗/有 sheet、1 取消改键录制、2 关闭设置窗。 */
bool bs_settings_is_visible(void);
bool bs_settings_hide_for_capture(void);
int bs_settings_esc(void);
typedef void (*BSHotkeyChangeCallback)(const BSHotkeyTable *table, void *ctx);
void bs_show_hotkey_settings(BSHotkeyTable *table, BSHotkeyCallback hotkey_cb,
                             void *hotkey_ctx,
                             BSHotkeyChangeCallback on_change, void *change_ctx);

#endif /* __APPLE__ */

#ifdef __cplusplus
}
#endif
#endif /* BS_CAPTURE_H */
