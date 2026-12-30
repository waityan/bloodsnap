# BloodSnap

A tiny macOS screenshot tool written in [Blood](https://blood.dev) with thin
Objective-C shims for AppKit / ScreenCaptureKit / Vision. The whole `.app`
is about **0.72 MB** — menu-bar resident, no Dock icon, single instance.

UI language follows the system: Chinese systems get Chinese, everything
else gets English. Force it with `BLOODSNAP_LANG=zh|en`.

## Features

- **Region capture** — dimmed overlay, drag to select, 8 handles, arrow-key
  nudge, hover to pick a whole window. Toolbar: Cancel / Scroll / OCR /
  Annotate / Pin / Save / Copy (Enter = default action, double-click selection = copy, Esc/right-click = cancel).
- **Fullscreen capture** to clipboard.
- **Scroll capture (manual follow)** — select a region, click *Scroll*,
  scroll yourself; BloodSnap records frames and stitches them with
  tolerance alignment (fast scrolling, roll-back and re-align handled).
  *Done & Copy* / Enter finishes in one step; Save / Pin / Annotate are
  right on the follow toolbar. Optional auto-scroll button.
- **OCR** — on-device Apple Vision, Chinese + English, result to clipboard.
  Engine keep-warm heartbeat (120s, adaptive after cold compiles) prevents
  sudden 30s+ stalls; languages configurable via ocr_languages in config.json.
- **Pin** — clipboard image as an always-on-top floating window; drag,
  wheel-zoom, Option+wheel opacity, double-click to copy back.
- **Annotate** — rectangle / ellipse (stroke or fill), arrow, pen, mosaic,
  text (double-click to edit, drag to move, Delete to remove), numbered
  markers, highlighter; colors, line widths, undo/redo.
- **Esc exits the current operation** — region overlay (incl. OCR),
  scroll-capture follow mode, annotate window (one Esc even while
  editing text), permission prompt, settings (while recording a
  hotkey, first Esc cancels recording), panel, and the topmost pin.
  Works even when another app is frontmost (global key-state polling,
  no Accessibility grant needed); one press exits only the topmost
  state, holding Esc does not chain-close the rest.
- **Custom hotkeys** for all five actions, with conflict detection.
- **Settings** — launch at login, save folder, PNG/JPG, default action
  after capture, annotation defaults, optional `bloodsnap://` URL actions
  (off by default).

## Default hotkeys

| Action | Default |
|---|---|
| Region capture | ⌃⌥A |
| Fullscreen | ⌃⌥S |
| Pin clipboard image | ⌃⌥V |
| OCR | ⌃⌥T |
| Scroll capture | ⌃⌥L |

All rebindable in Settings. Click the menu-bar icon for the panel
(right-click for the menu).

## Permissions

- **Screen Recording** — required for capture / OCR / scroll capture.
  Screenshots are processed locally only, never uploaded.
- **Accessibility** — only for the optional auto-scroll button; manual
  scrolling needs nothing.

The app asks for permissions itself and links straight to the right
System Settings page; the panel footer shows both states.

## Build

Requires macOS (Apple Silicon) and the Blood toolchain 0.0.26.

```sh
cd app
bash build-mac.sh [path-to-blood-binary]
```

This compiles, assembles `/Applications/BloodSnap.app` and code-signs it.
Signing uses a self-signed identity named `BloodSnap Signing` in your
login keychain (create one in Keychain Access → Certificate Assistant →
Code Signing, and trust it); override with `BLOODSNAP_SIGN_IDENTITY`.
A stable signing identity keeps Screen Recording / Accessibility grants
across reinstalls — ad-hoc signing would reset them every build, so the
script refuses to fall back to ad-hoc.

Config lives in `~/Library/Application Support/BloodSnap/config.json`,
log in `~/Library/Logs/BloodSnap.log`, saves default to
`~/Pictures/BloodSnap/`.

## Layout

- `app/` — the integrated app (Blood main + native shims)
- `capture/`, `pin/`, `ocr-cli/`, `annotate/`, `stitch/` — the five
  modules as developed and tested standalone (logic tests included)

---

# BloodSnap（中文）

用 [Blood](https://blood.dev) 写的 macOS 小截图工具，AppKit /
ScreenCaptureKit / Vision 走薄 ObjC shim。整个 `.app` 约 **0.72 MB**，
菜单栏常驻、无 Dock 图标、单实例。

界面语言跟随系统：中文系统显示中文，其他一律英文；
可用 `BLOODSNAP_LANG=zh|en` 强制。

## 功能

- **框选截图**：压暗浮层拖拽选区、八手柄、方向键微移、悬停选整窗；
  工具条 取消/滚动截屏/OCR/标注/贴图/保存/复制，回车=默认动作，双击选区=复制，Esc/右键取消。
- **全屏截图**到剪贴板。
- **滚动截屏（手动跟拍）**：先选区域、点「滚动截屏」、自己滚动，
  工具记录帧并容差对齐拼图（快滚、回滚、重新对齐都处理）；
  「完成复制」或回车一步到位，保存/贴图/标注就在跟拍工具条上；
  自动滚动为可选按钮。
- **OCR 取字**：本机 Apple Vision，中英识别，结果进剪贴板。引擎保温心跳
  （120s，冷编译后自适应加密）防突然卡几十秒；语言可在 config.json 的
  ocr_languages 配置。
- **贴图**：剪贴板图片置顶浮窗，拖动、滚轮缩放、Option+滚轮透明度、
  双击复制回剪贴板。
- **标注**：矩形/椭圆（描边或填充）、箭头、画笔、马赛克、
  文字（双击编辑、拖动移位、Delete 删除）、序号、高亮；
  颜色、线宽、撤销/重做。
- **Esc 退出当前操作**：框选浮层（含 OCR）、滚动跟拍、标注窗（文字
  编辑中一次 Esc 直接退出）、权限提示窗、设置窗（改键录制中先取消
  录制）、操作面板、最上层贴图。目标 app 前台时也有效（全局按键
  状态轮询，不需辅助功能授权）；一次只退最上层一个状态，按住不
  连环关。
- **自定义快捷键**：五动作全可改，冲突检测不静默覆盖。
- **设置**：开机自启、保存目录、PNG/JPG、截图后默认动作、标注默认、
  可选 `bloodsnap://` URL 触发（默认关）。

## 默认热键

框选 ⌃⌥A / 全屏 ⌃⌥S / 贴图 ⌃⌥V / OCR ⌃⌥T / 滚动截屏 ⌃⌥L，
均可在设置里改。左键点菜单栏图标开面板，右键出菜单。

## 权限

- **屏幕录制**：框选/全屏/OCR/滚动截屏需要；截图只在本机处理不上传。
- **辅助功能**：仅自动滚动按钮需要，手动滚动不需要。

没权限时 app 自己请求并直达系统设置对应页；面板底部显示两项状态。

## 构建

需要 macOS（Apple Silicon）与 Blood 工具链 0.0.26：

```sh
cd app
bash build-mac.sh [blood 二进制路径]
```

编译后组装 `/Applications/BloodSnap.app` 并签名。签名用登录钥匙串里
名为 `BloodSnap Signing` 的自签代码签名证书（钥匙串访问→证书助理→
代码签名建一个并设信任），可用 `BLOODSNAP_SIGN_IDENTITY` 覆盖。
固定签名身份让录屏/辅助功能授权跨重装保留；ad-hoc 签名每次重装
授权失效，所以脚本拒绝回退 ad-hoc。

配置在 `~/Library/Application Support/BloodSnap/config.json`，
日志在 `~/Library/Logs/BloodSnap.log`，保存默认 `~/Pictures/BloodSnap/`。

## 目录

- `app/` 集成应用（Blood 主程序 + native shim）
- `capture/`、`pin/`、`ocr-cli/`、`annotate/`、`stitch/` 五个模块
  独立开发与测试的源码（含逻辑测试）
