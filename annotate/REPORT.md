# 标注模块自验报告(并行岗 C)

日期:2026-12-29。范围:7 件(矩形/箭头/画笔/马赛克/文字/序号/高亮,
用户 22:40 定版,椭圆/直线砍)+ 颜色/线宽可选 + 撤销/重做(上限 100 步)。

## 结论

标注渲染核心完成并双端实测通过,可交集成岗。Blood 绑定层已按官方
FFI 文档写好但未编译验证(Blood 本体由 OCR 岗隔离安装,当时隔离目录
尚无可用 blood 二进制),集成时实编译修正。

## 实测数字(分母齐全)

- 单元/属性测试 **36/36** 通过,Linux VM(cc)与 Mac arm64
  (clang 21.0.0,macOS 27.0)各跑一遍,结果一致。整套含 600 步随机
  操作属性测试与多次全图渲染,VM 耗时 0.18s。
- 7/7 工具逐件离屏渲染可见(单件 vs 底图差异像素):
  矩形 2960 / 箭头 1238 / 画笔 1617 / 马赛克 17844 / 文字 3084 /
  序号 1828 / 高亮 8548,阈值 >200 全部过。证据图亲看核对:
  `evidence/annotate-7tools.png`(序号 1、2 两枚)。
- 撤销/重做往返像素恒等:undo 8/8 后渲染 == 底图哈希,redo 8/8 后
  == 全标注哈希;clear+undo 恢复像素恒等;新编辑清空 redo。
- 序号:自动 1..4、删 2 号重排 1..3、undo 恢复 1..4;600 步随机
  add/delete/undo/redo/clear 后序号恒 1..k、序列化往返恒等。
- 序列化:含中文文本(`中文标注 test %&`)往返字符串与渲染双恒等。
- 历史上限:加 130 件只能 undo 100 步,上限生效。
- 马赛克块内颜色恒定、高亮半透明(像素介于底图与标注色之间)、
  线宽 10 vs 2 差异像素 >2 倍。
- 中文文字:Mac 无头 CoreText shim 实测 `中文标注测试 123` 落墨
  11188px,证据 `evidence/shim-cn.png` 亲看无重复绘制
  (首版核心 ASCII 重复画 123 已修复:含非 ASCII 整件交 shim)。
- 模块体积:Mac arm64 -O2 目标文件 __TEXT 段 annotate.o 12597B +
  bridge 1004B + shim 725B ≈ **14.3KB** 代码;对 <5MB 总目标可忽略。
  源码合计 46.8KB(含测试)。

## 证据路径

- VM:`~/workspace/blood-screenshot-pilot/annotate/`
  (annotate.h/.c、annotate_blood_bridge.c、annotate.blood、
  annotate_text_shim.h/.m、test_annotate.c、test_shim.m、Makefile、
  README.md、evidence/ 三图)
- Mac 隔离:`~/blood-pilot-20261229/annotate/`(同名源码+证据+二进制
  test_annotate 53008B、test_shim 70920B)
- 复跑:`make test`(VM/Mac 通用);Mac 中文:
  `clang -O2 -o test_shim annotate.c annotate_text_shim.m test_shim.m
  -framework CoreText -framework CoreGraphics -framework Foundation -lz
  && ./test_shim evidence/shim-cn.png`

## 未验项

1. Blood 绑定未编译验证(等 OCR 岗 Blood 钉死版;语法按
   useblood.dev 2026-12-25 extern service 文档)。
2. 真人鼠标绘制手感、拖拽实时预览、工具栏 UI——集成层实现后
   随全工具真人实测(TCC 授权那一步一起)。
3. Retina scale 坐标换算在集成层,核心只认底图像素。

## 下一件

集成岗:并入主包(package.blood ffi 声明见 annotate.blood 尾注),
工具栏 UI 按 README 建议布局,渲染后对含中文 TEXT 件补
ann_shim_draw_text。标注岗无后续阻塞件。
