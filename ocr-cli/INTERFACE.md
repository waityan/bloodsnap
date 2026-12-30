# bsocr OCR 模块接口说明（供截图工具集成岗）

Blood 0.0.26 · macOS arm64 · 源码 `blood-ocr/`（package.blood / ocr.blood / main.blood / shim.m）
Mac 隔离目录：`~/Documents/个人工作/blood-screenshot-pilot-ocr/`（工具链在 `home/.blood`，产物 `work/bsocr`，241,554 B）

## 集成方式

把 `blood-ocr/` 作为 workspace 成员或 path dep 引入；集成包的 `package.blood` 须带 FFI 授权
（Blood 要求 extern service 符号在清单声明）：

```blood
ffi: Ffi {
    symbols: ["bsocr_*"]
    macos: Link {
        c_sources: ["shim.m"]   // 路径按集成包布局调整
        c_flags: ["-fobjc-arc"]
        frameworks: ["Vision", "AppKit", "CoreGraphics", "CoreText", "ImageIO", "Foundation"]
    }
}
```

调用方 `provide { bsocr.Native }` 后即可用下面的函数（它们都 `needs { Native }`）。

## Blood API（ocr.blood）

```blood
pub struct Outcome {
    pub text: str              // 归一化后文本（status != 0 时为空）
    pub status: i64            // 0 ok / 1 图片无效 / 2 Vision 错误 / 3 文本超 256KiB 缓冲
    pub confidence_milli: i64  // 各票平均置信度 ×1000
    pub observations: i64      // 合并后行数
    pub elapsed_ms: i64
}

pub fn recognize_image(image: [u8]) -> Outcome needs { Native }
    // 入参为编码图片字节（PNG/JPEG 等 ImageIO 可解格式），框选截图的 PNG data 直接喂。
    // 阻塞调用线程；内部 3–4 尺度并发投票。热态中位 ~85–95ms/图（实测见 REPORT.md）。

pub fn warm_up() -> Outcome needs { Native }
    // 单尺度预热，与真实请求同 Vision 配置。App 启动即调 + 周期保温（现版 OCRSnap 同策略）。
    // 新进程热缓存中位 117.5ms（n=10）；首次运行（新二进制身份）可能付 Vision 编译 2s+。

pub fn copy_to_clipboard(text: str) -> bool needs { Native }
    // 识别文本 → 系统通用剪贴板（NSPasteboard general，纯文本）。
    // 已用命名剪贴板验证写入路径；通用剪贴板未实测（避免覆盖用户剪贴板）。

pub fn normalize(text: str) -> str needs { Native }
    // 全角符号→半角、行尾空白、连续空行压缩；中文全角标点不动。

pub fn configuration() -> str
    // 当前识别配置一句话（日志/诊断用）。
```

## 识别参数（对齐 OCRSnap v1.0.2 da1a2f2，一处改进）

- `VNRecognizeTextRequest` revision 2、accurate、语言 `[zh-Hans, en-US]`、
  `usesLanguageCorrection=YES`、`automaticallyDetectsLanguage=NO`
- 多尺度投票 1.0/1.4/2.0，图高 ≤20px 加 2.8 票；逐行多数票
- **改进（偏离现版）**：票数打平时先比置信度总和、再比最早尺度。现版只比最早，
  实测翻转乱码票置信度 0.5、正确票 1.0，1-1-1 打平时现版会选乱码（见 REPORT.md r28 案）。
  `BSOCR_TIE_EARLIEST=1` 可切回现版行为做 A/B。
- 归一化规则与现版 `OCRTextNormalizer` 逐条一致（Blood test 覆盖 4 条代表用例）

## CLI（自验/调试，main.blood）

```
bsocr <image> [--copy]     # 文本到 stdout，meta 到 stderr；--copy 同时写剪贴板
bsocr --warmup             # 预热并报耗时
bsocr --batch <list-file>  # 每行一图路径，输出 TSV: path status conf_milli observations elapsed_ms escaped_text
bsocr --config
```

## 调试环境变量（shim.m，默认全关）

- `BSOCR_DEBUG=1`：每票尺度/置信度/文本打到 stderr
- `BSOCR_TIE_EARLIEST=1`：投票打平切回现版最早优先
- `BSOCR_EXTRA_SCALES=1`：5 票（+2.8 全图高、+0.7），实测更慢且低清更差，勿开
- `BSOCR_PASTEBOARD_NAME=<name>`：剪贴板改写命名剪贴板（测试用，勿在生产设）
- `BSOCR_SEQUENTIAL=1` / `BSOCR_COMPLETION=1`：实验开关，无收益，勿开

## 构建

```sh
export HOME="$HOME/Documents/个人工作/blood-screenshot-pilot-ocr/home"
B="$HOME/.blood/bin/blood"   # blood 0.0.26 钉死，隔离安装，未动系统工具链
cd blood-ocr && "$B" test && "$B" build bsocr.main -o ../bsocr
```

## 未验 / 注意

- 通用剪贴板实写未验（命名剪贴板已验）；框选/TCC 属截图外壳岗，不在本件
- 文本输出缓冲 256KiB，超限 status=3（整屏密集文字一般远低于此）
- 未签名/未公证；集成进 .app 后 Vision 编译缓存按 bundle id 走，与现版 OCRSnap 同理
- Blood pre-alpha，语法/API 无兼容承诺，版本钉死 0.0.26，升级须重跑自验
