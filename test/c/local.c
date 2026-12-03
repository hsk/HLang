/* 関数の中の配列。実体がそれぞれ別の場所にあること、初期化子で埋まることを見る */
#include "out.h"

void fill(char *p, u8 c) { for (u8 i = 0; i < 4; i++) p[i] = c + i; }
void show(const char *p) { for (u8 i = 0; i < 4; i++) out(p[i]); }

void arrays(void) {
    char a[4];
    char b[4];
    u16 w[3];
    fill(a, 'a');
    fill(b, 'p');
    for (u8 i = 0; i < 3; i++) w[i] = 0x1000 + i;
    show(a); show(b);
    for (u8 i = 0; i < 3; i++) outh(w[i]);
}

void inits(void) {
    char s[] = "wxyz";
    char z[4] = "k";
    u16 w[3] = { 7 };
    show(s);
    out(z[0]); out('0' + z[3]);
    for (u8 i = 0; i < 3; i++) outh(w[i]);
    s[0] = '!'; z[3] = 5; w[2] = 9;
}

void main(void) {
    arrays();
    inits();
    inits();    /* 書き換えても、次に入ったときは初期化し直される */
    out('\n');
}
