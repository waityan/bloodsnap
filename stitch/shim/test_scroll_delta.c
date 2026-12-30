/* 注入符号/单位纯逻辑单测：dy>0 = 露出下方内容。
   自然滚动开(1)/未设(-1)：posted 为正；关(0)：posted 为负；flip 取反。 */
#include <stdio.h>
#include "ScrollCaptureShim.h"
static int fails = 0;
static void check(const char *name, int32_t got, int32_t want) {
    if (got != want) { printf("FAIL %s got=%d want=%d\n", name, got, want); fails++; }
    else printf("ok %s = %d\n", name, got);
}
int main(void) {
    check("pixel natural-on",  scs_posted_delta(250, 0, 1, 0), 250);
    check("pixel natural-off", scs_posted_delta(250, 0, 0, 0), -250);
    check("pixel natural-unset", scs_posted_delta(250, 0, -1, 0), 250);
    check("pixel flip on",     scs_posted_delta(250, 0, 1, 1), -250);
    check("pixel flip off",    scs_posted_delta(250, 0, 0, 1), 250);
    check("line natural-on",   scs_posted_delta(10, 1, 1, 0), 10);
    check("line flip on",      scs_posted_delta(10, 1, 1, 1), -10);
    check("tiny dy nonzero",   scs_posted_delta(0.4, 0, 1, 0), 1);
    check("tiny dy flip",      scs_posted_delta(0.4, 0, 1, 1), -1);
    int nat = scs_natural_scrolling();
    printf("natural_scrolling=%d (expect -1/0/1)\n", nat);
    if (nat < -1 || nat > 1) fails++;
    printf(fails ? "FAILED %d\n" : "ALL PASS\n", fails);
    return fails ? 1 : 0;
}
