/* MSX-DOS の .COM の hello world。
     hlcc -com hello.c        hello.com ができる
     hlcc -com hello.c --run  内蔵のエミュレータで走らせる
   MSX-DOS のディスクに hello.com を入れて、A> で hello と打つと動く。 */
#include <stdio.h>

void main(void) {
    int i;
    puts("Hello, MSX-DOS!");
    for (i = 1; i <= 5; i++)
        printf("%d x %d = %2d\n", i, i, i * i);
    printf("%ld\n", 100000L * 3);
}
