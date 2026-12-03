/* 関数ポインタ: 表、変数、引数、戻り値、構造体のメンバー */
#include "out.h"

typedef void (*FP1)(char *);
typedef u16 (*BIN)(u16, u8);

u8 n;
void inc(char *p) { p[0] += 1; }
void dbl(char *p) { p[0] <<= 1; }
static void none(char *p) { (void)p; }
static FP1 const table[] = { inc, dbl, &none };

u16 add(u16 a, u8 b) { return a + b; }
u16 sub(u16 a, u8 b) { return a - b; }
static i8 neg(i8 v) { return -v; }

void tick(void) { n++; }
void tock(void) { n += 10; }

typedef struct { u8 id; BIN op; void (*done)(void); } OP;
static const OP ops[] = { { 1, add, tick }, { 2, sub, tock } };

u16 apply(BIN f, u16 a, u8 b) { return f(a, b); }
BIN pick(u8 k) { return k ? sub : add; }

BIN cur;
void (*hook)(void);

void main(void) {
    char c[1];
    c[0] = 3;
    for (u8 i = 0; i < 3; i++) { table[i](c); outh((u8)c[0]); }
    (*table[0])(c); outh((u8)c[0]);

    outh(apply(add, 1000, 7));
    outh(apply(&sub, 1000, 7));
    for (u8 k = 0; k < 2; k++) { outh(pick(k)(500, 20)); outh((*pick(k))(30, 2)); }
    /* 引数の中でもう一度ポインタ経由で呼ぶ */
    outh(apply(add, apply(sub, 100, 1), (u8)apply(add, 2, 3)));

    for (u8 i = 0; i < 2; i++) {
        const OP *o = &ops[i];
        outh(o->id); outh(o->op(300, o->id)); o->done();
    }
    outh(n);

    i8 (*g)(i8) = neg;
    outh((u16)(i16)g(5));

    cur = add;
    if (cur == add) out('a');
    if (cur != sub) out('b');
    cur = 0;
    if (!cur) out('c');
    cur = pick(1);
    if (cur && cur == sub) out('d');
    hook = tick; hook(); (*hook)(); tick(); outh(n);

    BIN local[2] = { sub, add };
    BIN *pp = local;
    outh(pp[0](9, 4)); pp++; outh((*pp)(9, 4));
    out('\n');
}
