/* annotate_blood_bridge.c - Blood extern service 的 C 侧扁平 ABI
 * 与 annotate.blood 一一对应。句柄以 u64 传递; Blood 切片 [T] 以
 * ptr+len 传递。rgba 打包: r<<24|g<<16|b<<8|a。 */
#include "annotate.h"
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static AnnColor unpack(uint32_t v){
    return (AnnColor){(uint8_t)(v>>24),(uint8_t)(v>>16),(uint8_t)(v>>8),(uint8_t)v};
}
uint64_t ann_blood_doc_new(void){ return (uint64_t)(uintptr_t)ann_doc_new(); }
void ann_blood_doc_free(uint64_t d){ ann_doc_free((AnnDoc*)(uintptr_t)d); }
int32_t ann_blood_doc_count(uint64_t d){
    return ann_doc_count((const AnnDoc*)(uintptr_t)d);
}
int32_t ann_blood_add_shape(uint64_t d,int32_t tool,double x0,double y0,
                            double x1,double y1,uint32_t rgba,double width,
                            int32_t mosaic_block,double font_size){
    AnnItem it; ann_item_defaults(&it,(AnnTool)tool);
    it.x0=(float)x0;it.y0=(float)y0;it.x1=(float)x1;it.y1=(float)y1;
    it.color=unpack(rgba);it.width=(float)width;
    it.mosaic_block=mosaic_block;it.font_size=(float)font_size;
    return ann_doc_add((AnnDoc*)(uintptr_t)d,&it);
}
int32_t ann_blood_add_polyline(uint64_t d,int32_t tool,const double *pts,
                               uint64_t nvalues,uint32_t rgba,double width){
    int npts=(int)(nvalues/2);
    if(npts<1) return -1;
    float *fp=malloc(sizeof(float)*2*npts);
    if(!fp) return -1;
    for(int i=0;i<2*npts;i++) fp[i]=(float)pts[i];
    AnnItem it; ann_item_defaults(&it,(AnnTool)tool);
    it.pts=fp;it.npts=npts;it.color=unpack(rgba);it.width=(float)width;
    int r=ann_doc_add((AnnDoc*)(uintptr_t)d,&it);
    free(fp);
    return r;
}
int32_t ann_blood_add_text(uint64_t d,double x,double y,const uint8_t *utf8,
                           uint64_t len,uint32_t rgba,double font_size){
    char *s=malloc(len+1); if(!s) return -1;
    memcpy(s,utf8,len); s[len]=0;
    AnnItem it; ann_item_defaults(&it,ANN_TEXT);
    it.x0=(float)x;it.y0=(float)y;it.text=s;
    it.color=unpack(rgba);it.font_size=(float)font_size;
    int r=ann_doc_add((AnnDoc*)(uintptr_t)d,&it);
    free(s);
    return r;
}
int32_t ann_blood_delete(uint64_t d,int32_t index){
    return ann_doc_delete((AnnDoc*)(uintptr_t)d,index);
}
void ann_blood_clear(uint64_t d){ ann_doc_clear((AnnDoc*)(uintptr_t)d); }
int32_t ann_blood_undo(uint64_t d){ return ann_undo((AnnDoc*)(uintptr_t)d); }
int32_t ann_blood_redo(uint64_t d){ return ann_redo((AnnDoc*)(uintptr_t)d); }
void ann_blood_render(uint64_t d,const uint8_t *base,uint64_t base_len,
                      uint8_t *out,uint64_t out_len,int32_t w,int32_t h){
    if(base_len<(uint64_t)w*h*4||out_len<(uint64_t)w*h*4) return;
    AnnImage b={w,h,(uint8_t*)base},o={w,h,out};
    ann_render(&b,(const AnnDoc*)(uintptr_t)d,&o);
}
int32_t ann_blood_write_png(const uint8_t *path,uint64_t path_len,
                            const uint8_t *px,uint64_t px_len,
                            int32_t w,int32_t h){
    if(px_len<(uint64_t)w*h*4) return 0;
    char *p=malloc(path_len+1); if(!p) return 0;
    memcpy(p,path,path_len); p[path_len]=0;
    AnnImage im={w,h,(uint8_t*)px};
    int r=ann_write_png(p,&im);
    free(p);
    return r;
}
