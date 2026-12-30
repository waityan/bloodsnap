/* test_shim.m - macOS 无头验证 CoreText 中文绘制(不弹窗、不需 TCC)
 * 编译: clang -O2 -o test_shim annotate.c annotate_text_shim.m test_shim.m
 *       -framework CoreText -framework CoreGraphics -framework Foundation -lz
 * 用法: ./test_shim out.png */
#include "annotate.h"
#include "annotate_text_shim.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

int main(int argc,char **argv){
    const char *out=argc>1?argv[1]:"shim-cn.png";
    int w=640,h=200;
    AnnImage base={w,h,malloc((size_t)w*h*4)};
    for(int i=0;i<w*h;i++){
        base.px[i*4]=240;base.px[i*4+1]=244;base.px[i*4+2]=248;base.px[i*4+3]=255;
    }
    AnnDoc *d=ann_doc_new();
    AnnItem tx; ann_item_defaults(&tx,ANN_TEXT);
    tx.x0=30;tx.y0=30;tx.text="中文标注测试 123";tx.font_size=44;
    tx.color=(AnnColor){255,59,48,255};
    ann_doc_add(d,&tx);
    AnnItem r; ann_item_defaults(&r,ANN_RECT);
    r.x0=20;r.y0=20;r.x1=620;r.y1=110;r.width=3;
    ann_doc_add(d,&r);
    AnnImage img={w,h,malloc((size_t)w*h*4)};
    ann_render(&base,d,&img); /* 核心画框+ASCII 占位 */
    int need=ann_shim_text_needs_coretext(tx.text);
    int ok=need&&ann_shim_draw_text(&img,tx.x0,tx.y0,tx.text,tx.color,tx.font_size);
    long diff=0;
    for(int i=0;i<w*h;i++)
        if(memcmp(&base.px[i*4],&img.px[i*4],3)!=0) diff++;
    int png=ann_write_png(out,&img);
    printf("needs_coretext=%d draw_ok=%d diff_px=%ld png=%d -> %s\n",
           need,ok,diff,png,out);
    return (ok&&png&&diff>1000)?0:1;
}
