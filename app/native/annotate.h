/* annotate.h - Blood 小截图工具标注模块 C ABI
 * 工具 8 件: 矩形/椭圆/箭头/画笔/马赛克/文字/序号/高亮
 * (椭圆 2026-12-30 11:17 用户追加; 直线仍不做)。颜色/线宽可选, 撤销/重做保留。
 * 设计: 标注数据模型与渲染分离; 本核心是纯软件光栅化(无 GUI/TCC 依赖),
 * Blood 侧经 extern service 调本 ABI; 中文文字在 macOS 上由
 * annotate_text_shim.m(CoreText)覆盖绘制, 本核心内置矢量笔画字体作
 * ASCII/数字回退(小写映射大写)。
 * 坐标系: 底图像素坐标, 原点左上, x 右 y 下。颜色 RGBA8888。
 */
#ifndef ANNOTATE_H
#define ANNOTATE_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct { int w, h; uint8_t *px; } AnnImage; /* RGBA, row-major, stride=w*4 */
typedef struct { uint8_t r, g, b, a; } AnnColor;

typedef enum {
    ANN_RECT = 0,   /* 矩形: x0,y0-x1,y1 边框 */
    ANN_ARROW,      /* 箭头: x0,y0 起点 -> x1,y1 箭头尖 */
    ANN_PEN,        /* 画笔: pts 折线 */
    ANN_MOSAIC,     /* 马赛克: x0,y0-x1,y1 区域像素块化, mosaic_block=块边长 */
    ANN_TEXT,       /* 文字: x0,y0 左上, text UTF-8, font_size 字高 px */
    ANN_NUMBER,     /* 序号: x0,y0 圆心, number 由文档自动赋值 */
    ANN_HIGHLIGHT,  /* 高亮: pts 折线, 半透明粗涂抹 */
    ANN_ELLIPSE     /* 椭圆: x0,y0-x1,y1 外接框边框(Shift 锁正圆由 UI 层钳制) */
} AnnTool;
#define ANN_TOOL_COUNT 8

typedef struct {
    AnnTool tool;
    float x0, y0, x1, y1;
    float *pts; int npts;       /* PEN/HIGHLIGHT: x,y 交替 */
    AnnColor color;
    float width;                /* 线宽 px */
    char *text;                 /* TEXT: UTF-8, 可为 NULL */
    int number;                 /* NUMBER: 文档维护, 恒为 1..k 顺序 */
    int mosaic_block;           /* MOSAIC: 块边长 px, >=2 */
    int filled;                 /* RECT/ELLIPSE: 1=填充 0=描边(2026-12-30 用户追加) */
    float font_size;            /* TEXT/NUMBER: 字高 px */
} AnnItem;

#define ANN_HISTORY_CAP 100     /* 撤销栈上限(步), 超出丢最旧 */

typedef struct AnnDoc AnnDoc;

AnnDoc *ann_doc_new(void);
void ann_doc_free(AnnDoc *d);
int ann_doc_count(const AnnDoc *d);
const AnnItem *ann_doc_item(const AnnDoc *d, int i);

/* 添加一件标注(深拷贝入文档)。NUMBER 的 number 字段忽略, 自动取
 * 现有序号数+1。添加后清空 redo 栈。返回新件下标, 失败 -1。 */
int ann_doc_add(AnnDoc *d, const AnnItem *it);
/* 批量添加 n 件为一条撤销命令（自动脱敏整批一次撤销/重做）。
   返回首件下标, 失败 -1（失败时文档不变）。 */
int ann_doc_add_batch(AnnDoc *d, const AnnItem *items, int n);
/* 删除第 i 件; 序号件删除后其余序号按文档顺序重排为 1..k。 */
int ann_doc_delete(AnnDoc *d, int i);
/* 替换第 i 件(深拷贝; 文字编辑/移动/改色/改字号共用), 可撤销/重做。
   NUMBER 件替换后序号按文档顺序重排。成功 1。 */
int ann_doc_replace(AnnDoc *d, int i, const AnnItem *it);
/* 拖动中的瞬时移位(不入历史); 松手后用 ann_doc_commit_replace
   以拖动前副本 before 入一条撤销命令。 */
int ann_doc_set_pos_transient(AnnDoc *d, int i, float x0, float y0);
int ann_doc_commit_replace(AnnDoc *d, int i, const AnnItem *before);
void ann_doc_clear(AnnDoc *d);
int ann_undo(AnnDoc *d);       /* 成功 1, 无可撤销 0 */
int ann_redo(AnnDoc *d);
int ann_can_undo(const AnnDoc *d);
int ann_can_redo(const AnnDoc *d);

/* 渲染: out 须与 base 同尺寸且 px 已分配; out = base + 全部标注
 * (按文档顺序叠加; 马赛克采样其绘制时刻的当前画布)。确定性:
 * 同文档同底图两次渲染像素恒等。 */
void ann_render(const AnnImage *base, const AnnDoc *d, AnnImage *out);

/* 序列化: 文本格式 ANN2(ANN1 旧档可读, filled=0), 一行一件, UTF-8 文本百分号转义。
 * ann_serialize 返回 malloc 字符串(调用方 free); ann_parse 解析到
 * 空文档, 成功 1。往返恒等: serialize(parse(serialize(d))) == serialize(d)。 */
char *ann_serialize(const AnnDoc *d);
int ann_parse(AnnDoc *d, const char *s);

/* 预设色板与线宽(UI 直接用; 取色器由集成层 AppKit NSColorPanel 提供,
 * 选出的颜色以 AnnColor 传入即可, 核心不限制颜色取值)。 */
extern const AnnColor ANN_PALETTE[];
extern const int ANN_PALETTE_COUNT;
extern const float ANN_WIDTHS[];
extern const int ANN_WIDTHS_COUNT;

/* 工具默认参数填充(颜色红/线宽3/字号28/马赛克块12/高亮宽18半透明黄) */
void ann_item_defaults(AnnItem *it, AnnTool tool);
void ann_item_free_contents(AnnItem *it); /* 释放 pts/text 并置空 */

/* ---- 自动脱敏敏感串扫描（借鉴批B, 2026-12-31）----
 * 纯本地字符串扫描, 无网络/文件副作用。输入一行 OCR 文本(UTF-8),
 * 输出命中字节区间 [start,end)。防误伤: 银行卡 Luhn+首位 3-6,
 * 身份证 GB11643 校验位+出生日期合法, 手机号 1[3-9] 号段,
 * IP 四段 0-255 且无前导零, 普通数字串(订单号/金额/日期)不命中。
 * 重叠命中按优先级消解(身份证>API key>邮箱>银行卡>手机号>IP)。 */
typedef enum {
    ANN_SENS_EMAIL = 0, ANN_SENS_CARD, ANN_SENS_IP,
    ANN_SENS_APIKEY, ANN_SENS_PHONE, ANN_SENS_IDCARD,
    ANN_SENS_COUNT
} AnnSensKind;
typedef struct { int kind; int start; int end; } AnnSensHit;
/* 返回命中数(写入 out 至多 cap 件, 按 start 升序)。 */
int ann_sens_scan(const char *utf8, AnnSensHit *out, int cap);
const char *ann_sens_kind_name(int kind); /* email/card/ip/apikey/phone/idcard */

/* PNG 写出(zlib), 成功 1。证据图与保存文件共用。 */
int ann_write_png(const char *path, const AnnImage *img);

#ifdef __cplusplus
}
#endif
#endif
