# BloodSnap — a desktop tool built with Blood, as a case study

> **macOS only.** BloodSnap runs on macOS (tested on Apple Silicon;
> Intel untested). There is no Windows or Linux version.

BloodSnap is a macOS screenshot tool written in [Blood](https://blood.dev)
with thin Objective-C shims for AppKit / ScreenCaptureKit / Vision. It was
built as a deliberate field test: can Blood ship a real, daily-use desktop
utility — small, native-feeling, iterated fast by an AI agent — today?

**The headline number: the whole `.app` is about 0.7 MB** (0.65–0.74 MB
across recent builds), menu-bar resident, no Dock icon, single instance.

| Tool | Size | Scope |
|---|---|---|
| **BloodSnap** | **~0.7 MB** (.app) | Region / fullscreen / scroll capture, OCR, pin, annotate, custom hotkeys, settings |
| PixPin (commercial screenshot suite) | ~150 MB dmg, ~280 MB installed *(vendor figures)* | Full suite incl. recording, translation, etc. |
| OCRSnap (our previous single-purpose tool) | 876 KB (.app) | OCR only |

Five features in less space than our old OCR-only tool, roughly 1/400th
the installed size of the commercial suite it replaces for daily use.

![Control panel](docs/panel-en.png)

UI language follows the system: Chinese systems get Chinese, everything
else gets English. Force it with `BLOODSNAP_LANG=zh|en`.

## Features

- **Region capture** — the screen freezes the instant you trigger it:
  the dimmed overlay shows that frozen frame and the result is cropped
  from it, so content that moves afterwards cannot ruin the shot.
  Drag to select, 8 handles, arrow-key nudge, hover to pick a whole
  window, magnetic edge snapping (Option disables). Toolbar: Cancel /
  Scroll / OCR / Annotate / Pin / Save / Copy. Enter = default action,
  double-click inside the selection = copy, right-click or Esc = cancel.
  Scroll capture freezes during region selection too, then goes live
  once follow mode starts.
- **Fullscreen capture** to clipboard.
- **Scroll capture (manual follow)** — select a region, click *Scroll*,
  scroll yourself; BloodSnap records frames and stitches them with
  tolerance alignment (fast scrolling, roll-back and re-align handled).
  *Done & Copy* / Enter / double-click finishes in one step; Save / Pin /
  Annotate are right on the follow toolbar. Optional auto-scroll button.

![Scroll capture follow mode](docs/follow-toolbar-en.png)

- **OCR** — on-device Apple Vision, Chinese + English, warm-up heartbeat,
  result to clipboard with elapsed-time/character-count toast.
- **Pin** — clipboard image as an always-on-top floating window; drag,
  wheel-zoom, Option+wheel opacity, double-click to copy back.
- **Annotate** — rectangle / ellipse (stroke or fill), arrow, pen, mosaic,
  text (double-click to edit, drag to move, Delete to remove), numbered
  markers, highlighter; colors, line widths, undo/redo.

![Annotation toolbar](docs/annotate-toolbar-en.png)

- **Custom hotkeys** for all five actions, with conflict detection.
- **Settings** — launch at login, save folder, PNG/JPG, default action
  after capture, annotation defaults, OCR engine status, optional
  `bloodsnap://` URL actions (off by default).
- **Esc exits** whatever capture operation is on top, in every state.
- **Light at idle** — measured on Apple Silicon (0.3.5, phys_footprint):
  ~12 MB at launch, ~42 MB idle with the OCR engine warm, ~56 MB with
  the region overlay open; idle CPU ~0%. Windows are destroyed on
  close instead of kept resident, and the overlay is layer-composited
  (no full-screen backing store).

## Default hotkeys

| Action | Default |
|---|---|
| Region capture | ⌃⌥A |
| Fullscreen | ⌃⌥S |
| Pin clipboard image | ⌃⌥V |
| OCR | ⌃⌥T |
| Scroll capture | ⌃⌥L |

All rebindable in Settings. Clicking the menu-bar icon (left or right)
opens a dropdown menu with the five actions; the control panel opens
from a menu item.

## Where Blood is used — honestly layered

We want this repo to be useful evidence, so here is the split as it
actually is, not as marketing would like it:

- **Pure Blood**: the scroll-capture stitching core (tolerance alignment,
  frame signatures, high-water-mark roll-back) and the module binding
  layers. The stitcher is deterministic computation — exactly where Blood
  shines: small, fast, property-testable. Offline sample suite 15/15,
  including fast-scroll steps of 40–80% frame height.
- **C cores with Blood bindings**: capture geometry, pin window logic,
  annotation document/undo stack, OCR normalization and voting. Logic
  tests: capture 68/68, pin 29/29 (incl. 2,000 randomized invariant
  rounds), annotate 46/46.
- **Objective-C shims**: everything that touches AppKit,
  ScreenCaptureKit, Vision, Carbon hotkeys (`RegisterEventHotKey`, zero
  permission), TCC permission prompts. macOS APIs have no Blood bindings
  yet, so the platform edge is ObjC — thin, but it is where most of the
  platform-quirk fighting happened (nonactivating panels, capture
  filtering, TCC identity).

In a sibling experiment, the same team's deterministic image-geometry
pipeline ported to Blood matched the Python version exactly on 30/30
validation images, ran ~6× faster, and was ~788× smaller. Deterministic
compute cores are Blood's proven sweet spot for us so far.

## Permissions

- **Screen Recording** — required for capture / OCR / scroll capture.
  Screenshots are processed locally only, never uploaded.
- **Accessibility** — only for the optional auto-scroll button; manual
  scrolling needs nothing.

The app asks for permissions itself and links straight to the right
System Settings page; the panel footer shows both states, refreshed live.

## Build

Requires macOS (Apple Silicon) and the Blood toolchain 0.0.26 (pinned;
`install.sh` in `stitch/` verifies the toolchain SHA-256 before use).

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
- `docs/` — screenshots used in this README

## Feedback for the Blood team

Written for the Blood maintainers, from building and daily-driving this
tool (and porting a deterministic compute core in a sibling project).
Everything below is from hands-on use, not speculation.

**What worked well**

- **Binary size and startup** are the real deal. A five-feature native
  utility at ~0.7 MB total, instant launch, no runtime baggage. This is
  the strongest argument Blood has for desktop tools, and it held up.
- **Deterministic cores**: the stitching/alignment logic and the sibling
  geometry pipeline ported cleanly, matched reference outputs exactly,
  and property-style tests caught real bugs (an extreme-aspect-ratio
  scaling conflict in pin logic) before users did.
- **C/ObjC FFI** was workable enough to wrap AppKit, ScreenCaptureKit,
  Vision and Carbon hotkeys behind thin shims and ship.
- **Agent iteration speed**: most of this app was built and revised by an
  AI coding agent in tight build→install→screenshot-verify loops. Small
  binaries and fast builds make that loop cheap.

**Gaps we hit**

- **No UI component ecosystem yet.** Every button, toolbar, panel and
  settings row here is hand-drawn or shimmed AppKit. Community efforts
  (e.g. zrowui, SerumUI-style kits, blood-web, batatui, Bloodwright) are
  appearing fast, but as of this writing none was stable enough for us to
  depend on; blood-web is explicitly experimental with no dev server.
  We are waiting on the community/official story before building our
  next UI-heavy tool in Blood.
- **No macOS platform bindings.** AppKit/ScreenCaptureKit/Vision/TCC all
  needed hand-written ObjC. Official or blessed bindings for the common
  desktop surface would remove the largest chunk of shim code.
- **Pre-alpha churn risk**: we pinned toolchain 0.0.26 and verify its
  hash; a stated compatibility/stability policy would make pinning less
  defensive.
- **Docs for desktop specifically**: examples skew to CLI/compute.
  A worked "menu-bar app with hotkeys and permissions" example would
  have saved real time — TCC identity and nonactivating-panel behaviour
  are where desktop apps live or die.

**What we'd love to see next**

1. An official (or officially blessed) minimal UI kit — buttons, lists,
   inputs, toggles, toasts, settings rows — even if opinionated.
2. Blessed macOS bindings for AppKit basics + ScreenCaptureKit.
3. A dev-server / hot-reload story for UI iteration (blood-web is the
   obvious candidate once it stabilizes).
4. Versioning/stability notes per release so small teams can pin with
   confidence.

None of this blocked shipping. For small native desktop tools and
deterministic compute cores, Blood already earns its place in our
toolbox; UI-heavy and web work stays on our existing stack until the
ecosystem matures.

---

# BloodSnap（中文）

> **仅支持 macOS。** BloodSnap 只跑 macOS（Apple Silicon 实测，
> Intel 未验），没有 Windows / Linux 版。

用 [Blood](https://blood.dev) 写的 macOS 截图工具，AppKit /
ScreenCaptureKit / Vision 走薄 ObjC shim。本仓库定位为 Blood 桌面工具
实证案例：整个 `.app` 约 **0.7 MB**（近期构建 0.65–0.74 MB），菜单栏
常驻、无 Dock 图标、单实例，五件功能全齐——框选/全屏/滚动截屏、
OCR 取字、贴图、标注、自定义快捷键与设置。对照：PixPin 约 150MB
dmg、装完约 280MB（竞品口径）；我们旧的单功能 OCRSnap 876K 只做 OCR。

界面语言跟随系统：中文系统显示中文，其他一律英文；
可用 `BLOODSNAP_LANG=zh|en` 强制。

## 功能

- **框选截图**：触发瞬间先冻结全屏画面，压暗浮层底图就是冻结帧，
  产物从冻结帧裁切，触发后画面再变也不影响截图。拖拽选区、八手柄、
  方向键微移、悬停选整窗、自动贴边（Option 禁用）；工具条
  取消/滚动截屏/OCR/标注/贴图/保存/复制，回车=默认动作，
  选区内双击=复制，右键/Esc 取消。滚动截屏选区阶段同样冻结，
  开始跟拍后恢复实时。
- **全屏截图**到剪贴板。
- **滚动截屏（手动跟拍）**：先选区域、点「滚动截屏」、自己滚动，
  工具记录帧并容差对齐拼图（快滚、回滚、重新对齐都处理）；
  「完成复制」/回车/双击一步到位，保存/贴图/标注就在跟拍工具条上；
  自动滚动为可选按钮。
- **OCR 取字**：本机 Apple Vision，中英识别，保温心跳，独立子进程隔离（Vision 长跑坏死自动重生），结果进剪贴板。
- **贴图**：剪贴板图片置顶浮窗，拖动、滚轮缩放、Option+滚轮透明度、
  双击复制回剪贴板。
- **标注**：矩形/椭圆（描边或填充）、箭头、画笔、马赛克、
  文字（双击编辑、拖动移位、Delete 删除）、序号、高亮；
  颜色、线宽、撤销/重做。
- **自定义快捷键**：五动作全可改，冲突检测不静默覆盖。
- **设置**：开机自启、保存目录、PNG/JPG、截图后默认动作、标注默认、
  OCR 引擎状态、可选 `bloodsnap://` URL 触发（默认关）。
- **Esc 退出**当前最上层截图操作，全状态有效。
- **空闲轻量**：Apple Silicon 实测（0.3.5，phys_footprint）启动约
  12 MB、OCR 引擎保温后空闲约 42 MB、框选浮层打开约 56 MB，
  空闲 CPU 约 0%。窗口关闭即销毁不常驻，浮层走图层合成、
  无全屏 backing store。

## 默认热键

框选 ⌃⌥A / 全屏 ⌃⌥S / 贴图 ⌃⌥V / OCR ⌃⌥T / 滚动截屏 ⌃⌥L，
均可在设置里改。点菜单栏图标（左键/右键）出下拉菜单，
操作面板从菜单项打开。

## Blood 用在哪（诚实分层）

- **纯 Blood**：滚动截屏拼接核心（容差对齐、帧签名、高水位回滚）与
  模块绑定层。确定性计算是 Blood 的强项：离线样本 15/15。姊妹实验里
  确定性几何管线 Blood 版与 Python 版 30/30 精确一致、快约 6 倍、
  体积小约 788 倍。
- **C 核心 + Blood 绑定**：框选几何、贴图逻辑、标注文档/撤销栈、
  OCR 归一化与投票。逻辑测试 capture 68/68、pin 29/29、annotate 46/46。
- **ObjC shim**：AppKit、ScreenCaptureKit、Vision、Carbon 热键、
  TCC 授权——macOS API 尚无 Blood 绑定，平台边缘靠薄 shim，
  平台怪癖（非激活面板、抓屏过滤、TCC 身份）也主要耗在这里。

## 权限

- **屏幕录制**：框选/全屏/OCR/滚动截屏需要；截图只在本机处理不上传。
- **辅助功能**：仅自动滚动按钮需要，手动滚动不需要。

没权限时 app 自己请求并直达系统设置对应页；面板底部实时显示两项状态。

## 构建

需要 macOS（Apple Silicon）与 Blood 工具链 0.0.26（钉版，`stitch/`
的 install.sh 先核 SHA-256）：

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
- `docs/` README 截图

## 给 Blood 官方的反馈

**好用的**：体积与启动是真的——五功能原生工具约 0.7MB、秒开、无运行时
包袱；确定性核心移植干净、与参考输出精确一致、属性测试抓到真 bug；
C/ObjC FFI 足够包住 AppKit/ScreenCaptureKit/Vision/Carbon 热键；
小二进制+快构建让 AI agent 的构建→安装→截图验证循环很便宜。

**缺口**：UI 组件生态未成熟（zrowui/SerumUI/blood-web/batatui/
Bloodwright 都在冒头，但尚无可依赖的稳定版，blood-web 明确
experimental 无 dev server），本工具每个按钮工具条都是手绘或
AppKit shim；macOS 平台无官方绑定，shim 是最大一块胶水；
pre-alpha 变更风险靠钉版 0.0.26+核哈希防御；桌面向文档/示例少，
菜单栏 app+热键+TCC 授权的完整示例能省很多时间。

**希望官方补**：①官方或官方背书的最小 UI 套件（按钮/列表/输入/
开关/toast/设置行）；②AppKit 基础+ScreenCaptureKit 的背书绑定；
③UI 迭代的 dev server/热重载（blood-web 稳定后是 obvious 候选）；
④每版兼容/稳定性说明，小团队敢钉版。

这些都没挡住交付：小体积原生桌面工具与确定性计算核心，Blood 已经
在我们工具箱里占位；UI 重活与 Web 等生态成熟再说。

## License / 许可

MIT © 2026 Wayne Chan. See [LICENSE](LICENSE).

MIT 许可 © 2026 Wayne Chan，详见 [LICENSE](LICENSE)。
