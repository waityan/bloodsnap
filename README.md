# BloodSnap — a desktop tool built with Blood, as a case study

BloodSnap is a macOS screenshot tool written in [Blood](https://blood.dev)
with thin Objective-C shims for AppKit / ScreenCaptureKit / Vision. It was
built as a deliberate field test: can Blood ship a real, daily-use desktop
utility — small, native-feeling, iterated fast by an AI agent — today?

**The headline number: the whole `.app` is about 0.8 MB** (868 KB
installed at 0.3.11, the current version), menu-bar resident, no Dock
icon, single instance.

| Tool | Size | Scope |
|---|---|---|
| **BloodSnap** | **~0.8 MB** (.app) | Region / fullscreen / scroll capture, OCR, pin, annotate, custom hotkeys, settings |
| PixPin (commercial screenshot suite) | ~150 MB dmg, ~280 MB installed *(vendor figures)* | Full suite incl. recording, translation, etc. |
| OCRSnap (our previous single-purpose tool) | 876 KB (.app) | OCR only |

Five features in less space than our old OCR-only tool, roughly 1/400th
the installed size of the commercial suite it replaces for daily use.

![Control panel](docs/panel-en.png)

UI language follows the system: Chinese systems get Chinese, everything
else gets English. Force it with `BLOODSNAP_LANG=zh|en`.

## Features

- **Region capture** — dimmed overlay, drag to select, 8 handles, arrow-key
  nudge, hover to pick a UI element (Accessibility element under the
  cursor — card/panel/button level, teal highlight) or a whole window
  (blue highlight) with one click, magnetic edge snapping (Option
  disables). Toolbar: Cancel / Scroll / OCR / Annotate / Pin / Save / Copy.
  Enter = default action, double-click inside the selection = copy,
  right-click or Esc = cancel. In OCR mode Enter (or double-click)
  recognizes straight to the clipboard.
- **Fullscreen capture** to clipboard.
- **Scroll capture (manual follow)** — select a region, click *Scroll*,
  scroll yourself; BloodSnap records frames and stitches them with
  tolerance alignment (fast scrolling, roll-back and re-align handled).
  Row signatures/matching run on `std.simd` u8x16 (bit-identical to the
  scalar definition), and long captures stream out through an
  incremental PNG encoder — peak memory is about one segment of RGBA
  plus the compressed PNG, not the whole tall image resident.
  *Done & Copy* / Enter / double-click finishes in one step; Save / Pin /
  Annotate are right on the follow toolbar. Optional auto-scroll button.
  Sideways drift on horizontally scrollable pages is detected and
  compensated (pixel-domain dx search, strips shifted back into
  alignment); drift beyond 64px is rejected with the anchor kept and
  a prompt to scroll back sideways.

![Scroll capture follow mode](docs/follow-toolbar-en.png)

- **OCR** — on-device Apple Vision, Chinese + English, warm-up heartbeat,
  result to clipboard with elapsed-time/character-count toast. Select a
  region and press Enter to recognize.
- **Pin** — clipboard image as an always-on-top floating window; drag,
  wheel-zoom, Option+wheel opacity, double-click to copy back.
- **Annotate** — icon toolbar: rectangle / ellipse (stroke or fill), arrow, pen, mosaic,
  text (double-click to edit, drag to move, Delete to remove), numbered
  markers, highlighter; colors, line widths, undo/redo. **Auto Redact**
  OCRs the base image locally (Vision, in the isolated OCR subprocess)
  and mosaics sensitive strings in one undoable batch: email, bank card
  (Luhn + leading-digit checked), IPv4, API keys, mainland mobile
  numbers and ID-card numbers (GB 11643 checksum + birth-date checked) —
  ordinary digit strings (order numbers, amounts, dates) do not match,
  and nothing leaves this Mac.

![Annotation toolbar](docs/annotate-toolbar-en.png)

- **Custom hotkeys** for all five actions, with conflict detection.
- **Settings** — launch at login, save folder, PNG/JPG, default action
  after capture, annotation defaults, OCR engine status, optional
  `bloodsnap://` URL actions (off by default).
- **Esc exits** whatever capture operation is on top, in every state.
- **Delayed capture (3/5/10 s, remembered)** — menu-bar submenu for shooting menu
  dropdowns and system prompts that vanish the moment a capture is
  triggered: pick 3, 5 or 10 seconds (shared with System Capture,
  also in Settings); a per-second countdown toast gives you time to open the
  menu, then the normal region overlay opens on a frozen frame taken
  at that moment, menu included. Esc (or triggering again) cancels.
  Also `bloodsnap://action/capture?delay=3` when URL actions are on.
- **Idle memory trim** — after 60 s idle (tunable via
  `BLOODSNAP_IDLE_TRIM_S`) the resident app releases frozen frames /
  caches and returns malloc pages, logging phys_footprint before/after
  (`idle trim …` in the log); idle footprint sits around 12 MB.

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

## Capture boundaries (system UI)

What BloodSnap can and cannot capture, verified on-device:

- **Menu bar, notification banners, Dock** — capturable. The capture
  filter explicitly includes the menu bar (`includeMenuBar`).
- **Menu dropdowns / transient system prompts** — they close the
  moment a capture is triggered, so use **Delayed Capture (3 s)**:
  start the countdown, open the menu, and it is in the frozen frame.
- **Administrator password prompts (SecurityAgent)** — capturable
  with **Delayed Capture** on this Mac (macOS 27, verified
  2026-12-31): start the countdown, trigger the prompt, and it is in
  the ScreenCaptureKit frozen frame. Do not type the password before
  capture. TCC permission dialogs were not separately verified.
- **Lock screen** — not capturable; capture is refused/black while
  the session is locked.

![Administrator password prompt in a delayed-capture frozen frame (username redacted)](docs/password-dialog-delayed.png)

Two capture paths, deliberately kept side by side:

- **ScreenCaptureKit path (default)** — region/fullscreen/OCR/scroll
  with frozen frame, element picking, and edge snapping. This is the
  only path with those; it is not replaced.
- **System path (optional)** — menu item *System Capture (3s)* spawns
  `/usr/sbin/screencapture` from inside BloodSnap (borrowing its
  screen-recording grant), captures fullscreen after the countdown,
  and opens the result in the annotate window for secondary
  processing (annotate / auto-redact / copy / save / pin). For
  password prompts use the delayed ScreenCaptureKit path above; the
  system `screencapture` path was not verified for SecurityAgent
  prompts. On failure it says so and falls back to region capture.
  Also `bloodsnap://action/system?delay=3`.

## Build

Requires macOS (Apple Silicon) and the Blood toolchain 0.0.26 (pinned;
CI downloads it from the official release and verifies the SHA-256
fail-closed — see below. Locally, `build-mac.sh` takes the blood binary
path as an optional argument).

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

## CI and hotkey conflict scanning

GitHub Actions (`.github/workflows/ci.yml`, macos-15 arm64) is a
regression tripwire, not a release pipeline: it installs the pinned
Blood 0.0.26 toolchain from the official `anomalyco/blood` release
with fail-closed SHA-256 verification (the release `SHA256SUMS.txt`
entry must match a hash pinned in the workflow), runs the module
tests (capture / annotate / pin / stitch `blood test`, plus the
system-hotkey scan test below), `blood check`s the app, builds the
binary with a 1 MiB size gate, and runs `--selftest` under
`/usr/bin/time -l` with a peak-memory-footprint gate. CI has no TCC
grants, so it gates on what is decidable there — the selftest line,
5/5 Carbon hotkeys registered, memory — not on the evidence mask.
Signing and installing to `/Applications` stay local (`build-mac.sh`).

Rebinding a hotkey checks conflicts against the live system table:
`CopySymbolicHotKeys` reports the combinations actually enabled in
System Settings (234 entries on the dev machine, 173 enabled), so a
system shortcut you disabled (say ⌘⇧4) becomes bindable, and one you
remapped is caught even though no hand-maintained list knows it. The
hand table remains only for app-menu combinations the system table
does not report (⌘H/Q/W/M) and as a full fallback if the scan fails.
Each scan logs its counts (`hotkey system scan total=… enabled=…
unique=…`) to `~/Library/Logs/BloodSnap.log`.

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

用 [Blood](https://blood.dev) 写的 macOS 截图工具，AppKit /
ScreenCaptureKit / Vision 走薄 ObjC shim。本仓库定位为 Blood 桌面工具
实证案例：整个 `.app` 约 **0.8 MB**（0.3.11 现行版），菜单栏
常驻、无 Dock 图标、单实例，五件功能全齐——框选/全屏/滚动截屏、
OCR 取字、贴图、标注、自定义快捷键与设置。对照：PixPin 约 150MB
dmg、装完约 280MB（竞品口径）；我们旧的单功能 OCRSnap 876K 只做 OCR。

界面语言跟随系统：中文系统显示中文，其他一律英文；
可用 `BLOODSNAP_LANG=zh|en` 强制。

## 功能

- **框选截图**：压暗浮层拖拽选区、八手柄、方向键微移、悬停单击选
  UI 元素（辅助功能元素框，卡片/面板/按钮级，青绿高亮）或整窗
  （蓝色高亮）、自动贴边（Option 禁用）；工具条 取消/滚动截屏/OCR/标注/贴图/保存/
  复制，回车=默认动作，选区内双击=复制，右键/Esc 取消；
  OCR 模式选好区域按回车（或双击）直接识别到剪贴板。
- **全屏截图**到剪贴板。
- **滚动截屏（手动跟拍）**：先选区域、点「滚动截屏」、自己滚动，
  工具记录帧并容差对齐拼图（快滚、回滚、重新对齐都处理）；
  行签名/匹配走 `std.simd` u8x16（与标量定义逐位一致），长图经
  流式 PNG 编码器分段写出，峰值内存约一段 RGBA+压缩 PNG，
  不整图常驻；
  「完成复制」/回车/双击一步到位，保存/贴图/标注就在跟拍工具条上；
  自动滚动为可选按钮。可横滚页面纵滚时的横向漂移会被检测并
  自动对齐补偿（像素域 dx 搜索、条带反移回正）；横移超过 64px
  则拒绝入拼、保留锚帧并提示横向滚回。
- **OCR 取字**：本机 Apple Vision，中英识别，保温心跳，结果进剪贴板；
  选好区域按回车直接识别。
- **贴图**：剪贴板图片置顶浮窗，拖动、滚轮缩放、Option+滚轮透明度、
  双击复制回剪贴板。
- **标注**：图标工具条，矩形/椭圆（描边或填充）、箭头、画笔、马赛克、
  文字（双击编辑、拖动移位、Delete 删除）、序号、高亮；
  颜色、线宽、撤销/重做。**自动脱敏**：本地 Vision OCR（隔离
  子进程）扫底图，整批一次撤销地给敏感串打马赛克——邮箱、银行卡
  （Luhn+首位校验）、IPv4、API key、手机号、身份证（GB 11643
  校验位+出生日期校验）；普通数字串（订单号/金额/日期）不命中，
  数据不出本机。
- **自定义快捷键**：五动作全可改，冲突检测不静默覆盖。
- **设置**：开机自启、保存目录、PNG/JPG、截图后默认动作、标注默认、
  OCR 引擎状态、可选 `bloodsnap://` URL 触发（默认关）。
- **Esc 退出**当前最上层截图操作，全状态有效。
- **延迟截图（3/5/10 秒，记住选择）**：菜单栏子菜单，专截一触发截图就消失的菜单下拉/
  系统提示——与系统截图共用秒数（设置窗也可改），倒计时 toast 每秒提示，期间打开要截的菜单，到点走正常
  框选入口，冻结帧在那一刻抓、菜单进冻结帧。Esc 或再触发取消。
  URL 动作开启时也可用 `bloodsnap://action/capture?delay=3`。
- **空闲内存回收**：空闲满 60 秒（`BLOODSNAP_IDLE_TRIM_S` 可调）
  释放冻结帧/缓存并归还 malloc 页，日志记回收前后 phys_footprint
  （`idle trim …`）；空闲 footprint 约 12MB。

## 默认热键

框选 ⌃⌥A / 全屏 ⌃⌥S / 贴图 ⌃⌥V / OCR ⌃⌥T / 滚动截屏 ⌃⌥L，
均可在设置里改。左键点菜单栏图标开面板，右键出菜单。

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

## 截图边界（系统级提示）

实测结论，哪些能截、哪些截不了：

- **菜单栏、通知横幅、Dock**：能截。抓屏过滤显式包含菜单栏
  （`includeMenuBar`）。
- **菜单下拉 / 一触发就消失的系统提示**：用**延迟截图**——
  先启动倒计时，再打开菜单，到点冻结帧里就有菜单。
- **管理员密码弹窗（SecurityAgent）**：本机（macOS 27）已实测
  能用**延迟截图**截到（2026-12-31）——先启动倒计时，再触发
  弹窗，到点弹窗就在 ScreenCaptureKit 冻结帧里。截图前不要输入
  密码。TCC 授权弹窗未单独验证。
- **锁屏**：截不了，会话锁定时捕获被拒/黑屏。

![延迟截图冻结帧里的管理员密码弹窗（用户名已打码）](docs/password-dialog-delayed.png)

两条截图路并存，不互相替换：

- **ScreenCaptureKit 路（默认）**：框选/全屏/OCR/滚动，带冻结帧、
  元素点选、贴边——这些只有这条路有，不全量替换。
- **系统路（可选）**：菜单「系统截图」子菜单（3/5/10 秒）从 BloodSnap
  进程内调用系统 `screencapture`（借本 app 的屏幕录制授权），
  倒计时后全屏落临时文件，进标注窗二次处理（标注/脱敏/复制/
  保存/贴图）。密码弹窗请用上面的延迟 ScreenCaptureKit 路；
  系统 `screencapture` 路未对 SecurityAgent 弹窗做验证。失败
  toast 明说并回退框选。URL 动作开启时也可用
  `bloodsnap://action/system?delay=3`。

## 构建

需要 macOS（Apple Silicon）与 Blood 工具链 0.0.26（钉版；CI 从
官方 release 下载并 fail-closed 核 SHA-256，见下。本地
`build-mac.sh` 可选参数传 blood 二进制路径）：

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

## CI 与热键冲突扫描

GitHub Actions（`.github/workflows/ci.yml`，macos-15 arm64）是防回归
跳闸，不是发布流水线：从官方 `anomalyco/blood` release 装钉版
Blood 0.0.26 并 fail-closed 核 SHA-256（release 的 `SHA256SUMS.txt`
条目须与 workflow 里钉死的哈希一致），跑模块测试（capture /
annotate / pin / stitch `blood test`，加下面的系统热键扫描测试），
对 app 跑 `blood check`，构建二进制并卡 1 MiB 体积门，再用
`/usr/bin/time -l` 跑 `--selftest` 卡 peak memory footprint。CI 无
TCC 授权，只判可判的：selftest 输出行、5/5 Carbon 热键注册成功、
内存；不判 evidence mask。签名与装 `/Applications` 只在本地
（`build-mac.sh`）。

改键冲突检测对的是系统实表：`CopySymbolicHotKeys` 读系统设置里
实际启用的组合（开发机 234 条、启用 173 条），所以你禁用的系统
快捷键（如 ⌘⇧4）可以绑，你改绑的系统组合手表不知道也能拦住。
手维护表只留实表不报的应用菜单组合（⌘H/Q/W/M），并在扫描失败时
整表兜底。每次扫描条数记日志（`hotkey system scan total=…
enabled=… unique=…`，`~/Library/Logs/BloodSnap.log`）。

## 目录

- `app/` 集成应用（Blood 主程序 + native shim）
- `capture/`、`pin/`、`ocr-cli/`、`annotate/`、`stitch/` 五个模块
  独立开发与测试的源码（含逻辑测试）
- `docs/` README 截图

## 给 Blood 官方的反馈

**好用的**：体积与启动是真的——五功能原生工具约 0.8MB、秒开、无运行时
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
