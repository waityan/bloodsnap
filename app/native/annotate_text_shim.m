/* annotate_text_shim.m - CoreText 绘制 UTF-8(含中文)进 RGBA 缓冲
 * 编译: clang -c annotate_text_shim.m -framework CoreText -framework CoreGraphics
 * 无 GUI 窗口、无 TCC 依赖, 可在后台进程调用。 */
#import <Foundation/Foundation.h>
#import <CoreText/CoreText.h>
#import <CoreGraphics/CoreGraphics.h>
#include "annotate_text_shim.h"
#include <string.h>

int ann_shim_text_needs_coretext(const char *utf8){
    if(!utf8) return 0;
    for(const unsigned char *p=(const unsigned char*)utf8;*p;p++)
        if(*p>=0x80) return 1;
    return 0;
}

int ann_shim_draw_text(AnnImage *img,float x,float y,const char *utf8,
                       AnnColor color,float font_size){
    if(!img||!img->px||!utf8||!utf8[0]) return 0;
    @autoreleasepool{
        CGColorSpaceRef cs=CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx=CGBitmapContextCreate(
            img->px,img->w,img->h,8,(size_t)img->w*4,cs,
            kCGImageAlphaPremultipliedLast|kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(cs);
        if(!ctx) return 0;
        /* 缓冲为左上原点; CG 默认左下原点, 翻转 y 轴 */
        CGContextTranslateCTM(ctx,0,img->h);
        CGContextScaleCTM(ctx,1,-1);

        NSString *str=[NSString stringWithUTF8String:utf8];
        if(!str){ CGContextRelease(ctx); return 0; }
        CTFontRef font=CTFontCreateWithName(CFSTR("PingFangSC-Regular"),
                                            font_size,NULL);
        if(!font) font=CTFontCreateWithName(CFSTR("Helvetica"),font_size,NULL);
        CGColorRef cg=CGColorCreateGenericRGB(color.r/255.0,color.g/255.0,
                                              color.b/255.0,color.a/255.0);
        NSDictionary *attrs=@{
            (id)kCTFontAttributeName:(__bridge id)font,
            (id)kCTForegroundColorAttributeName:(__bridge id)cg,
        };
        NSAttributedString *as=[[NSAttributedString alloc]
            initWithString:str attributes:attrs];
        CTLineRef line=CTLineCreateWithAttributedString(
            (__bridge CFAttributedStringRef)as);
        CGFloat ascent=CTFontGetAscent(font);
        /* y 为字顶; 基线 = y + ascent; 翻转坐标系下文字需再翻一次 */
        CGContextSaveGState(ctx);
        CGContextTranslateCTM(ctx,x,y+ascent);
        CGContextScaleCTM(ctx,1,-1);
        CGContextSetTextPosition(ctx,0,0);
        CTLineDraw(line,ctx);
        CGContextRestoreGState(ctx);
        CFRelease(line);
        CGColorRelease(cg);
        CFRelease(font);
        CGContextRelease(ctx);
        return 1;
    }
}
