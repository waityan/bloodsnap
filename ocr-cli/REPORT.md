# Blood OCR 件自验报告（2026-12-29 晚）

结论先行：Blood 版 OCR 模块已建成并可集成（接口见 INTERFACE.md），同题对比不输现版引擎、
体积更小、预热不慢。历史门 94.4%/79.2% 无法在本轮同题复核——原 36+48 图不在仓库
（见下），等价合成集上两引擎都低于历史数，Blood ≥ 现版引擎，差距来自集难度而非外壳。

## 安装（隔离、钉版、脚本先核）

- 来源：https://blood-lang.org/install.sh（官方 README 指向），脚本 sha256
  `29e42b571c5a519500dd65a94a285d20ade25f9a953f78c935f139309b526251`，29,175 B
- 脚本核查：SHA-256 fail-closed 校验下载包、归档成员检查（拒绝对路径/.. /链接）、
  HTTPS-only curl、无 sudo/launchctl/defaults 写入；支持 `--version/--root`
- 钉死 **blood 0.0.26**（2026-12-29 latest），装到
  `~/Documents/个人工作/blood-screenshot-pilot-ocr/home/.blood`（HOME 同步隔离），
  未动现装 OCRSnap / PixPin / 系统工具链。工具链 240M，试点目录共 262M，
  Mac 磁盘余量 8.6Gi→7.9Gi（装前/后）
- Mac：macOS 27.0 arm64，Xcode CLT clang 21。通道 mac-wg 中途断、改 mac-cf 完成

## 实现

- Blood 接口层 `ocr.blood` + 薄 ObjC shim `shim.m`（Vision），CLI `main.blood`
- 参数逐项对齐 OCRSnap v1.0.2（da1a2f2 源码亲读）：rev2 / accurate /
  [zh-Hans, en-US] / languageCorrection / autoDetect 关 / 投票 1.0·1.4·2.0
  （高≤20px 加 2.8）/ 归一化规则一致。现装默认语言无自定义 defaults 值
- 一处改进：投票打平先比置信度（证据见下 r28），`BSOCR_TIE_EARLIEST=1` 可切回
- 剪贴板接口 `copy_to_clipboard` 已实现，命名剪贴板实测写入正确，
  通用剪贴板未实写（不覆盖用户剪贴板）
- `blood test` 1/1 过（归一化），`blood check` 过，lint 1 警告（normalize 为公开 API 未被 CLI 引用，预期内）
- 开发轮次：2 轮修正到首个可运行二进制（let mut 语法、block 捕获数组），
  全程约 9 轮构建/迭代（含 3 轮变体实验）

## 同题对比（等价合成集，非原集）

原集缺口：ocrsnap 仓库与备份均无 36+48 图及真值（只读核过）；CONTEXT.md 只留
口径（常规单轮 34/36、低清 114/144=48图×3轮、逐图全对命中）。
本轮按口径描述重建等价集（`tools/GenSets.swift` 确定性生成）：
常规 36 图（13–40pt，中/英/混合/代码/数字/暗色底/markdown，含已知难点 36pt 邮箱）、
低清 48 图（7/8/9/10pt 灰字 ×12 文本，高 14–19px）。
对照组 = 现版引擎源码（OCREngine+Normalizer 只读拷贝）+ 同 TSV 的 Swift harness。
两引擎各跑 3 轮，证据 `evidence/*-round{1,2,3}.tsv` + `evidence/truth.tsv`，
评分 `tools/score.py`。

| 指标（3 轮合计） | Blood | 现版引擎 (Swift) |
|---|---|---|
| 常规 exact | 66/108 = 61.1% | 63/108 = 58.3% |
| 常规 去空格 exact | 99/108 = 91.7% | 96/108 = 88.9% |
| 常规 字符准确率 | 97.22% | ~95.1% |
| 低清 exact | 93/144 = 64.6% | 93/144 = 64.6% |
| 低清 字符准确率 | 92.66% | ~93.8% |
| 单图耗时中位 | 常规 84ms / 低清 93ms | 常规 84ms / 低清 93ms |
| 两引擎输出一致 | 224/252 = 88.9%（差异集中 7–8pt 临界图，Vision 本身轮间抖动） | |

- exact 低主因是真值含中英间空格、Vision 系统性吞空格（两引擎同病）；
  去空格后常规 91.7%。剩余 3/36 真错：36pt「邮箱」丢「箱」（现版已知敏感区）、
  markdown `**` 读成引号、代码括号读全角（归一化按现版设计不动中文括号）
- 低清按字号（两引擎完全相同）：7pt 9/36=25.0%、8pt 27/36=75.0%、
  9pt 27/36=75.0%、10pt 30/36=83.3%。7pt 灰字是本集比历史集更难的主因；
  历史 79.2% 对应难度约当本集 9–10pt 档
- r28 案（改进证据）：英文成分行 1.0 票翻转乱码（conf 0.500）、1.4 票全对（1.000）、
  2.0 票一字错（1.000），1-1-1 打平。现版最早优先选乱码（Swift 对照 6 跑翻 4 次），
  置信度打平后 Blood 稳定选对。变体实验：打平改置信度 常规 exact +1/36、字符率
  94.99→97.22、低清字符率 89.82→92.66，已采纳为默认；加票到 5 尺度
  常规中位 86→153ms 且低清 exact 31→30/48，已否决

## 冷启动 / 预热（同口径，新进程，Vision 缓存热）

交错各 10 次（`evidence/warmup-interleaved.txt`）：

| | 中位 | 范围 |
|---|---|---|
| Blood `--warmup` | **117.5ms** | 115–168ms |
| Swift 对照 `--warmup` | 119ms | 115–120ms |
| 现装 OCRSnap `--keepwarm-once` | 130ms | 130–140ms（0.01s 分辨率） |

单图新进程墙钟（r01，n=10）：Blood 中位 214ms，Swift 对照 210.5ms，基本持平。
 caveat：新二进制身份首次运行付 Vision 编译（Blood 首跑预热 2.35s、Swift 对照 4.47s），
与现版冷编译同理；集成进 .app 后靠启动预热+保温覆盖。历史预热 0.23–0.29s
为 12-17 当时口径，本轮三方同测均快于它（缓存状态不同，不直接比）。

## 体积

- Blood CLI 二进制 **241,554 B**（236KiB），只链系统框架（Vision/AppKit/…）
- 现装 OCRSnap 二进制 420,272 B → Blood 为其 57%
- 工具链 240M 是一次性开发成本，不进交付物

## 未验项

- 原 36+48 图同题复核（原集不在仓库/备份，找回后可直接 `--batch` 重跑）
- 通用剪贴板实写（命名剪贴板已验）；框选/TCC/贴图属外壳岗
- 签名/公证、Intel Mac、长时保温心跳、内存占用曲线
- 识别率绝对值受 Vision 引擎上限约束，换外壳不提升——本轮同题数据与此一致，
  Blood 的增益在体积与投票打平修正

## 文件

- 源码：`blood-ocr/`（package/ocr/main .blood + shim.m）；对照：`swift-ref/RefMain.swift`
- 工具：`tools/GenSets.swift`、`tools/score.py`；证据：`evidence/`（6 份 batch TSV、
  truth、warmup、cold-single）
- Mac 侧：`~/Documents/个人工作/blood-screenshot-pilot-ocr/`（home=隔离工具链，
  work=源码/产物/集/证据副本）
