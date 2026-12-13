#pragma once
#include <stdbool.h>
bool os_variant_has_factory_content(const char *subsystem);
bool os_variant_is_darwinos(const char *subsystem);
bool os_variant_is_basesystem(const char *subsystem);
