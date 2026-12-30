# 截图外壳模块(capture)接口说明 — 给集成岗

五件全齐目标里本模块管:快捷键框选/全屏截图、选区微调、复制剪贴板、
保存文件、**全部五动作自定义快捷键**(含设置窗录制控件)。贴图/标注/
OCR/长截图的动作本体归各模块,本模块只负责把热键与选区交过去。

## 文件

| 文件 | 内容 |
|---|---|
| `include/bs_capture.h` | 全部 C ABI(纯逻辑 + shim),坐标约定写在文件头 |
| `src/bs_geometry.c` | 选区几何纯逻辑(规范化/钳制/八手柄/像素换算/坐标系转换) |
| `src/bs_hotkeys.c` | 快捷键表/合法性/系统冲突/内部冲突/序列化纯逻辑 |
| `src/bs_shim.m` | Carbon 热键、框选浮层、ScreenCaptureKit 抓图、剪贴板/保存、录制设置窗、配置落盘 |
| `src/bs_harness.m` | 无 GUI 自验(register/config/defaults,不触发 TCC) |
| `tests/test_capture.c` | 纯逻辑测试 68 项,VM/Mac 均可跑 |
| `blood/capture.blood` | Blood extern service 绑定(**未编译验证**,见文件头) |
| `Makefile` | `make test`(任意平台)/ `make mac-check`(Mac 全套) |

Mac 隔离目录:`~/bloodsnap-pilot-capture/`(本岗自有,勿与 OCR 岗共用)。
产物:`libbs_capture.a` 97,856 B;harness strip 后 90,640 B。

## 坐标约定(重要,别接错)

选区矩形一律 **所在显示器内的点坐标、左上原点**(与 CGDisplayBounds /
SCK `sourceRect` 一致),附 `display_id` + `scale`(backingScaleFactor)。
像素尺寸 = `bs_rect_to_pixels(rect, scale)` 向外取整。AppKit 坐标只在
shim 内部出现。

## 集成主流程

```c
static BSHotkeyTable g_table;   // 全局持有,活过整个 app 生命周期

static void on_hotkey(int action, void *ctx) {   // 主线程
    switch (action) {
    case BS_ACTION_CAPTURE_REGION:
        bs_overlay_show(on_overlay, NULL);
        break;
    case BS_ACTION_CAPTURE_FULLSCREEN:
        bs_capture_fullscreen_png(on_png_copy, NULL);
        break;
    case BS_ACTION_PIN_CLIPBOARD: /* 贴图模块:读剪贴板图置顶 */ break;
    case BS_ACTION_OCR:           /* OCR 模块:框选后取字,可复用浮层 */ break;
    case BS_ACTION_LONG_CAPTURE:  /* 拼接模块:框选后自动滚动 */ break;
    }
}

static void on_overlay(int overlay_action, BSRect rect,
                       uint32_t display_id, double scale, void *ctx) {
    if (overlay_action == BS_OVERLAY_CANCEL) return;
    // COPY/SAVE:bs_capture_rect_png(display_id, rect, scale, cb, ctx)
    //   回调拿到 PNG 字节后 bs_png_copy_to_clipboard / bs_png_save_to_file
    // PIN/ANNOTATE/OCR/LONG:把 (display_id, rect, scale) 交对应模块,
    //   或先抓 PNG 字节再交(标注/贴图建议交 PNG+rect 两份)
}

// 启动:
bs_hotkeys_load_config(path, &g_table);      // 无文件=默认,见下
int32_t st[BS_ACTION_COUNT];
bs_hotkeys_register_all(&g_table, on_hotkey, NULL, st);  // st 非 0=被占用,提示用户改键
// 设置入口:
bs_show_hotkey_settings(&g_table, on_hotkey, NULL, NULL, NULL);
```

截图结果形态:**PNG 字节**(`BSCaptureCallback` 的 `png/png_len`,仅回调内
有效,要留存先拷贝)+ 选区 `(display_id, rect_points, scale)`。
抓图自动排除本程序全部窗口(浮层/贴图/设置窗不进图)。

## 自定义快捷键

- 五动作全可改:框选/全屏/贴图(剪贴板)/OCR/长截图。
- 设置窗 `bs_show_hotkey_settings`:每动作一行录制按钮,点一下按下新
  组合即绑定;冲突(本工具其他动作/已知系统组合/不合法)红字提示且
  **不覆盖原键位**;注册被其他程序占用自动回滚并提示;「恢复默认」按钮。
- 每次成功变更自动重注册 + 落盘,无需集成岗再处理(可选 `on_change`
  回调同步菜单文案等)。
- 配置持久化:`~/Library/Application Support/BloodSnap/config.json`
  (app 定名后改 `bs_default_config_path` 一处),格式
  `{"version":1,"hotkeys":{"capture_region":"ctrl+opt+a",...}}`,
  重启 `bs_hotkeys_load_config` 读回;坏条目拒绝计数、保留原值,不崩。
- 默认键位(避开系统占用,已在用户 Mac 实测注册 5/5 成功):
  框选 ⌃⌥A、全屏 ⌃⌥S、贴图 ⌃⌥V、OCR ⌃⌥T、长截图 ⌃⌥L。
  选 ⌃⌥ 家族理由:⌘⇧3/4/5 已被系统截图占,⌃⌘Q 锁屏,⌘Space 聚焦;
  ctrl+opt 组合系统基本不用。
- 合法性规则:字母/数字/标点须带修饰键,F1–F19 可裸键;
  Esc/回车/Tab/空格/删除/方向键保留给浮层,拒绝绑定。
- 已知系统冲突表在 `bs_hotkeys.c` `kSystemChords`(⌘⇧3/4/5/6、⌘⌥Esc、
  ⌃⌘Q、⌘Tab、⌘Space、⌃Space、⌘⌥D、⌃方向键、F11、⌘H/Q/W/M)。

### 注册新动作进快捷键表

动作表是固定五件(`BS_ACTION_*`)。集成岗若要加动作(如「贴图全部关闭」):
在 `bs_capture.h` 枚举 `BS_ACTION_COUNT` 前加一项,`bs_hotkeys.c` 的
`bs_hotkeys_defaults`/`bs_action_name`/`bs_action_config_key` 各加一行,
设置窗与注册/落盘自动跟随(全按 COUNT 循环)。旧配置文件缺新键自动用默认。

### 为什么不用 stark-blood 热键

stark-blood(github.com/starkwm/stark-blood v0.5.0,要求 Blood 0.0.22)
热键走 CGEventTap:**需「辅助功能」授权**,且 README 明示绑定期间全系统
按键要等程序回到 `next` 调用。Carbon `RegisterEventHotKey` 零授权、
系统只投递已注册组合,截图工具更合适。代价:Carbon 是老 API,但
macOS 27 SDK 头文件仍在、实测注册成功。

## 框选浮层行为

鼠标所在屏全屏压暗;拖拽建选区;拖边/拖角微调(八手柄);框内拖动整体
移动;方向键微移 1 点、Shift+方向键 10 点;尺寸提示显示像素;
**悬停窗口高亮、单击选整窗**(CGWindowList bounds,无需 TCC);
工具条:复制/保存/贴图/标注/OCR/长截图/取消;回车=复制,Esc=取消,
Delete=清选区。浮层出现时会激活本 app(截图工具固有行为,同 PixPin)。

## 未验项(集成后/用户最后一步)

1. 真抓屏:首次 `bs_capture_*` 触发「屏幕录制」TCC 授权,本岗未调用。
2. 浮层/设置窗真人交互:编译过、未真机点过(不抢前台纪律)。
3. 快捷键真人实测:注册 5/5 成功已验,按键触发回调需 app 跑 runloop 后验。
4. Blood 绑定未编译验证(Mac 上 blood 未入 PATH,等 OCR 岗安装落点)。
5. 多显示器:浮层只开鼠标所在屏;选区不跨屏(与系统截图一致)。
