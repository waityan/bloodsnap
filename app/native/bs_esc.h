/* bs_esc.h — Esc 全状态退出中央出口（2026-12-30 用户令
 * 「按 esc 要退出当前的截图操作」）。
 *
 * 单一出口 bs_esc_exit_topmost：本地 keyDown/performKeyEquivalent
 * 快路径与全局轮询（bs_app_escape_down，30ms NSTimer，仅有操作
 * 状态时运行）共用，闩锁保证一次按下只退最上层一个状态、按住
 * 不连发、松开再按才退下一层。优先级：
 *   跟拍(follow) > 框选浮层(overlay) > 标注(annotate) >
 *   权限窗(permission) > 设置(settings) > 面板(panel) > 贴图(pin)
 * 标注文字编辑中一次 Esc 直接退出标注窗（合用户原话；编辑内容
 * 按取消还原、不落字）；设置改键录制中一次 Esc 只取消录制，
 * 再按一次关设置窗。日志统一 `esc_exit state=<...>`。
 * 实现在 bs_app.m（集成层持有各状态），bs_shim.m/pin_shim.m
 * 的本地 Esc 处理与状态开关都汇到这里，不各写一套。
 */
#ifndef BS_ESC_H
#define BS_ESC_H
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif

/* 退出最上层一个状态。source 记日志（key/poll/url-sim）。
   返回是否退了一个状态；同一次按下重复调用（本地按键+轮询
   双到、keyDown 自动重复）被闩锁吞掉并返回 true。 */
bool bs_esc_exit_topmost(const char *source);
/* 模拟一次完整 Esc 按下（URL 诊断 bloodsnap://action/esc，
   与动作 URL 同受 url_actions_enabled 门）：走同一出口，
   不受真实按键闩锁影响。无状态时记 esc_exit state=none。 */
bool bs_esc_simulate_press(void);
/* 任一状态开/关后调用：有状态启动 30ms 轮询（非 key/目标 app
   前台时 Esc 也能到达），无状态停表不耗电。 */
void bs_esc_state_changed(void);
/* 轮询一拍（边沿检测）：wait_event/pump_events/sleep 分片调用，
   保证长截图循环（主线程睡眠/抓帧）里轮询也不断档。 */
void bs_esc_poll(void);

#ifdef __cplusplus
}
#endif
#endif
