/* SPDX-License-Identifier: MIT */
#include "pearos/pearos.h"

#include <stdio.h>

const char *pearos_version(void)
{
    return PEAROS_VERSION;
}

int pearos_greeting(char *buf, size_t buflen, const char *name)
{
    int written;

    if (buf == NULL || buflen == 0) {
        return -1;
    }
    if (name == NULL || name[0] == '\0') {
        name = "world";
    }

    written = snprintf(buf, buflen, "Hello, %s, from pearOS XNU Edition %s",
                       name, PEAROS_VERSION);
    if (written < 0 || (size_t)written >= buflen) {
        return -1;
    }
    return 0;
}
