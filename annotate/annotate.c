#include "annotate.h"
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdio.h>
#include <zlib.h>

const AnnColor ANN_PALETTE[] = {
    {255,59,48,255},{255,149,0,255},{255,204,0,255},{52,199,89,255},
    {0,122,255,255},{175,82,222,255},{255,45,85,255},{0,0,0,255},
    {255,255,255,255},{142,142,147,255}
};
const int ANN_PALETTE_COUNT = 10;
const float ANN_WIDTHS[] = {2,3,5,8,12};
const int ANN_WIDTHS_COUNT = 5;

void ann_item_defaults(AnnItem *it, AnnTool tool){
    memset(it,0,sizeof *it);
    it->tool=tool;
    it->color=(AnnColor){255,59,48,255};
    it->width=3; it->font_size=28; it->mosaic_block=12;
    if(tool==ANN_HIGHLIGHT){ it->color=(AnnColor){255,214,10,110}; it->width=18; }
}
void ann_item_free_contents(AnnItem *it){
    free(it->pts); free(it->text); it->pts=NULL; it->text=NULL; it->npts=0;
}
static int item_clone(AnnItem *dst,const AnnItem *src){
    *dst=*src; dst->pts=NULL; dst->text=NULL;
    if(src->npts>0){
        dst->pts=malloc(sizeof(float)*2*src->npts);
        if(!dst->pts) return 0;
        memcpy(dst->pts,src->pts,sizeof(float)*2*src->npts);
    }
    if(src->text){
        size_t n=strlen(src->text)+1;
        dst->text=malloc(n); if(!dst->text){free(dst->pts);dst->pts=NULL;return 0;}
        memcpy(dst->text,src->text,n);
    }
    return 1;
}

/* ---- 文档与命令栈 ---- */
typedef enum { CMD_ADD, CMD_DELETE, CMD_CLEAR, CMD_REPLACE } CmdKind;
typedef struct {
    CmdKind kind; int index;
    AnnItem item;               /* ADD/DELETE: 该件副本; REPLACE: 改前副本 */
    AnnItem item2;              /* REPLACE: 改后副本 */
    AnnItem *cleared; int ncleared; /* CLEAR: 全部件副本 */
} Cmd;

struct AnnDoc {
    AnnItem *items; int n, cap;
    Cmd *undo; int nundo, capundo;
    Cmd *redo; int nredo, capredo;
};

static void cmd_free(Cmd *c){
    ann_item_free_contents(&c->item);
    ann_item_free_contents(&c->item2);
    for(int i=0;i<c->ncleared;i++) ann_item_free_contents(&c->cleared[i]);
    free(c->cleared); c->cleared=NULL; c->ncleared=0;
}
static int stack_push(Cmd **arr,int *n,int *cap,Cmd *c,int enforce_cap){
    if(*n>=*cap){
        int nc=*cap?*cap*2:16;
        Cmd *na=realloc(*arr,sizeof(Cmd)*nc);
        if(!na) return 0;
        *arr=na; *cap=nc;
    }
    (*arr)[(*n)++]=*c;
    if(enforce_cap && *n>ANN_HISTORY_CAP){
        cmd_free(&(*arr)[0]);
        memmove(*arr,*arr+1,sizeof(Cmd)*(*n-1));
        (*n)--;
    }
    return 1;
}
static void stack_clear(Cmd *arr,int *n){
    for(int i=0;i<*n;i++) cmd_free(&arr[i]);
    *n=0;
}

AnnDoc *ann_doc_new(void){ return calloc(1,sizeof(AnnDoc)); }
void ann_doc_free(AnnDoc *d){
    if(!d) return;
    for(int i=0;i<d->n;i++) ann_item_free_contents(&d->items[i]);
    free(d->items);
    stack_clear(d->undo,&d->nundo); free(d->undo);
    stack_clear(d->redo,&d->nredo); free(d->redo);
    free(d);
}
int ann_doc_count(const AnnDoc *d){ return d?d->n:0; }
const AnnItem *ann_doc_item(const AnnDoc *d,int i){
    return (d&&i>=0&&i<d->n)?&d->items[i]:NULL;
}
int ann_can_undo(const AnnDoc *d){ return d&&d->nundo>0; }
int ann_can_redo(const AnnDoc *d){ return d&&d->nredo>0; }

static void renumber(AnnDoc *d){
    int k=0;
    for(int i=0;i<d->n;i++)
        if(d->items[i].tool==ANN_NUMBER) d->items[i].number=++k;
}
static int doc_insert(AnnDoc *d,int idx,const AnnItem *it){
    if(d->n>=d->cap){
        int nc=d->cap?d->cap*2:16;
        AnnItem *na=realloc(d->items,sizeof(AnnItem)*nc);
        if(!na) return 0;
        d->items=na; d->cap=nc;
    }
    memmove(&d->items[idx+1],&d->items[idx],sizeof(AnnItem)*(d->n-idx));
    if(!item_clone(&d->items[idx],it)){
        memmove(&d->items[idx],&d->items[idx+1],sizeof(AnnItem)*(d->n-idx));
        return 0;
    }
    d->n++; renumber(d); return 1;
}
static void doc_remove(AnnDoc *d,int idx){
    ann_item_free_contents(&d->items[idx]);
    memmove(&d->items[idx],&d->items[idx+1],sizeof(AnnItem)*(d->n-idx-1));
    d->n--; renumber(d);
}

int ann_doc_add(AnnDoc *d,const AnnItem *it){
    if(!d||!it) return -1;
    Cmd c; memset(&c,0,sizeof c); c.kind=CMD_ADD; c.index=d->n;
    if(!item_clone(&c.item,it)) return -1;
    if(!doc_insert(d,d->n,it)){ cmd_free(&c); return -1; }
    /* 命令副本的序号同步为文档赋值后的值, redo 时保持一致 */
    c.item.number=d->items[d->n-1].number;
    stack_clear(d->redo,&d->nredo);
    if(!stack_push(&d->undo,&d->nundo,&d->capundo,&c,1)){ cmd_free(&c); return -1; }
    return d->n-1;
}
int ann_doc_delete(AnnDoc *d,int i){
    if(!d||i<0||i>=d->n) return 0;
    Cmd c; memset(&c,0,sizeof c); c.kind=CMD_DELETE; c.index=i;
    if(!item_clone(&c.item,&d->items[i])) return 0;
    doc_remove(d,i);
    stack_clear(d->redo,&d->nredo);
    if(!stack_push(&d->undo,&d->nundo,&d->capundo,&c,1)){ cmd_free(&c); return 0; }
    return 1;
}
static int doc_set_item(AnnDoc *d,int idx,const AnnItem *it){
    AnnItem clone;
    if(!item_clone(&clone,it)) return 0;
    ann_item_free_contents(&d->items[idx]);
    d->items[idx]=clone;
    renumber(d);
    return 1;
}
int ann_doc_replace(AnnDoc *d,int i,const AnnItem *it){
    if(!d||!it||i<0||i>=d->n) return 0;
    Cmd c; memset(&c,0,sizeof c); c.kind=CMD_REPLACE; c.index=i;
    if(!item_clone(&c.item,&d->items[i])) return 0;
    if(!doc_set_item(d,i,it)){ cmd_free(&c); return 0; }
    if(!item_clone(&c.item2,&d->items[i])){ cmd_free(&c); return 0; }
    stack_clear(d->redo,&d->nredo);
    if(!stack_push(&d->undo,&d->nundo,&d->capundo,&c,1)){ cmd_free(&c); return 0; }
    return 1;
}
int ann_doc_set_pos_transient(AnnDoc *d,int i,float x0,float y0){
    if(!d||i<0||i>=d->n) return 0;
    float dx=x0-d->items[i].x0, dy=y0-d->items[i].y0;
    d->items[i].x0=x0; d->items[i].y0=y0;
    d->items[i].x1+=dx; d->items[i].y1+=dy;
    return 1;
}
int ann_doc_commit_replace(AnnDoc *d,int i,const AnnItem *before){
    if(!d||!before||i<0||i>=d->n) return 0;
    Cmd c; memset(&c,0,sizeof c); c.kind=CMD_REPLACE; c.index=i;
    if(!item_clone(&c.item,before)) return 0;
    if(!item_clone(&c.item2,&d->items[i])){ cmd_free(&c); return 0; }
    stack_clear(d->redo,&d->nredo);
    if(!stack_push(&d->undo,&d->nundo,&d->capundo,&c,1)){ cmd_free(&c); return 0; }
    return 1;
}
void ann_doc_clear(AnnDoc *d){
    if(!d||d->n==0) return;
    Cmd c; memset(&c,0,sizeof c); c.kind=CMD_CLEAR; c.ncleared=d->n;
    c.cleared=malloc(sizeof(AnnItem)*d->n);
    if(!c.cleared) return;
    for(int i=0;i<d->n;i++)
        if(!item_clone(&c.cleared[i],&d->items[i])){ c.ncleared=i; cmd_free(&c); return; }
    for(int i=0;i<d->n;i++) ann_item_free_contents(&d->items[i]);
    d->n=0;
    stack_clear(d->redo,&d->nredo);
    if(!stack_push(&d->undo,&d->nundo,&d->capundo,&c,1)) cmd_free(&c);
}

static int apply_inverse(AnnDoc *d,Cmd *c){ /* undo 方向 */
    switch(c->kind){
    case CMD_ADD: if(c->index<d->n) doc_remove(d,c->index); return 1;
    case CMD_DELETE: return doc_insert(d,c->index,&c->item);
    case CMD_REPLACE:
        return c->index<d->n ? doc_set_item(d,c->index,&c->item) : 0;
    case CMD_CLEAR:
        for(int i=0;i<c->ncleared;i++)
            if(!doc_insert(d,d->n,&c->cleared[i])) return 0;
        return 1;
    }
    return 0;
}
static int apply_forward(AnnDoc *d,Cmd *c){ /* redo 方向 */
    switch(c->kind){
    case CMD_ADD: return doc_insert(d,c->index,&c->item);
    case CMD_DELETE: if(c->index<d->n) doc_remove(d,c->index); return 1;
    case CMD_REPLACE:
        return c->index<d->n ? doc_set_item(d,c->index,&c->item2) : 0;
    case CMD_CLEAR:
        for(int i=0;i<d->n;i++) ann_item_free_contents(&d->items[i]);
        d->n=0; return 1;
    }
    return 0;
}
int ann_undo(AnnDoc *d){
    if(!ann_can_undo(d)) return 0;
    Cmd c=d->undo[--d->nundo];
    if(!apply_inverse(d,&c)){ cmd_free(&c); return 0; }
    if(!stack_push(&d->redo,&d->nredo,&d->capredo,&c,0)){ cmd_free(&c); return 0; }
    return 1;
}
int ann_redo(AnnDoc *d){
    if(!ann_can_redo(d)) return 0;
    Cmd c=d->redo[--d->nredo];
    if(!apply_forward(d,&c)){ cmd_free(&c); return 0; }
    if(!stack_push(&d->undo,&d->nundo,&d->capundo,&c,1)){ cmd_free(&c); return 0; }
    return 1;
}

/* ---- 序列化 ---- */
static int hexv(char ch){
    if(ch>='0'&&ch<='9') return ch-'0';
    if(ch>='A'&&ch<='F') return ch-'A'+10;
    if(ch>='a'&&ch<='f') return ch-'a'+10;
    return -1;
}
char *ann_serialize(const AnnDoc *d){
    size_t cap=256,len=0;
    char *buf=malloc(cap); if(!buf) return NULL;
    #define APPENDF(...) do{ \
        int need=snprintf(NULL,0,__VA_ARGS__); \
        if(len+need+1>cap){ while(len+need+1>cap) cap*=2; \
            char *nb=realloc(buf,cap); if(!nb){free(buf);return NULL;} buf=nb; } \
        len+=snprintf(buf+len,cap-len,__VA_ARGS__); }while(0)
    APPENDF("ANN2\n");
    for(int i=0;i<d->n;i++){
        const AnnItem *it=&d->items[i];
        APPENDF("%d %.3f %.3f %.3f %.3f %u %u %u %u %.3f %d %d %.3f %d %d",
            (int)it->tool,it->x0,it->y0,it->x1,it->y1,
            it->color.r,it->color.g,it->color.b,it->color.a,
            it->width,it->number,it->mosaic_block,it->font_size,
            it->filled,it->npts);
        for(int p=0;p<it->npts;p++)
            APPENDF(" %.3f,%.3f",it->pts[2*p],it->pts[2*p+1]);
        APPENDF(" ");
        if(it->text && it->text[0]){
            for(const unsigned char *s=(const unsigned char*)it->text;*s;s++){
                if((*s>='A'&&*s<='Z')||(*s>='a'&&*s<='z')||(*s>='0'&&*s<='9')
                   ||*s=='.'||*s=='_'||*s=='-')
                    APPENDF("%c",*s);
                else APPENDF("%%%02X",*s);
            }
        } else APPENDF("-");
        APPENDF("\n");
    }
    #undef APPENDF
    return buf;
}
int ann_parse(AnnDoc *d,const char *s){
    if(!d||!s||d->n!=0) return 0;
    int ver2=strncmp(s,"ANN2\n",5)==0;
    if(!ver2&&strncmp(s,"ANN1\n",5)!=0) return 0;
    const char *p=s+5;
    while(*p){
        AnnItem it; memset(&it,0,sizeof it);
        unsigned r,g,b,a; int tool,npts,adv=0;
        int got=ver2
          ? sscanf(p,"%d %f %f %f %f %u %u %u %u %f %d %d %f %d %d%n",
            &tool,&it.x0,&it.y0,&it.x1,&it.y1,&r,&g,&b,&a,
            &it.width,&it.number,&it.mosaic_block,&it.font_size,
            &it.filled,&npts,&adv)
          : sscanf(p,"%d %f %f %f %f %u %u %u %u %f %d %d %f %d%n",
            &tool,&it.x0,&it.y0,&it.x1,&it.y1,&r,&g,&b,&a,
            &it.width,&it.number,&it.mosaic_block,&it.font_size,&npts,&adv);
        if(got!=(ver2?15:14)) return 0;
        if(tool<0||tool>=ANN_TOOL_COUNT||npts<0||npts>100000) return 0;
        it.tool=(AnnTool)tool;
        it.color=(AnnColor){(uint8_t)r,(uint8_t)g,(uint8_t)b,(uint8_t)a};
        p+=adv;
        if(npts>0){
            it.pts=malloc(sizeof(float)*2*npts); it.npts=npts;
            for(int i=0;i<npts;i++){
                float x,y; int a2=0;
                if(sscanf(p," %f,%f%n",&x,&y,&a2)!=2){ann_item_free_contents(&it);return 0;}
                it.pts[2*i]=x; it.pts[2*i+1]=y; p+=a2;
            }
        }
        while(*p==' ') p++;
        const char *e=strchr(p,'\n');
        size_t tl=e?(size_t)(e-p):strlen(p);
        if(!(tl==1&&p[0]=='-')){
            it.text=malloc(tl+1); size_t o=0;
            for(size_t i=0;i<tl;i++){
                if(p[i]=='%'&&i+2<tl&&hexv(p[i+1])>=0&&hexv(p[i+2])>=0){
                    it.text[o++]=(char)(hexv(p[i+1])*16+hexv(p[i+2])); i+=2;
                } else it.text[o++]=p[i];
            }
            it.text[o]=0;
        }
        /* 直接插入不进历史栈: parse 是载入, 不是编辑命令 */
        int ok=doc_insert(d,d->n,&it);
        ann_item_free_contents(&it);
        if(!ok) return 0;
        p=e?e+1:p+tl;
    }
    return 1;
}

/* ---- 软件光栅化 ---- */
static void blend_px(AnnImage *im,int x,int y,AnnColor c,float cov){
    if(x<0||y<0||x>=im->w||y>=im->h||cov<=0) return;
    if(cov>1) cov=1;
    float a=(c.a/255.0f)*cov;
    uint8_t *p=&im->px[(y*im->w+x)*4];
    p[0]=(uint8_t)(c.r*a+p[0]*(1-a)+0.5f);
    p[1]=(uint8_t)(c.g*a+p[1]*(1-a)+0.5f);
    p[2]=(uint8_t)(c.b*a+p[2]*(1-a)+0.5f);
    p[3]=255;
}
static float dist_seg(float px,float py,float x0,float y0,float x1,float y1){
    float dx=x1-x0,dy=y1-y0,L2=dx*dx+dy*dy;
    float t=L2>0?((px-x0)*dx+(py-y0)*dy)/L2:0;
    if(t<0) t=0;
    if(t>1) t=1;
    float qx=x0+t*dx-px,qy=y0+t*dy-py;
    return sqrtf(qx*qx+qy*qy);
}
static void draw_line(AnnImage *im,float x0,float y0,float x1,float y1,
                      AnnColor c,float width){
    float r=width/2+1;
    int xa=(int)floorf(fminf(x0,x1)-r),xb=(int)ceilf(fmaxf(x0,x1)+r);
    int ya=(int)floorf(fminf(y0,y1)-r),yb=(int)ceilf(fmaxf(y0,y1)+r);
    for(int y=ya;y<=yb;y++)for(int x=xa;x<=xb;x++){
        float d=dist_seg(x+0.5f,y+0.5f,x0,y0,x1,y1);
        blend_px(im,x,y,c,width/2+0.5f-d);
    }
}
static void draw_polyline(AnnImage *im,const float *pts,int n,AnnColor c,float width){
    if(n==1){ draw_line(im,pts[0],pts[1],pts[0],pts[1],c,width); return; }
    for(int i=0;i+1<n;i++)
        draw_line(im,pts[2*i],pts[2*i+1],pts[2*i+2],pts[2*i+3],c,width);
}
static void fill_circle(AnnImage *im,float cx,float cy,float rad,AnnColor c){
    int xa=(int)floorf(cx-rad-1),xb=(int)ceilf(cx+rad+1);
    int ya=(int)floorf(cy-rad-1),yb=(int)ceilf(cy+rad+1);
    for(int y=ya;y<=yb;y++)for(int x=xa;x<=xb;x++){
        float dx=x+0.5f-cx,dy=y+0.5f-cy;
        blend_px(im,x,y,c,rad+0.5f-sqrtf(dx*dx+dy*dy));
    }
}
static void fill_triangle(AnnImage *im,float ax,float ay,float bx,float by,
                          float cx,float cy,AnnColor c){
    float minx=fminf(ax,fminf(bx,cx)),maxx=fmaxf(ax,fmaxf(bx,cx));
    float miny=fminf(ay,fminf(by,cy)),maxy=fmaxf(ay,fmaxf(by,cy));
    float den=(by-cy)*(ax-cx)+(cx-bx)*(ay-cy);
    if(fabsf(den)<1e-6f) return;
    for(int y=(int)floorf(miny);y<=(int)ceilf(maxy);y++)
    for(int x=(int)floorf(minx);x<=(int)ceilf(maxx);x++){
        float px=x+0.5f,py=y+0.5f;
        float w0=((by-cy)*(px-cx)+(cx-bx)*(py-cy))/den;
        float w1=((cy-ay)*(px-cx)+(ax-cx)*(py-cy))/den;
        float w2=1-w0-w1;
        if(w0>=-0.02f&&w1>=-0.02f&&w2>=-0.02f) blend_px(im,x,y,c,1);
    }
}

/* 矢量笔画字体: 4x6 网格, 笔画以 | 分隔, 点 "x,y" 空格分隔。
 * 仅 ASCII 回退(小写映射大写); CJK 由 CoreText shim 绘制。 */
static const char *glyph(char ch){
    if(ch>='a'&&ch<='z') ch-=32;
    switch(ch){
    case 'A':return "0,6 2,0 4,6|1,4 3,4";
    case 'B':return "0,0 0,6|0,0 3,0 4,1 4,2 3,3 0,3|3,3 4,4 4,5 3,6 0,6";
    case 'C':return "4,1 3,0 1,0 0,1 0,5 1,6 3,6 4,5";
    case 'D':return "0,0 0,6|0,0 3,0 4,2 4,4 3,6 0,6";
    case 'E':return "4,0 0,0 0,6 4,6|0,3 3,3";
    case 'F':return "4,0 0,0 0,6|0,3 3,3";
    case 'G':return "4,1 3,0 1,0 0,1 0,5 1,6 3,6 4,5 4,3 2,3";
    case 'H':return "0,0 0,6|4,0 4,6|0,3 4,3";
    case 'I':return "1,0 3,0|2,0 2,6|1,6 3,6";
    case 'J':return "4,0 4,5 3,6 1,6 0,5";
    case 'K':return "0,0 0,6|4,0 0,3 4,6";
    case 'L':return "0,0 0,6 4,6";
    case 'M':return "0,6 0,0 2,3 4,0 4,6";
    case 'N':return "0,6 0,0 4,6 4,0";
    case 'O':return "1,0 3,0 4,1 4,5 3,6 1,6 0,5 0,1 1,0";
    case 'P':return "0,6 0,0 3,0 4,1 4,2 3,3 0,3";
    case 'Q':return "1,0 3,0 4,1 4,5 3,6 1,6 0,5 0,1 1,0|3,4 4,6";
    case 'R':return "0,6 0,0 3,0 4,1 4,2 3,3 0,3|2,3 4,6";
    case 'S':return "4,1 3,0 1,0 0,1 0,2 1,3 3,3 4,4 4,5 3,6 1,6 0,5";
    case 'T':return "0,0 4,0|2,0 2,6";
    case 'U':return "0,0 0,5 1,6 3,6 4,5 4,0";
    case 'V':return "0,0 2,6 4,0";
    case 'W':return "0,0 1,6 2,2 3,6 4,0";
    case 'X':return "0,0 4,6|4,0 0,6";
    case 'Y':return "0,0 2,3 4,0|2,3 2,6";
    case 'Z':return "0,0 4,0 0,6 4,6";
    case '0':return "1,0 3,0 4,1 4,5 3,6 1,6 0,5 0,1 1,0|1,5 3,1";
    case '1':return "1,1 2,0 2,6|1,6 3,6";
    case '2':return "0,1 1,0 3,0 4,1 4,2 0,6 4,6";
    case '3':return "0,1 1,0 3,0 4,1 4,2 3,3 1,3|3,3 4,4 4,5 3,6 1,6 0,5";
    case '4':return "3,6 3,0 0,4 4,4";
    case '5':return "4,0 0,0 0,3 3,3 4,4 4,5 3,6 1,6 0,5";
    case '6':return "4,1 3,0 1,0 0,2 0,5 1,6 3,6 4,5 4,4 3,3 0,3";
    case '7':return "0,0 4,0 2,6";
    case '8':return "1,0 3,0 4,1 4,2 3,3 1,3 0,2 0,1 1,0|1,3 3,3 4,4 4,5 3,6 1,6 0,5 0,4 1,3";
    case '9':return "0,5 1,6 3,6 4,4 4,1 3,0 1,0 0,1 0,2 1,3 4,3";
    case '.':return "2,6 2,6";
    case ',':return "2,5 1,6";
    case '!':return "2,0 2,4|2,6 2,6";
    case '?':return "0,1 1,0 3,0 4,1 4,2 2,4 2,5|2,6 2,6";
    case ':':return "2,1 2,1|2,5 2,5";
    case ';':return "2,1 2,1|2,4 1,6";
    case '-':return "0,3 4,3";
    case '+':return "2,1 2,5|0,3 4,3";
    case '/':return "4,0 0,6";
    case '(':return "3,0 1,2 1,4 3,6";
    case ')':return "1,0 3,2 3,4 1,6";
    case '%':return "0,6 4,0|0,0 1,0 1,1 0,1 0,0|3,5 4,5 4,6 3,6 3,5";
    case '#':return "1,0 1,6|3,0 3,6|0,2 4,2|0,4 4,4";
    case '_':return "0,6 4,6";
    case '\'':return "2,0 2,1";
    case '"':return "1,0 1,1|3,0 3,1";
    case '=':return "0,2 4,2|0,4 4,4";
    case '<':return "4,1 0,3 4,5";
    case '>':return "0,1 4,3 0,5";
    case '*':return "2,0 2,6|0,1 4,5|4,1 0,5";
    case '&':return "4,6 1,3 0,2 1,0 3,0 3,2 0,5 1,6 4,3";
    case '@':return "4,5 3,6 1,6 0,5 0,1 1,0 3,0 4,1 4,4 3,4 2,3 2,1 3,1";
    default:return NULL;
    }
}
static void draw_text_ascii(AnnImage *im,float x,float y,const char *s,
                            AnnColor c,float font_size){
    float sx=font_size*0.62f/4.0f, sy=font_size/6.0f;
    float lw=fmaxf(1.5f,font_size*0.09f);
    float cx=x,cy=y;
    for(const char *p=s;*p;p++){
        if(*p=='\n'){ cx=x; cy+=font_size*1.25f; continue; }
        if((unsigned char)*p>=0x80){ cx+=font_size*0.62f; continue; } /* CJK 留 shim */
        const char *g=glyph(*p);
        if(g){
            float px=0,py=0; int have=0;
            for(const char *q=g;;q++){
                if(*q=='|'||*q==0){ have=0; if(!*q) break; continue; }
                if(*q==' ') continue;
                float gx,gy; int adv=0;
                if(sscanf(q,"%f,%f%n",&gx,&gy,&adv)!=2) break;
                q+=adv-1;
                float X=cx+gx*sx,Y=cy+gy*sy;
                if(have) draw_line(im,px,py,X,Y,c,lw);
                else draw_line(im,X,Y,X,Y,c,lw);
                px=X;py=Y;have=1;
            }
        }
        cx+=font_size*0.62f;
    }
}



static void fill_rect(AnnImage *im,float x0,float y0,float x1,float y1,AnnColor c){
    for(int y=(int)floorf(y0);y<=(int)ceilf(y1);y++)
    for(int x=(int)floorf(x0);x<=(int)ceilf(x1);x++){
        float covx=fminf(x+1.0f,x1)-fmaxf((float)x,x0);
        float covy=fminf(y+1.0f,y1)-fmaxf((float)y,y0);
        if(covx>0&&covy>0) blend_px(im,x,y,c,covx*covy);
    }
}
static void fill_ellipse(AnnImage *im,float x0,float y0,float x1,float y1,AnnColor c){
    float cx=(x0+x1)/2, cy=(y0+y1)/2;
    float rx=fabsf(x1-x0)/2, ry=fabsf(y1-y0)/2;
    if(rx<0.5f||ry<0.5f){ fill_rect(im,x0,y0,x1,y1,c); return; }
    float m=fminf(rx,ry);
    for(int y=(int)floorf(y0)-1;y<=(int)ceilf(y1)+1;y++)
    for(int x=(int)floorf(x0)-1;x<=(int)ceilf(x1)+1;x++){
        float qx=(x+0.5f-cx)/rx, qy=(y+0.5f-cy)/ry;
        float q=sqrtf(qx*qx+qy*qy);
        blend_px(im,x,y,c,(1-q)*m+0.5f);
    }
}

static void draw_ellipse(AnnImage *im,float x0,float y0,float x1,float y1,
                         AnnColor c,float width){
    float cx=(x0+x1)/2, cy=(y0+y1)/2;
    float rx=fabsf(x1-x0)/2, ry=fabsf(y1-y0)/2;
    if(rx<0.5f||ry<0.5f){ draw_line(im,x0,y0,x1,y1,c,width); return; }
    /* 自适应分段折线逼近: 段长约 2px, 上下限钳制; draw_line 自带 AA */
    float per=3.14159265f*(3*(rx+ry)-sqrtf((3*rx+ry)*(rx+3*ry)));
    int n=(int)(per/2); if(n<32)n=32; if(n>720)n=720;
    float px=cx+rx, py=cy;
    for(int i=1;i<=n;i++){
        float t=2*3.14159265f*i/n;
        float qx=cx+rx*cosf(t), qy=cy+ry*sinf(t);
        draw_line(im,px,py,qx,qy,c,width);
        px=qx; py=qy;
    }
}

static void draw_item(AnnImage *im,const AnnItem *it){
    float x0=fminf(it->x0,it->x1),x1=fmaxf(it->x0,it->x1);
    float y0=fminf(it->y0,it->y1),y1=fmaxf(it->y0,it->y1);
    switch(it->tool){
    case ANN_RECT:
        if(it->filled){ fill_rect(im,x0,y0,x1,y1,it->color); break; }
        draw_line(im,x0,y0,x1,y0,it->color,it->width);
        draw_line(im,x1,y0,x1,y1,it->color,it->width);
        draw_line(im,x1,y1,x0,y1,it->color,it->width);
        draw_line(im,x0,y1,x0,y0,it->color,it->width);
        break;
    case ANN_ELLIPSE:
        if(it->filled) fill_ellipse(im,x0,y0,x1,y1,it->color);
        else draw_ellipse(im,x0,y0,x1,y1,it->color,it->width);
        break;
    case ANN_ARROW: {
        float dx=it->x1-it->x0,dy=it->y1-it->y0;
        float L=sqrtf(dx*dx+dy*dy); if(L<1) L=1;
        float ux=dx/L,uy=dy/L;
        float head=fmaxf(14,it->width*4.5f);
        if(head>L*0.6f) head=L*0.6f;
        float bx=it->x1-ux*head,by=it->y1-uy*head;
        float hw=head*0.42f;
        draw_line(im,it->x0,it->y0,bx,by,it->color,it->width);
        fill_triangle(im,it->x1,it->y1,bx-uy*hw,by+ux*hw,bx+uy*hw,by-ux*hw,it->color);
        break; }
    case ANN_PEN:
        draw_polyline(im,it->pts,it->npts,it->color,it->width);
        break;
    case ANN_HIGHLIGHT: {
        AnnColor c=it->color; if(c.a>160) c.a=110;
        draw_polyline(im,it->pts,it->npts,c,fmaxf(it->width,10));
        break; }
    case ANN_MOSAIC: {
        int blk=it->mosaic_block<2?2:it->mosaic_block;
        int rx0=(int)floorf(x0),ry0=(int)floorf(y0);
        int rx1=(int)ceilf(x1),ry1=(int)ceilf(y1);
        size_t bytes=(size_t)im->w*im->h*4;
        uint8_t *snap=malloc(bytes); if(!snap) break;
        memcpy(snap,im->px,bytes);
        for(int by=ry0;by<ry1;by+=blk)for(int bx=rx0;bx<rx1;bx+=blk){
            long sr=0,sg=0,sb=0; int cnt=0;
            for(int y=by;y<by+blk&&y<ry1;y++)for(int x=bx;x<bx+blk&&x<rx1;x++){
                if(x<0||y<0||x>=im->w||y>=im->h) continue;
                uint8_t *p=&snap[(y*im->w+x)*4];
                sr+=p[0];sg+=p[1];sb+=p[2];cnt++;
            }
            if(!cnt) continue;
            AnnColor c={(uint8_t)(sr/cnt),(uint8_t)(sg/cnt),(uint8_t)(sb/cnt),255};
            for(int y=by;y<by+blk&&y<ry1;y++)for(int x=bx;x<bx+blk&&x<rx1;x++)
                blend_px(im,x,y,c,1);
        }
        free(snap);
        break; }
    case ANN_TEXT: {
        /* 含非 ASCII(CJK)整件留给 CoreText shim, 核心不落墨,
         * 避免 ASCII 部分双重绘制; 纯 ASCII 核心直接画。 */
        int has_non_ascii=0;
        if(it->text)
            for(const unsigned char *s=(const unsigned char*)it->text;*s;s++)
                if(*s>=0x80) has_non_ascii=1;
        if(it->text&&!has_non_ascii)
            draw_text_ascii(im,it->x0,it->y0,it->text,it->color,it->font_size);
        break; }
    case ANN_NUMBER: {
        float rad=fmaxf(13,it->font_size*0.72f);
        fill_circle(im,it->x0,it->y0,rad+2,(AnnColor){255,255,255,255});
        fill_circle(im,it->x0,it->y0,rad,it->color);
        char num[16]; snprintf(num,sizeof num,"%d",it->number);
        float fs=rad*1.15f;
        float tw=strlen(num)*fs*0.62f;
        draw_text_ascii(im,it->x0-tw/2+fs*0.06f,it->y0-fs/2,num,
                        (AnnColor){255,255,255,255},fs);
        break; }
    }
}
void ann_render(const AnnImage *base,const AnnDoc *d,AnnImage *out){
    memcpy(out->px,base->px,(size_t)base->w*base->h*4);
    for(int i=0;i<d->n;i++) draw_item(out,&d->items[i]);
}

/* ---- PNG(zlib) ---- */
static uint32_t crc_table[256]; static int crc_ready=0;
static uint32_t png_crc(const uint8_t *buf,size_t len){
    if(!crc_ready){
        for(int n=0;n<256;n++){ uint32_t c=n;
            for(int k=0;k<8;k++) c=c&1?0xEDB88320u^(c>>1):c>>1;
            crc_table[n]=c; }
        crc_ready=1;
    }
    uint32_t c=0xFFFFFFFFu;
    for(size_t i=0;i<len;i++) c=crc_table[(c^buf[i])&0xFF]^(c>>8);
    return c^0xFFFFFFFFu;
}
static void put32(FILE *f,uint32_t v){
    uint8_t b[4]={(uint8_t)(v>>24),(uint8_t)(v>>16),(uint8_t)(v>>8),(uint8_t)v};
    fwrite(b,1,4,f);
}
static int write_chunk(FILE *f,const char *type,const uint8_t *data,size_t len){
    put32(f,(uint32_t)len);
    fwrite(type,1,4,f);
    if(len) fwrite(data,1,len,f);
    uint8_t *tmp=malloc(len+4); if(!tmp) return 0;
    memcpy(tmp,type,4); if(len) memcpy(tmp+4,data,len);
    put32(f,png_crc(tmp,len+4)); free(tmp);
    return 1;
}
int ann_write_png(const char *path,const AnnImage *img){
    FILE *f=fopen(path,"wb"); if(!f) return 0;
    static const uint8_t sig[8]={137,80,78,71,13,10,26,10};
    fwrite(sig,1,8,f);
    uint8_t ihdr[13];
    ihdr[0]=img->w>>24;ihdr[1]=img->w>>16;ihdr[2]=img->w>>8;ihdr[3]=img->w;
    ihdr[4]=img->h>>24;ihdr[5]=img->h>>16;ihdr[6]=img->h>>8;ihdr[7]=img->h;
    ihdr[8]=8;ihdr[9]=6;ihdr[10]=0;ihdr[11]=0;ihdr[12]=0;
    write_chunk(f,"IHDR",ihdr,13);
    size_t rawlen=(size_t)img->h*(1+(size_t)img->w*4);
    uint8_t *raw=malloc(rawlen);
    if(!raw){fclose(f);return 0;}
    for(int y=0;y<img->h;y++){
        raw[y*(1+(size_t)img->w*4)]=0;
        memcpy(raw+y*(1+(size_t)img->w*4)+1,img->px+(size_t)y*img->w*4,(size_t)img->w*4);
    }
    uLongf clen=compressBound((uLong)rawlen);
    uint8_t *comp=malloc(clen);
    if(!comp||compress2(comp,&clen,raw,(uLong)rawlen,6)!=Z_OK){
        free(raw);free(comp);fclose(f);return 0;
    }
    write_chunk(f,"IDAT",comp,clen);
    write_chunk(f,"IEND",NULL,0);
    free(raw);free(comp);
    return fclose(f)==0;
}
