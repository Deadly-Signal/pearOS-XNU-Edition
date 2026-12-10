/* SPDX-License-Identifier: MIT */
#include "pearos/pearos.h"

#include <stdio.h>

int main(void)
{
    char greeting[128];

    if (pearos_greeting(greeting, sizeof(greeting), NULL) != 0) {
        fputs("pear-hello: greeting did not fit\n", stderr);
        return 1;
    }

    printf("%s\n", greeting);
    printf("kernel target: XNU xnu-12377 (Darwin arm64)\n");
    return 0;
}
