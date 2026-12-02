/* stdio.h: printf（%d %u %x %c %s %%、0 と幅）、putchar、puts */
#include <stdio.h>

void main(void) {
    int i = -42;
    unsigned u = 65535;
    unsigned char c = 'Z';
    printf("a=%d u=%u x=%x %04x|%5d|%05d|%c|%s|%%\n", i, u, 0xBEEF, 0x2f, 7, i, c, "str");
    printf("%d %d %d\n", 0, 9, 10);
    printf("%x %x %x|%3x|%03x\n", 0, 15, 4096, 5, 5);
    printf("[%2d][%2d]\n", 123, 4);
    putchar('!');
    putchar('\n');
    puts("ok");
}
