# stitch — 长截图拼接核心（Blood）

纯 Blood 模块，无平台调用。捕获层（`shim/` 的 ObjC 薄层：CGEvent 注入滚动 +
ScreenCaptureKit 抓帧）喂 RGBA8 帧，核心增量拼接，固定顶/底栏只留一份。
手动跟拍（用户滚、hint=-1 轮询喂帧）与自动滚动（hint=预期位移）共用同一核心；
对齐为容差匹配（4px 块灰度量化签名），真浏览器亚像素相位/动画/hover 帧可对齐，
回滚不删已拼（offset 高水位），对齐失败保留锚帧可滚回恢复。
Blood 钉版 **0.0.26**（pre-alpha，升级前重跑 `blood test` + `verify.py`）。

## 集成接口（core.blood，namespace stitch）

```blood
let stitcher = Stitcher.new(width_px, height_px, move Options {
    ignore_right_px: 16,        // 右侧滚动条条带，不参与匹配（Retina 下约 24-32）
    min_overlap: 48,            // 对齐所需最小重叠行
    min_match_permille: 700,    // 对齐接受门：matched/overlap
    row_tol_centi: 100,         // 行签名容差（量化级百分之一，100=1级=16灰度）
    min_gap_permille: 40,       // 最佳与次佳（>3px 外）最小差距，近完美/hint 确认除外
    max_shift_permille: 850,    // 位移搜索上限（帧高 permille，快速滚动；hint 可扩展）
    min_step_px: 8,             // 小于此位移累积等待，不入拼
    fixed_tol_permille: 40,     // 栏行容差（时钟跳字等），平均绝对差 permille
    max_fixed_permille: 250,    // 顶+底栏总高上限（占帧高 permille）
})
let r = stitcher.push(frame_rgba, hint_px)   // hint: 本帧预期位移像素，未知传 -1
// r.ok / r.status（STATUS_*）/ r.delta（带符号位移）/ r.appended=r.shift（本帧追加行）
// r.offset（当前视口偏移，可为负）/ r.height（已拼高含栏，不回退）
// r.matched / r.overlap / r.score_permille / r.second_permille / r.ambiguous / r.ended
// 查询：stitcher.offset() / height() / high_water() / top_bar() / bottom_bar()
let flushed = stitcher.accept_pending()      // finish 前刷出 <8px 尾巴
let done = move stitcher.finish()
// done.width / done.height / done.top / done.bottom / done.shifts（追加行）
// done.offset / done.high_water / done.pixels (RGBA8)
```

帧格式：RGBA8、行主序、自上而下、无行填充，`width*height*4` 字节，所有帧同尺寸。

## 手动跟拍循环（默认，集成岗照此接）

1. 框选确认后抓首帧 `push(frame, -1)`，边框/工具条常驻，目标 app 保持前台。
2. 每 33ms 抓一帧（静止降频 90ms；BloodSnap 集成层另做速度预测窗估计 +
   环形签名缓冲链式恢复 + 断档分段续拼，喂帧带 hint=估计位移）：
   - `STATUS_ACCEPTED` 已追加，工具条高度显示 `r.height`；
   - `STATUS_UNCHANGED` 静止帧，继续轮询（不要当结束退出）；
   - `STATUS_SMALL_PENDING` 位移 <8px 累积中，继续轮询；
   - `STATUS_ROLLED_BACK` / `STATUS_BELOW_HIGH_WATER` 用户回滚或未超高水位，
     已拼不删、高度不回退，继续轮询；
   - `STATUS_ALIGN_FAILED`（`!r.ok`）滚太快/重叠不足：红字提示向上滚回慢滚，
     锚帧保留，滚回重叠区自动恢复，不中止不丢已拼。
3. 完成：`accept_pending()` → `finish()` → 出口（复制/保存/贴图/标注）。
   高度上限 30000px 到顶自动完成。首帧即完成 = 普通框选截图。

## 自动捕获循环（工具条「自动滚动」按钮）

1. 用户框选区域（points）→ `scs_create` → `scs_backing_scale` 得 scale，
   像素宽高 = points × scale。
2. `scs_capture` 首帧 → `push(frame, 0)`。
3. 循环：`scs_scroll(step_points)` → 等 250-400ms 让滚动动画/惯性停稳 →
   `scs_capture` → `push(frame, round(step_points × scale))`。
   - step 建议 ≈ 视口高 50%（points），硬上限：`step_px ≤ content_h − min_overlap`，
     content_h 未知时按帧高 60% 估。步子太小（<10% 视口）白底页栏检测易多吸收，
     已有 max_fixed 护栏但仍不推荐。
   - hint 只是消歧先验（周期性重复行靠它），实测 shift 以核心回报为准；
     滚动方向符号首次实测校准一次（shim 头文件已注明）。
4. 停止条件：`r.ended` 连续 2 次（真到底；1 次可能是周期内容整周期位移，
   核心已用 hint 区分，但再确认一帧更稳），或 `!r.ok`（对齐失败：保留已拼部分，
   `finish` 仍可用，提示用户减小步长重试），或用户取消/高度上限
   （建议 cap 总高 30000px 防无限滚动页）。
5. `finish` → pixels 交编码层（PNG）/贴图/标注。

## 语义与边界（已验 / 已知限制）

- 栏检测在第一对真正移动的帧上做；顶/底栏可能多吸收周期性内容行
  （如重复列表行恰与位移成倍数），此时 top/bottom 回报值偏大但像素仍精确、
  栏仍只出现一份（repeated_rows 样本：bottom 报 72/真值 36，像素哈希全等）。
- 周期内容整周期位移时相邻帧完全相同：有 hint 时核心按 hint 推进
  （多候选完美匹配才采信，真到底时 hint 候选不匹配仍判 ended）；
  无 hint 时 `ambiguous=true` 明示，不静默猜。
- 首帧起全屏周期内容：位移先累积（pending），等非周期行进入画面后
  一次性对齐；累积位移须 < content_h − min_overlap，步长按上条控制即可。
- 动画元素/悬浮按钮/hover 在内容区会降低 matched/overlap，门 700‰ +
  次佳差距 40‰ 内可过；大面积动画（视频区）会
  对齐失败并 fail-closed，不拼错图，锚帧保留可恢复。
- 亚像素相位有效位移恰为 .5px 时整数位移 ±1 行固有歧义（取较小位移），
  接缝最多差 1 行；其余相位样本位移精确。
- 回滚后 finish：高度与底栏取高水位帧，不取最后一帧。
- 内存：核心常驻 = 已拼输出 + 前一帧 + 行哈希；finish 零拷贝交出输出。
- 耗时参考（Mac 实测）：1024×640×25 帧 → 6865px 高，含读文件共 0.13s。

## 离线验证

```sh
python3 gen_samples.py        # 生成 samples/*.bin（真值 JSON 已在仓内，bin 可复生）
blood test                    # 13/13（旧 7 + 容差/手动跟拍 6，种子属性 8 seed × 25 trial）
blood build -o stitch-bin
python3 verify.py             # 逐样本判定 13/13（旧 9 + 亚像素/噪声/hover/手动 4），写 verify-results.json
./stitch-bin samples/basic_const.bin /tmp/out.raw   # 单跑，打印 top/bottom/height/shifts/matched
```

BST1 容器格式（gen_samples.py / main.blood）：magic `BST1` + u32le
宽/高/帧数/flags/ignore_right + i32le 每帧 hint + RGBA8 帧序列。
捕获层调试时可同格式 dump 真帧，离线复现对齐问题。

## shim（shim/）

- `ScrollCaptureShim.h/.m`：C ABI，`scs_permission_status`（只查不弹）、
  `scs_prompt_permissions`（**仅用户动作调用**，触发 TCC）、
  `scs_create/destroy/backing_scale/capture/scroll`。
- `capture_service.blood.txt`：Blood `extern service` 绑定片段 + package.blood
  ffi 配置示例（集成时按钉版 `blood guide ffi` 复核字段拼写）。
- 已验：Mac clang 编译/链接通过，preflight 运行通（辅助功能已授权、
  录屏未授权），scale=2.0。未验（需 TCC 授权后用户一步）：真抓帧像素
  方向/色彩、滚动注入方向与实际位移、惯性滚动停稳时间。
