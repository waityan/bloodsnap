/* annotate_text_shim.h - macOS CoreText 文字绘制 shim(薄 ObjC)
 * C 核心的笔画字体只覆盖 ASCII/数字; 中文等 CJK 文字由本 shim
 * 用 CoreText 直接画进同一块 RGBA 缓冲。集成层渲染流程:
 *   1. ann_render() 画全部标注(纯 ASCII 文字核心直接画;
 *      含非 ASCII 的文字件核心整件跳过不落墨)
 *   2. 遍历文档中 TEXT 件, 对 ann_shim_text_needs_coretext()==1 的
 *      逐件调 ann_shim_draw_text() 整串绘制(同位置同字高)
 */
#ifndef ANNOTATE_TEXT_SHIM_H
#define ANNOTATE_TEXT_SHIM_H
#include "annotate.h"
#ifdef __cplusplus
extern "C" {
#endif
/* 文本含非 ASCII 字符返回 1 */
int ann_shim_text_needs_coretext(const char *utf8);
/* 在 img 上以 (x,y) 为左上、font_size 为字高绘制 UTF-8 文本。
 * 成功 1。仅 macOS 可用; 其他平台链接时用 annotate_text_shim_stub.c。 */
int ann_shim_draw_text(AnnImage *img, float x, float y, const char *utf8,
                       AnnColor color, float font_size);
#ifdef __cplusplus
}
#endif
#endif
