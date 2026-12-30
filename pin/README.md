# 贴图置顶模块（Blood 小截图工具 · 施工岗B）

2026-12-29 交付。Mac 隔离目录：`~/blood-pilot-pin/`（源码与本目录一致，含编译产物）。
不动现装 OCRSnap/PixPin；未触发 TCC；未弹窗抢焦点（证据为离屏渲染）。

## 文件

| 文件 | 作用 |
|---|---|
| `pin_logic.h/.c` | 纯 C 状态逻辑：缩放/透明度钳制、多窗口注册表。无 AppKit 依赖 |
| `pin_shim.h/.m` | AppKit 实现 + C API（集成岗/Blood 绑定的契约面） |
| `pin.blood` | Blood `extern service Pin` 绑定草案（**未编译验证**，见下） |
| `test_pin_logic.c` | 单元+属性测试（2000 轮随机不变量） |
| `harness_main.m` | 离屏 harness：渲染证据 PNG + C API 错误路径 |
| `evidence/pin-evidence.png` | 真实 `BSPinView.drawRect` 离屏渲染（hover 态，✕ 可见） |

## 接口（给截图模块 / 集成岗）

全部主线程调用（AppKit 规则）。坐标为 AppKit 屏幕点（左下原点）；`x<0` 表示主屏居中，多张自动级联偏移 24pt 防完全重叠。

```c
int  bs_pin_create_image(const unsigned char *data, size_t len,
                         double x, double y, double scale); // PNG/JPEG/TIFF 字节
int  bs_pin_create_from_clipboard(double x, double y, double scale);
bool bs_pin_copy_to_clipboard(int id);   // 原图 PNG 写回剪贴板
bool bs_pin_close(int id);
int  bs_pin_close_all(void);
int  bs_pin_count(void);
bool bs_pin_set_alpha(int id, double alpha); // 钳制 0.20–1.00
bool bs_pin_set_scale(int id, double scale); // 钳制 0.10–4.00，中心锚定
void bs_pin_set_closed_callback(void (*cb)(int id, void *ctx), void *ctx);
```

- 返回 id > 0；0 = 解码失败或已达上限 64 张。
- `scale` = 每像素点数。Retina 2x 截图想按截取时视觉大小贴，传 0.5；按像素 1:1 传 1.0。调用方决定，模块不猜。
- 初始尺寸自动 fit 到主屏可见区 90% 以内，宽高比锁定。
- Blood 侧：`pin.blood` 已按文档的 extern service 模式写好，`package.blood` 需加
  `ffi: Ffi { symbols: ["bs_pin_*"] macos: Link { c_sources: ["pin/pin_shim.m", "pin/pin_logic.c"] c_flags: ["-fobjc-arc"] frameworks: ["AppKit"] } }`。
  切片按 (ptr,len) 跨界，与 `bs_pin_create_image` 签名对齐。

## 窗口配方（写死在 pin_shim.m 注释）

- `NSPanel` 无边框 + `nonactivatingPanel`：贴图不抢当前 app 焦点。
- `level = NSFloatingWindowLevel`：压普通窗口，不压系统弹窗/菜单。
- `collectionBehavior = canJoinAllSpaces | fullScreenAuxiliary`：所有 Space 可见、全屏 app 之上可见。
- `hidesOnDeactivate = NO`、`releasedWhenClosed = NO`（注册表管生命周期）、`orderFrontRegardless` 显示。
- 视图绘制：圆角 6pt 裁切 + 1pt 半透明描边 + 阴影，白底截图压白页也能分辨。

## 交互规则

| 操作 | 效果 |
|---|---|
| 拖动任意处 | 移动 |
| 滚轮 | 中心锚定缩放（×1.10/格；触控板连续量按比例） |
| Option + 滚轮 | 透明度 ±5%/格，下限 20%（防找不到） |
| 拖右下角 18pt 区 | 缩放，宽高比锁定，左上角锚定 |
| 双击 / Cmd+C | 原图复制回剪贴板（PNG） |
| hover 左上 ✕ | 关闭 |
| Esc / Cmd+W（窗口为 key 时） | 关闭本张 |
| `+` `-` / `[` `]` | 缩放 / 透明度步进 |

缩放范围 10%–400%，窗口最小 48×32pt；极端宽高比小图（如 8×6000）最小尺寸优先于 400% 上限（属性测试抓出后定的规则）。

## 自验（2026-12-29 22:43，Mac arm64 / macOS 27.0，SSH 后台）

构建：
```sh
clang -std=c11 -Wall -Wextra -O2 -o test_pin_logic test_pin_logic.c pin_logic.c -lm
clang -fobjc-arc -Wall -O2 -c pin_shim.m && clang -O2 -c pin_logic.c
ar rcs libbspin.a pin_shim.o pin_logic.o
clang -fobjc-arc -Wall -O2 -o harness harness_main.m libbspin.a -framework AppKit
```

结果（分母齐全）：
- 逻辑测试 **29/29**（含 2000 轮随机属性：缩放/透明度边界、宽高比、最小尺寸、有限性）。VM 与 Mac 双跑一致。
- harness **10/10**（错误路径：空数据/垃圾字节→0、死 id→false、计数 0、close_all 0；离屏渲染 PNG 84,671B）。
- 体积：`libbspin.a` **36,456B**（pin_shim.o 32,088B + pin_logic.o 3,104B）；独立 harness 二进制 78,504B。对 <5MB 总目标占比可忽略。
- 视觉证据 `evidence/pin-evidence.png` 已亲读：圆角、描边、hover ✕、图片内容完整。

## 未验项（需集成后真人一步）

1. 真窗口置顶/跨 Space/全屏之上、拖动、滚轮缩放、Option 透明度、双击复制——本岗纪律不弹窗抢焦点，未实测；集成后随 TCC 授权+快捷键实测一并验。
2. `pin.blood` 未编译：Blood 由 OCR 岗隔离安装，本岗不装第二份；集成岗先 `blood check` 本绑定，类型拼写（i64/f64/[u8]）按钉死版本修正，C 契约面不变。
3. 多显示器：居中/90% fit 只按主屏；指定坐标贴图不受影响。跨屏拖动为 AppKit 默认行为，未验。
4. 贴图后原图内存：每张持有 NSImage 原图，64 张大图内存未测；如需上限，集成时加总像素预算。
