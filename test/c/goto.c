/* goto: 前へ、後ろへ、入れ子のループから外へ、switch の中から、後始末へ */
#include "out.h"

u8 tbl[4][4];

u16 back(u8 n) {
    u16 s = 0;
again:
    if (n == 0) goto done;
    s += n;
    n--;
    goto again;
done:
    return s;
}

u8 find(u8 v) {
    u8 x = 0, y;
    for (y = 0; y < 4; y++)
        for (x = 0; x < 4; x++)
            if (tbl[y][x] == v) goto found;
    return 0xff;
found:
    return y * 16 + x;
}

u8 sw(u8 k) {
    u8 r = 0;
    while (1) {
        switch (k) {
        case 0: goto out_;
        case 1: r += 1; k = 0; break;
        case 2: r += 20; k = 1; goto next;
        default: k = 2; break;
        }
        r += 100;
    next:
        r += 2;
    }
out_:
    return r;
}

/* ループの中へ飛び込む */
u8 into(u8 n) {
    u8 r = 0, i = n;
    goto mid;
    while (i < 8) {
        r += 10;
    mid:
        r += 1;
        i++;
    }
    return r;
}

i16 dead(u8 k) {
    i16 r = 5;
    for (u8 i = 0; i < 10; i++) {
        if (i == k) {
            goto hit;
            r += 1000;
        hit:
            r += 7;
            break;
        }
        continue;
    }
    return r;
}

void main(void) {
    u8 w = 3;
    for (u8 y = 0; y < 4; y++) for (u8 x = 0; x < 4; x++) tbl[y][x] = y * 4 + x + w;
    outh(back(100)); outh(back(0));
    outh(find(3)); outh(find(12)); outh(find(18)); outh(find(99));
    for (u8 k = 0; k < 4; k++) outh(sw(k));
    outh(into(0)); outh(into(5)); outh(into(20));
    outh(dead(3)); outh(dead(50));
    u8 c = w + 1;
loop:
    c--;
    if (c) { out('*'); goto loop; }
    out('\n');
}
