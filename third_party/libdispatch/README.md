# libdispatch headers

`os/firehose_buffer_private.h`, from Apple's
[swift-corelibs-libdispatch](https://github.com/apple/swift-corelibs-libdispatch).

XNU's `bsd/kern/subr_log.c`, `libkern/os/log.c` and
`libkern/c++/OSKext.cpp` include it. The Linux toolchain builds libdispatch for
`ld64` but does not install its `os/` headers, so the file is carried here and
installed into the fakeroot.

`scripts/stage-xnu-fakeroot.sh` runs `unifdef -DKERNEL=1 -DOS_FIREHOSE_SPI=1`
on it while staging, matching the macOS SDK's kernel-resolved copy.

License: Apache-2.0. See `LICENSE` in this directory.
