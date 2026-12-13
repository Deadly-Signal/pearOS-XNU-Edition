#pragma once
#include <os/object.h>
typedef void *os_transaction_t;
os_transaction_t os_transaction_create(const char *description);
