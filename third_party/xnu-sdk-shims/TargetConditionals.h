/*
 * TargetConditionals.h for the kext build.
 *
 * clang defines the target_os_* builtins, but not the TARGET_OS_* /
 * TARGET_CPU_* names Apple's SDK header provides, and XNU's open-source tree
 * does not ship that header. The kernel itself is built with
 * XNU_KERNEL_PRIVATE, where the only consumers are XNU's own headers and this
 * project's kernel-side shim never gets involved.
 *
 * A kernel extension cannot see the kernel-private tier, so it reaches
 * <TargetConditionals.h> through public headers (for example
 * IOKit/storage/IOStorageDeviceCharacteristics.h and osfmk/kern/debug.h) and
 * derives APPLE_KEXT_VTABLE_PADDING from it. On macOS that has to be 1:
 * the kernel is built with the padding, and a kext whose vtable layout omits
 * the reserved slots is rejected by KXLD as malformed.
 *
 * This mirrors a macOS SDK header for an x86_64 macOS target. It is a
 * compatibility shim written for this project (MIT, see LICENSE) and not a
 * copy of Apple's file.
 */
#ifndef __TARGETCONDITIONALS__
#define __TARGETCONDITIONALS__

/* Darwin platform family. */
#define TARGET_OS_MAC               1
#define TARGET_OS_OSX               1
#define TARGET_OS_IPHONE            0
#define TARGET_OS_IOS               0
#define TARGET_OS_WATCH             0
#define TARGET_OS_TV                0
#define TARGET_OS_BRIDGE            0
#define TARGET_OS_DRIVERKIT         0
#define TARGET_OS_SIMULATOR         0
#define TARGET_OS_EMBEDDED          0
#define TARGET_OS_MACCATALYST       0
#define TARGET_OS_VISION            0
#define TARGET_OS_XR                0
#define TARGET_OS_WIN32             0
#define TARGET_OS_EXCLAVECORE       0
#define TARGET_OS_EXCLAVEKIT        0
#define TARGET_OS_UNIX              0

/* Target CPU: the only target this project builds for on x86_64. */
#define TARGET_CPU_X86_64           1
#define TARGET_CPU_X86              0
#define TARGET_CPU_ARM              0
#define TARGET_CPU_ARM64            0
#define TARGET_CPU_ARM64E           0
#define TARGET_CPU_PPC              0
#define TARGET_CPU_PPC64            0

/* Runtime basics. */
#define TARGET_RT_64_BIT            1
#define TARGET_RT_LITTLE_ENDIAN     1
#define TARGET_RT_BIG_ENDIAN        0
#define TARGET_RT_MAC_MACHO         1
#define TARGET_RT_MAC_CFM           0
#define TARGET_RT_MAC_68881         0

#endif /* __TARGETCONDITIONALS__ */
