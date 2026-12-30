# 标注模块接口(集成岗必读)

Blood 小截图工具并行岗 C 交付。范围(用户 2026-12-29 22:40 定版):
**7 件**——矩形/箭头/画笔/马赛克/文字/序号/高亮;椭圆、直线不做。
颜色可选、线宽可选、撤销/重做(上限 100 步)。

## 文件

| 文件 | 作用 |
|---|---|
| `annotate.h/.c` | 数据模型 + 命令栈 + 软件光栅化渲染 + 序列化 + PNG 写出(C11,仅依赖 libm/zlib) |
| `annotate_blood_bridge.c` | Blood extern service 的扁平 C ABI(`ann_blood_*`) |
| `annotate.blood` | Blood 侧绑定声明 + package.blood ffi 声明清单(**未编译验证**,见下) |
| `annotate_text_shim.h/.m` | macOS CoreText 中文文字绘制(薄 ObjC,无 GUI/TCC) |
| `test_annotate.c` / `test_shim.m` | 自验(36 项 + 中文落墨) |
| `evidence/` | `annotate-7tools.png`(7/7)、`base.png`、`shim-cn.png`(中文) |

Mac 隔离目录:`~/blood-pilot-20261229/annotate/`(源码与证据同名副本)。

## 数据形态

- 底图/合成图:`AnnImage{w,h,px}`,RGBA8888 行优先,stride=w*4,
  坐标系底图像素、原点左上。Retina 截图按物理像素传,UI 坐标×scale 换算在集成层。
- 一件标注:`AnnItem`(类型/几何/颜色/线宽/文本/序号/马赛克块/字号),
  可序列化(ANN1 文本格式,UTF-8 百分号转义,往返恒等)。
- 文档:`AnnDoc` 持有标注列表 + 撤销/重做命令栈(add/delete/clear 三类命令)。
  序号件 number 由文档维护恒为 1..k:添加自动递增,删除后按序重排,
  撤销/重做后同样成立(属性测试锁死)。

## 集成流程

1. 截图得到底图 RGBA → 建 `AnnDoc`。
2. 工具栏交互(集成层 UI)把鼠标轨迹翻成标注件:
   - 矩形/马赛克:拖拽两角 → `ann_doc_add`(x0,y0,x1,y1,mosaic_block)
   - 箭头:起点→终点(箭头尖在终点)
   - 画笔/高亮:轨迹点列 pts(建议采样间隔 ≥2px,高亮默认宽 18 半透明黄)
   - 文字:点击落点 + 输入框文本(UTF-8)+ 字号
   - 序号:点击落点即加,编号自动
   - 颜色:预设 `ANN_PALETTE`(10 色)或 NSColorPanel 取色后以 AnnColor 传入
   - 线宽:预设 `ANN_WIDTHS`(2/3/5/8/12)或滑杆任意值
   - 撤销/重做:`ann_undo/ann_redo`,按钮可用态看 `ann_can_undo/redo`
3. 预览与导出同一路径:`ann_render(base,doc,out)`,再对含非 ASCII 的
   TEXT 件逐件 `ann_shim_draw_text()`(纯 ASCII 核心已画,勿重复)。
   预览可只在文档变更时重渲染全图(800×520 实测毫秒级,见 REPORT)。
4. 交接点:
   - 复制/保存:合成图 RGBA → 剪贴板(NSPasteboard 集成层)/ `ann_write_png`
   - 贴图置顶:合成图 RGBA 直接喂贴图岗窗口
   - OCR 取字:用**底图**(未标注)喂 OCR 岗,标注不污染识别
   - 长截图:拼接成品图作底图进本模块即可

## 工具栏 UI 建议(集成层实现)

横排图标条:矩形/箭头/画笔/马赛克/文字/序号/高亮 | 色板(10 色点+
取色按钮)| 线宽(5 档)| 撤销/重做 | 完成(复制)/保存/贴图/取消。
图标用内联 SVG/currentColor,不用 emoji(项目规矩)。

## Blood 接入

`annotate.blood` 按官方 extern service 模式写;package.blood 的
`ffi: Ffi{}` 声明(symbols/c_sources/libs/frameworks)已列在该文件尾部注释。
**未编译验证**:Blood 本体由 OCR 岗隔离安装,集成岗须用钉死版本实编译,
签名/切片约定出入以编译器报错为准改 `annotate.blood` 与 bridge。
C 核心本身已在 Linux 与 macOS arm64 clang 双端实测 36/36。

## 已知边界

- 核心笔画字体仅 ASCII/数字(小写映射大写);中文走 CoreText shim,
  字形为 PingFangSC,回退 Helvetica。
- 马赛克采样其绘制时刻的当前画布(含先前标注),块边长可选(默认 12)。
- 高亮 alpha 上限 110(强制半透明),宽度下限 10。
- 真人鼠标绘制手感(轨迹平滑、拖拽预览)未验,留最后真人实测。
