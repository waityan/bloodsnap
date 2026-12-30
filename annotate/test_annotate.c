/* test_annotate.c - 标注模块自验: 8/8 工具离屏渲染 + 命令栈/序号/序列化属性测试
 * 用法: ./test_annotate [evidence_dir]   退出码 0=全过 */
#include "annotate.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>

static int g_pass=0,g_total=0;
#define CHECK(cond,name) do{ g_total++; \
    if(cond){ g_pass++; printf("ok %d - %s\n",g_total,name); } \
    else printf("FAIL %d - %s (line %d)\n",g_total,name,__LINE__); }while(0)

static AnnImage make_base(int w,int h){
    AnnImage im={w,h,malloc((size_t)w*h*4)};
    for(int y=0;y<h;y++)for(int x=0;x<w;x++){
        uint8_t *p=&im.px[(y*w+x)*4];
        p[0]=(uint8_t)(200+40*sin(x*0.02)); p[1]=(uint8_t)(210+30*cos(y*0.03));
        p[2]=225; p[3]=255;
        if((x/40+y/40)%2==0){ p[0]-=25; p[1]-=25; }
        if(y%28<3){ p[0]=150;p[1]=160;p[2]=180; } /* 模拟文字行 */
    }
    return im;
}
static uint64_t hash_img(const AnnImage *im){
    uint64_t h=1469598103934665603ULL;
    size_t n=(size_t)im->w*im->h*4;
    for(size_t i=0;i<n;i++){ h^=im->px[i]; h*=1099511628211ULL; }
    return h;
}
static long diff_px(const AnnImage *a,const AnnImage *b){
    long d=0; size_t n=(size_t)a->w*a->h;
    for(size_t i=0;i<n;i++)
        if(memcmp(&a->px[i*4],&b->px[i*4],3)!=0) d++;
    return d;
}
static AnnItem mk(AnnTool t){ AnnItem it; ann_item_defaults(&it,t); return it; }

static void add_all_seven(AnnDoc *d){
    AnnItem it;
    it=mk(ANN_RECT); it.x0=40;it.y0=40;it.x1=300;it.y1=150;it.width=4;
    ann_doc_add(d,&it);
    it=mk(ANN_ARROW); it.x0=360;it.y0=160;it.x1=520;it.y1=60;it.width=5;
    it.color=(AnnColor){0,122,255,255}; ann_doc_add(d,&it);
    it=mk(ANN_PEN);
    float pen[]={60,300,120,250,180,310,240,255,300,305};
    it.pts=pen;it.npts=5;it.width=4;it.color=(AnnColor){52,199,89,255};
    ann_doc_add(d,&it);
    it=mk(ANN_MOSAIC); it.x0=560;it.y0=200;it.x1=760;it.y1=290;it.mosaic_block=14;
    ann_doc_add(d,&it);
    it=mk(ANN_TEXT); it.x0=380;it.y0=330;it.text="Hello 123!";it.font_size=40;
    it.color=(AnnColor){175,82,222,255}; ann_doc_add(d,&it);
    it=mk(ANN_NUMBER); it.x0=90;it.y0=430;it.font_size=30; ann_doc_add(d,&it);
    it=mk(ANN_NUMBER); it.x0=170;it.y0=430;it.font_size=30;
    it.color=(AnnColor){0,122,255,255}; ann_doc_add(d,&it);
    it=mk(ANN_ELLIPSE); it.x0=560;it.y0=40;it.x1=760;it.y1=150;it.width=4;
    it.color=(AnnColor){255,45,85,255}; ann_doc_add(d,&it);
    it=mk(ANN_HIGHLIGHT);
    float hl[]={330,440,700,440};
    it.pts=hl;it.npts=2;it.width=22; ann_doc_add(d,&it);
}

int main(int argc,char **argv){
    const char *ev=argc>1?argv[1]:".";
    char path[1024];
    AnnImage base=make_base(800,520);
    AnnImage out={800,520,malloc((size_t)800*520*4)};
    AnnImage out2={800,520,malloc((size_t)800*520*4)};

    /* 1) 7/7 工具逐件可见: 单件渲染与底图差异像素 > 阈值 */
    const char *names[8]={"rect","arrow","pen","mosaic","text","number","highlight","ellipse"};
    for(int t=0;t<8;t++){
        AnnDoc *d=ann_doc_new();
        AnnDoc *full=ann_doc_new(); add_all_seven(full);
        /* 取该工具在 full 中的第一件单独渲染 */
        for(int i=0;i<ann_doc_count(full);i++){
            const AnnItem *it=ann_doc_item(full,i);
            if((int)it->tool==t){ ann_doc_add(d,it); break; }
        }
        ann_render(&base,d,&out);
        long diff=diff_px(&base,&out);
        char nm[128]; snprintf(nm,sizeof nm,"tool %s visible diff=%ldpx",names[t],diff);
        CHECK(diff>200,nm);
        ann_doc_free(d); ann_doc_free(full);
    }

    /* 2) 全套合成证据图 + 确定性 */
    AnnDoc *doc=ann_doc_new(); add_all_seven(doc);
    CHECK(ann_doc_count(doc)==9,"doc has 9 items (8 tools, number x2)");
    ann_render(&base,doc,&out);
    ann_render(&base,doc,&out2);
    CHECK(hash_img(&out)==hash_img(&out2),"render deterministic");
    CHECK(diff_px(&base,&out)>5000,"composite differs from base");
    snprintf(path,sizeof path,"%s/annotate-8tools.png",ev);
    CHECK(ann_write_png(path,&out),"write evidence png");
    snprintf(path,sizeof path,"%s/base.png",ev);
    CHECK(ann_write_png(path,&base),"write base png");
    uint64_t full_hash=hash_img(&out);

    /* 3) 撤销/重做往返像素一致 */
    int undone=0; while(ann_undo(doc)) undone++;
    CHECK(undone==9,"undo all 9 steps");
    CHECK(ann_doc_count(doc)==0,"empty after undo all");
    ann_render(&base,doc,&out2);
    CHECK(hash_img(&out2)==hash_img(&base),"undo-all render == base pixels");
    int redone=0; while(ann_redo(doc)) redone++;
    CHECK(redone==9,"redo all 9 steps");
    ann_render(&base,doc,&out2);
    CHECK(hash_img(&out2)==full_hash,"redo-all render == full pixels");
    CHECK(!ann_redo(doc),"redo exhausted returns 0");

    /* 4) 新编辑清空 redo */
    ann_undo(doc); ann_undo(doc);
    AnnItem it=mk(ANN_RECT); it.x0=10;it.y0=10;it.x1=50;it.y1=50;
    ann_doc_add(doc,&it);
    CHECK(!ann_can_redo(doc),"new edit clears redo stack");

    /* 5) 序号自动递增 + 删除重排 */
    AnnDoc *nd=ann_doc_new();
    for(int i=0;i<4;i++){ AnnItem n=mk(ANN_NUMBER); n.x0=50+i*60; n.y0=50; ann_doc_add(nd,&n); }
    int seq_ok=1;
    for(int i=0;i<4;i++) if(ann_doc_item(nd,i)->number!=i+1) seq_ok=0;
    CHECK(seq_ok,"numbers auto 1..4");
    ann_doc_delete(nd,1); /* 删掉 2 号 */
    seq_ok=ann_doc_count(nd)==3;
    for(int i=0;i<3;i++) if(ann_doc_item(nd,i)->number!=i+1) seq_ok=0;
    CHECK(seq_ok,"delete renumbers to 1..3");
    ann_undo(nd);
    seq_ok=ann_doc_count(nd)==4;
    for(int i=0;i<4;i++) if(ann_doc_item(nd,i)->number!=i+1) seq_ok=0;
    CHECK(seq_ok,"undo delete restores 1..4");
    ann_doc_free(nd);

    /* 6) 序列化往返(含中文文本与折线) */
    AnnDoc *sd=ann_doc_new(); add_all_seven(sd);
    AnnItem tx=mk(ANN_TEXT); tx.x0=20;tx.y0=480;tx.text="中文标注 test %&";
    tx.font_size=32; ann_doc_add(sd,&tx);
    char *s1=ann_serialize(sd);
    AnnDoc *sd2=ann_doc_new();
    CHECK(s1&&ann_parse(sd2,s1),"parse serialized doc");
    char *s2=ann_serialize(sd2);
    CHECK(s1&&s2&&strcmp(s1,s2)==0,"serialize roundtrip identical");
    ann_render(&base,sd,&out); ann_render(&base,sd2,&out2);
    CHECK(hash_img(&out)==hash_img(&out2),"roundtrip render identical");
    const AnnItem *last=ann_doc_item(sd2,ann_doc_count(sd2)-1);
    CHECK(last&&last->text&&strcmp(last->text,"中文标注 test %&")==0,
          "utf8 text survives roundtrip");
    free(s1);free(s2);ann_doc_free(sd);ann_doc_free(sd2);

    /* 7) 历史上限 */
    AnnDoc *hd=ann_doc_new();
    for(int i=0;i<ANN_HISTORY_CAP+30;i++){
        AnnItem r=mk(ANN_RECT); r.x0=i;r.y0=i;r.x1=i+5;r.y1=i+5; ann_doc_add(hd,&r);
    }
    int steps=0; while(ann_undo(hd)) steps++;
    CHECK(steps==ANN_HISTORY_CAP,"history cap enforced at 100 steps");
    ann_doc_free(hd);

    /* 8) clear + undo 恢复 */
    AnnDoc *cd=ann_doc_new(); add_all_seven(cd);
    ann_render(&base,cd,&out); uint64_t ch=hash_img(&out);
    ann_doc_clear(cd);
    CHECK(ann_doc_count(cd)==0,"clear empties doc");
    ann_undo(cd);
    ann_render(&base,cd,&out2);
    CHECK(ann_doc_count(cd)==9&&hash_img(&out2)==ch,"undo clear restores pixels");
    ann_redo(cd);
    CHECK(ann_doc_count(cd)==0,"redo clear empties again");
    ann_doc_free(cd);

    /* 8b) 文字替换(编辑/移动)撤销重做 + 瞬时移位提交 */
    AnnDoc *ed=ann_doc_new();
    AnnItem et=mk(ANN_TEXT); et.x0=30;et.y0=30;et.text="old text";et.font_size=28;
    ann_doc_add(ed,&et);
    AnnItem et2=et; et2.text="new text edited"; et2.x0=120; et2.y0=90;
    et2.color=(AnnColor){0,122,255,255}; et2.font_size=40;
    CHECK(ann_doc_replace(ed,0,&et2),"replace text item");
    const AnnItem *cur=ann_doc_item(ed,0);
    CHECK(cur&&strcmp(cur->text,"new text edited")==0&&cur->x0==120,
          "edited text+pos in doc");
    ann_undo(ed); cur=ann_doc_item(ed,0);
    CHECK(cur&&strcmp(cur->text,"old text")==0&&cur->x0==30,
          "undo replace restores old text+pos");
    ann_redo(ed); cur=ann_doc_item(ed,0);
    CHECK(cur&&strcmp(cur->text,"new text edited")==0,"redo replace reapplies");
    AnnItem before=*ann_doc_item(ed,0); /* 浅拷贝仅供 commit 前快照字段 */
    ann_doc_set_pos_transient(ed,0,200,160);
    CHECK(ann_doc_commit_replace(ed,0,&before),"commit drag move");
    ann_undo(ed); cur=ann_doc_item(ed,0);
    CHECK(cur&&cur->x0==120&&cur->y0==90,"undo drag move restores pos");
    ann_doc_free(ed);

    /* 9) 马赛克块内恒定 + 高亮半透明 + 线宽/颜色生效 */
    AnnDoc *md=ann_doc_new();
    AnnItem mo=mk(ANN_MOSAIC); mo.x0=100;mo.y0=100;mo.x1=220;mo.y1=180;mo.mosaic_block=20;
    ann_doc_add(md,&mo); ann_render(&base,md,&out);
    int block_const=1;
    for(int y=105;y<115;y++)for(int x=105;x<115;x++)
        if(memcmp(&out.px[(y*800+x)*4],&out.px[(105*800+105)*4],3)!=0) block_const=0;
    CHECK(block_const,"mosaic block interior constant color");
    CHECK(diff_px(&base,&out)>1000,"mosaic changes region pixels");
    ann_doc_free(md);

    AnnDoc *ld=ann_doc_new();
    AnnItem hl=mk(ANN_HIGHLIGHT); float hp[]={100,100,300,100};
    hl.pts=hp;hl.npts=2;hl.width=20; ann_doc_add(ld,&hl);
    ann_render(&base,ld,&out);
    uint8_t *bp=&base.px[(100*800+200)*4],*op=&out.px[(100*800+200)*4];
    CHECK(op[0]>bp[0]&&op[0]<255,"highlight translucent (between base and color)");
    ann_doc_free(ld);

    AnnDoc *w1=ann_doc_new(),*w2=ann_doc_new();
    AnnItem r1=mk(ANN_RECT); r1.x0=50;r1.y0=50;r1.x1=200;r1.y1=150;r1.width=2;
    AnnItem r2=r1; r2.width=10; r2.color=(AnnColor){0,0,255,255};
    ann_doc_add(w1,&r1); ann_doc_add(w2,&r2);
    ann_render(&base,w1,&out); long d1=diff_px(&base,&out);
    ann_render(&base,w2,&out2); long d2=diff_px(&base,&out2);
    CHECK(d2>d1*2,"line width option takes effect");
    /* 描边 vs 填充(矩形/椭圆): 填充中心像素=色, 描边中心=底图 */
    {
        AnnDoc *fd=ann_doc_new();
        AnnItem fr=mk(ANN_RECT); fr.x0=100;fr.y0=100;fr.x1=300;fr.y1=220;
        fr.filled=1; fr.color=(AnnColor){255,0,0,255}; ann_doc_add(fd,&fr);
        AnnItem fe=mk(ANN_ELLIPSE); fe.x0=400;fe.y0=100;fe.x1=640;fe.y1=220;
        fe.filled=1; fe.color=(AnnColor){0,0,255,255}; ann_doc_add(fd,&fe);
        ann_render(&base,fd,&out);
        uint8_t *pc=&out.px[(160*800+200)*4], *pe=&out.px[(160*800+520)*4];
        CHECK(pc[0]==255&&pc[1]==0&&pc[2]==0,"filled rect center is fill color");
        CHECK(pe[2]==255&&pe[0]==0&&pe[1]==0,"filled ellipse center is fill color");
        ann_undo(fd); ann_undo(fd);
        ann_render(&base,fd,&out);
        CHECK(hash_img(&out)==hash_img(&base),"undo filled shapes restores base");
        ann_doc_free(fd);
    }
    ann_doc_free(w1);ann_doc_free(w2);

    /* 10) 属性测试: 随机操作序列不变量(固定种子可复跑) */
    AnnDoc *pd=ann_doc_new();
    uint32_t rng=20261229u;
    int invariant_ok=1;
    for(int step=0;step<600&&invariant_ok;step++){
        rng=rng*1664525u+1013904223u;
        int op=(rng>>16)%10;
        if(op<5||ann_doc_count(pd)==0){
            AnnItem a=mk((AnnTool)((rng>>20)%7));
            a.x0=(rng>>8)%700; a.y0=(rng>>12)%420;
            a.x1=a.x0+40+(rng%120); a.y1=a.y0+30+(rng%80);
            float pp[4]={a.x0,a.y0,a.x1,a.y1};
            a.pts=pp;a.npts=2;a.text="T1";
            ann_doc_add(pd,&a);
        } else if(op<7){
            ann_doc_delete(pd,(rng>>8)%ann_doc_count(pd));
        } else if(op==7) ann_undo(pd);
        else if(op==8) ann_redo(pd);
        else if((rng>>8)%20==0) ann_doc_clear(pd);
        int expect=0;
        for(int i=0;i<ann_doc_count(pd);i++){
            const AnnItem *x=ann_doc_item(pd,i);
            if(x->tool==ANN_NUMBER&&x->number!=++expect) invariant_ok=0;
        }
        if(step%100==99){
            char *ps=ann_serialize(pd);
            AnnDoc *pd2=ann_doc_new();
            if(!ps||!ann_parse(pd2,ps)) invariant_ok=0;
            else { char *ps2=ann_serialize(pd2);
                   if(!ps2||strcmp(ps,ps2)!=0) invariant_ok=0; free(ps2); }
            free(ps); ann_doc_free(pd2);
        }
    }
    CHECK(invariant_ok,"property: 600 random ops, numbering+serialize invariants hold");
    ann_render(&base,pd,&out); ann_render(&base,pd,&out2);
    CHECK(hash_img(&out)==hash_img(&out2),"property: render deterministic after random ops");
    ann_doc_free(pd);

    ann_doc_free(doc);
    free(base.px);free(out.px);free(out2.px);
    printf("RESULT %d/%d passed\n",g_pass,g_total);
    return g_pass==g_total?0:1;
}
