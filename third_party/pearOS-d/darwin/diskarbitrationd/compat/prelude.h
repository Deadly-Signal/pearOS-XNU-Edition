/* What the open headers lack and every file of diskarbitrationd needs (included first by build.sh). */
#include <Availability.h>
#undef __API_DEPRECATED_WITH_REPLACEMENT
#define __API_DEPRECATED_WITH_REPLACEMENT(...)
#undef __SPI_DEPRECATED_WITH_REPLACEMENT
#define __SPI_DEPRECATED_WITH_REPLACEMENT(...)
#include <CoreFoundation/CoreFoundation.h>
#ifndef CF_ASSUME_NONNULL_BEGIN
#define CF_ASSUME_NONNULL_BEGIN _Pragma("clang assume_nonnull begin")
#define CF_ASSUME_NONNULL_END _Pragma("clang assume_nonnull end")
#endif
#ifndef CF_SWIFT_UNAVAILABLE
#define CF_SWIFT_UNAVAILABLE(msg)
#endif
#ifndef CF_SWIFT_NAME
#define CF_SWIFT_NAME(name)
#endif
#include <CoreFoundation/CFMachPort.h>
#include <CoreFoundation/CFRunLoop.h>
#include <mach/mach.h>
#include <mach/notify.h>
#include <spawn.h>
#include <sys/spawn.h>
