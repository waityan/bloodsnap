# 件2 长截图拼接引擎 — 自验报告（2026-12-29）

结论：**达标**。纯 Blood 拼接核心 + ObjC 捕获 shim 接口完成，离线样本
9/9、属性测试 6/6，VM 与 Mac 双平台同结果。真滚动实测只差 TCC 授权
一步（按令未自行触发）。

## 环境

- Blood 钉版 0.0.26（2026-12-28 发布，pre-alpha）。install.sh 先核后装：
  SHA-256 fail-closed、支持 `--version/--root`；脚本哈希 VM/Mac 一致
  `29e42b57…`。VM 隔离 `~/blood-pilot-vm/toolchain`（261MB），
  Mac 隔离 `~/blood-pilot-stitch/toolchain`（240MB），未动现装
  OCRSnap/PixPin，未碰 `~/.blood`（件1 若装互不干扰）。
- Mac：macOS 27.0 arm64，磁盘余 8.0Gi（装后）；样本 bin 用后已删。

## 逐样本判定（verify.py，VM 与 Mac 一致）

判定口径：exit 0 + 高度精确 + shifts 精确 + 输出像素 sha256 等于真值
（clean 样本另与独立页面真值比对）。真值由 gen_samples.py 生成，
Mac 上复生 bin 后哈希仍全等（跨平台确定性）。

| 样本 | 帧 | 高度 | 栏 top/bottom | 结果 |
|---|---|---|---|---|
| basic_const 等速 | 12 | 1800/1800 | 48/48+36/36 | PASS |
| variable_speed 变速 20-310px | 11 | 1860/1860 | 48/48+36/36 | PASS |
| repeated_rows 周期行+hint | 9 | 1368/1368 | 48/48+72/36 多吸收 | PASS（像素全等） |
| scrollbar_anim_clock 滚动条+动画+时钟 | 9 | 1600/1600 | 48/48+36/36 | PASS（matched 232/256） |
| end_of_scroll 到底帧×2 | 6 | 930/930 | 48/48+36/36 | PASS |
| tiny_scroll 小位移 | 3 | 408/408 | 32/32+24/24 | PASS |
| blank_gap 大白区 | 10 | 1650/1650 | 48/48+36/36 | PASS |
| no_hints 无先验 | 6 | 1130/1130 | 48/48+36/36 | PASS |
| large_perf 1024×640 | 25 | 6865/6865 | 56/56+40/40 | PASS |

**9/9 通过；栏高精确 8/9**（repeated_rows 底栏多吸收 36 行周期行，
原理上与固定栏不可区分，像素/高度/shifts 仍精确，栏只出现一份）。

## 属性测试（blood test，VM/Mac 均 6/6）

- invariants：8 seed × 25 trial = 200 次随机滚动，高度恒等式
  top+content+Σshift+bottom、内容行序逐行解码精确无重复无缺口、
  栏标记行只在栏区、shifts 逐帧精确、matched==overlap。
- determinism / end_of_scroll（hint 说动了但页没动仍判 ended）/
  periodic（pending 累积+hints 消歧；无 hint 报 ambiguous）/
  unalignable fail-closed / single frame。

## 耗时 / 内存 / 体积

- large_perf（1024×640、25 帧、输出 1024×6865）：Mac 0.127s，
  VM 0.30-0.40s（5 次，含读 65MB 容器文件）；VM 驱动峰值 RSS 117MB
  （容器全读 65MB + 输出 28MB 为主；核心增量常驻 = 输出+前帧+哈希，
  finish 零拷贝）。
- 二进制：Mac 253KB / VM 204KB（整个离线驱动，核心更小）——
  对 <5MB 目标余量充足。Blood 工具链本身 240MB 是开发期成本，
  不进交付物；Mac 磁盘紧张时试点后可删隔离目录。

## 施工中发现并修复的真问题（自验价值）

1. 周期内容整周期位移 → 相邻帧全同误判到底。修：相同帧时 hint
   候选完美且多候选歧义才按 hint 推进；真到底 hint 候选不匹配
   仍判 ended。首帧全周期时位移 pending 累积。
2. 小步滚动时容差栏检测多吸收相似内容行，content 区被吃到
   无重叠可用。修：顶+底栏总高默认 ≤ 帧高 25% 护栏（可调），
   容差度量改平均绝对差。
3. finish 改 move 零拷贝，避免输出翻倍内存。

## shim 状态

- 编译/链接/preflight 在 Mac 实测通过（clang -Wall -Wextra 无警告）；
  permission_status=2（辅助功能已授权、录屏未授权），scale=2.0，
  未触发任何 TCC 弹窗，未抓帧、未注入滚动。
- 接口说明见 README.md（捕获循环、停止条件、步长上限、失败语义），
  Blood 绑定片段 shim/capture_service.blood.txt。

## 未验项（TCC 授权后用户一步，再验）

1. 真抓帧像素方向/色彩（bitmap context 顶行在前为预期，首帧与
   已知区域比对一次）。
2. CGEvent 滚动方向符号与实际位移 vs hint（惯性/平滑滚动下
   停稳等待 250-400ms 是否够，Safari/Chrome/原生 App 各一）。
3. Retina 下 ignore_right_px 取值（滚动条实际像素宽）。
4. 真实页面大面积动画/懒加载图片导致的 matched 下降幅度。

## 文件

core.blood（核心）/ core_tests.blood / main.blood（离线驱动）/
gen_samples.py / verify.py / samples/*.json（真值，bin 可复生）/
shim/ / README.md（集成接口）/ verify-results.json。
Mac 副本 ~/blood-pilot-stitch/stitch（源码+二进制，样本 bin 已删）。
