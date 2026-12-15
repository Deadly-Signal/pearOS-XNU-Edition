/* SPDX-License-Identifier: MIT */
#ifndef PEAROS_DISPLAY_COMPAT_STRING_H
#define PEAROS_DISPLAY_COMPAT_STRING_H

/*
 * MIG client stubs include string.h, but this Linux cross-build deliberately
 * has no macOS SDK. Keep the shim to the ISO C functions used by the generated
 * IOKit RPC stubs and resolve them from the guest's libSystem at runtime.
 */
#include <stddef.h>

void *memcpy(void *destination, const void *source, size_t length);
void *memset(void *destination, int value, size_t length);
int memcmp(const void *left, const void *right, size_t length);
size_t strlen(const char *string);
int strcmp(const char *left, const char *right);

#endif /* PEAROS_DISPLAY_COMPAT_STRING_H */
