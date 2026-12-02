/* long（32 ビット）: 四則、ビット演算、シフト、比較、変換、関数、配列、構造体。
   clang と同じ結果になるよう、int32_t / uint32_t で書く（long は clang では 64 ビット） */
#include <stdio.h>
#include <stdint.h>

typedef uint8_t u8;
typedef uint16_t u16;
typedef int32_t i32;
typedef uint32_t u32;

i32 g = 100000;
const i32 K = 0x12345678;
u32 gu = 4000000000u;
i32 tbl[3] = { 1, -2, 300000 };
struct S { u8 a; i32 v; u16 b; };

i32 twice(i32 x) { return x + x; }
u32 mix(u32 a, i32 b, u8 c) { return a * 3 + (u32)b + c; }
void bump(i32 *p) { *p += 100000; }

int main(void) {
    i32 a = 70000, b = -5, c;
    u32 u = 0xfffffff0u, w;
    int i = -3;
    unsigned char ch = 200;

    c = a + b;            printf("%ld\n", (long)c);
    c = a - 123456;       printf("%ld\n", (long)c);
    c = a * 3;            printf("%ld\n", (long)c);
    c = a * b;            printf("%ld\n", (long)c);
    c = a * 1000;         printf("%ld\n", (long)c);
    c = 123456789 / 1000; printf("%ld\n", (long)c);
    c = a / b;            printf("%ld %ld\n", (long)c, (long)(a % 77));
    c = -a / 7;           printf("%ld %ld\n", (long)c, (long)(-a % 7));
    w = u / 3;            printf("%lu %lu\n", (unsigned long)w, (unsigned long)(u % 1000));
    c = -a;               printf("%ld %ld\n", (long)c, (long)~a);
    c = a & 0xffff;       printf("%ld\n", (long)c);
    c = a | 0x10000;      printf("%ld\n", (long)c);
    c = a ^ K;            printf("%lx\n", (unsigned long)c);
    c = a << 4;           printf("%ld\n", (long)c);
    c = a << 20;          printf("%lx\n", (unsigned long)c);
    c = a >> 3;           printf("%ld\n", (long)c);
    c = -a >> 3;          printf("%ld\n", (long)c);
    w = u >> 20;          printf("%lx\n", (unsigned long)w);
    w = u << 1;           printf("%lx\n", (unsigned long)w);
    printf("%ld %lu %lx\n", (long)g, (unsigned long)gu, (unsigned long)K);

    /* 比較 */
    printf("%d%d%d%d%d%d\n", a < b, a > b, a == 70000, a != 70000, a <= 70000, b >= -5);
    printf("%d%d%d\n", u > 5, u < 5u, (u32)b > u);
    printf("%d%d\n", a > 65535, b < 0);
    if (a) printf("a\n");
    if (!c) printf("zero\n");
    c = 0;
    if (!c) printf("zero\n");

    /* 変換 */
    c = i;                printf("%ld\n", (long)c);
    c = ch;               printf("%ld\n", (long)c);
    c = a + i;            printf("%ld\n", (long)c);
    c = (i32)i * 1000;    printf("%ld\n", (long)c);
    i = (int)(a & 0x7fff); printf("%d\n", i);
    ch = (unsigned char)a; printf("%d\n", ch);
    c = 5L;               printf("%ld\n", (long)(c + 100000L));
    c = 1L << 17;         printf("%ld\n", (long)c);

    /* 増減、複合代入 */
    c = 99999; c++; ++c;  printf("%ld\n", (long)c);
    c--;                  printf("%ld\n", (long)c);
    w = c++;              printf("%lu %ld\n", (unsigned long)w, (long)c);
    c += 5; c -= 3; c *= 2; c /= 3; c <<= 2; c >>= 1; c %= 100001; c |= 1; c &= ~2; c ^= 0x30000;
    printf("%ld\n", (long)c);

    /* 関数、配列、構造体、ポインタ */
    printf("%ld\n", (long)twice(a));
    printf("%lu\n", (unsigned long)mix(u, b, ch));
    c = 1; bump(&c); bump(&c); printf("%ld\n", (long)c);
    printf("%ld %ld %ld\n", (long)tbl[0], (long)tbl[1], (long)tbl[2]);
    tbl[1] = tbl[2] * 2 + tbl[1]; printf("%ld\n", (long)tbl[1]);
    {
        struct S s;
        s.a = 7; s.v = -123456; s.b = 9;
        s.v -= 1;
        printf("%d %ld %d\n", s.a, (long)s.v, s.b);
    }
    c = 0;
    for (i = 0; i < 5; i++) c += a;
    printf("%ld\n", (long)c);
    while (c > 100000) c -= 70000;
    printf("%ld\n", (long)c);
    printf("%05ld|%8lu|%ld\n", (long)123, (unsigned long)456789, (long)-1);
    return 0;
}
