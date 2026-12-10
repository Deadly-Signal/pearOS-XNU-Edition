/* SPDX-License-Identifier: MIT */
#include "pearos/pearos.h"

#include <stdio.h>
#include <string.h>

static int failures;

static void check(int condition, const char *message)
{
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        failures++;
    }
}

int main(void)
{
    char buf[64];

    check(strcmp(pearos_version(), PEAROS_VERSION) == 0,
          "version matches the header");

    check(pearos_greeting(buf, sizeof(buf), "Ada") == 0,
          "greeting fits");
    check(strstr(buf, "Ada") != NULL, "greeting contains the name");
    check(strstr(buf, PEAROS_VERSION) != NULL, "greeting contains the version");

    check(pearos_greeting(buf, sizeof(buf), NULL) == 0,
          "NULL name falls back to world");
    check(strstr(buf, "world") != NULL, "fallback name is world");

    check(pearos_greeting(buf, 4, "Ada") == -1,
          "short buffer is reported");
    check(pearos_greeting(NULL, sizeof(buf), "Ada") == -1,
          "NULL buffer is reported");
    check(pearos_greeting(buf, 0, "Ada") == -1,
          "zero-length buffer is reported");

    return failures == 0 ? 0 : 1;
}
