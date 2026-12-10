/* SPDX-License-Identifier: MIT */
#ifndef PEAROS_PEAROS_H
#define PEAROS_PEAROS_H

#include <stddef.h>

#define PEAROS_VERSION "0.0.1"

/* Returns the library version string. */
const char *pearos_version(void);

/* Writes a greeting into buf. Returns 0 on success, -1 on truncation. */
int pearos_greeting(char *buf, size_t buflen, const char *name);

#endif /* PEAROS_PEAROS_H */
