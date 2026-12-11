#!/usr/bin/env bash
#
# Build libfirehose_kernel.a from swift-corelibs-libdispatch and stage it in the
# fakeroot at usr/local/lib/kernel/, where XNU's `-lfirehose_kernel` finds it.
#
# The Xcodetarget compiles one file (src/firehose/firehose_buffer.c) plus two
# MIG outputs. This script does the same with the Linux MIG/MIGCOM.
#
# Usage:
#   scripts/build-libfirehose.sh [--jobs N]

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LIBDISPATCH=${LIBDISPATCH_DIR:-$ROOT/.toolchain/xnu-linux/src/libdispatch}

# shellcheck disable=SC1091
source "$ROOT/scripts/xnu-env.sh"

# env.sh puts these on PATH but does not export the variables by name.
MIG=${MIG:-$XNU_LINUX_PREFIX/bin/mig}
MIGCOM=${MIGCOM:-$XNU_LINUX_PREFIX/bin/migcom}
LIBTOOL=${LIBTOOL:-$XNU_LINUX_PREFIX/bin/libtool}

SRC=${LIBDISPATCH_SRC:-$LIBDISPATCH}
OUT=${FIREHOSE_OUT:-$ROOT/build/xnu/firehose}
FAKEROOT=${XNU_FAKEROOT}
XNU=$ROOT/xnu
JOBS=${JOBS:-$(nproc)}

while [ $# -gt 0 ]; do
    case "$1" in
        --jobs)
            JOBS=$2
            shift 2
            ;;
        -h|--help)
            sed -n '2,16p' "$0"
            exit 0
            ;;
        *)
            echo "build-libfirehose.sh: unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [ ! -d "$SRC/src/firehose" ]; then
    echo "build-libfirehose.sh: libdispatch source not found at $SRC" >&2
    echo "run scripts/bootstrap-xnu-toolchain.sh first" >&2
    exit 1
fi
if [ ! -d "$FAKEROOT/usr/local/include" ]; then
    echo "build-libfirehose.sh: fakeroot not staged; run scripts/stage-xnu-fakeroot.sh" >&2
    exit 1
fi

mkdir -p "$OUT" "$FAKEROOT/usr/local/lib/kernel"

MIGFLAGS=(-novouchers -DOS_FIREHOSE_SPI=1 -DKERNEL=1 -D__MACH30__)
INC=(-I"$SRC" -I"$SRC/src" -I"$SRC/src/firehose" -I"$SRC/os" -I"$OUT"
     -I"$FAKEROOT/usr/local/include" -I"$FAKEROOT/usr/local/include/os"
     -I"$FAKEROOT/usr/local/include/firehose"
     -I"$FAKEROOT/System/Library/Frameworks/Kernel.framework/Versions/A/Headers"
     -I"$FAKEROOT/System/Library/Frameworks/Kernel.framework/Versions/A/PrivateHeaders"
     -I"$FAKEROOT/usr/include"
     -I"$XNU_LINUX_PREFIX/include/compat"
     -I"$XNU/EXTERNAL_HEADERS")

run_mig() {
    MIGCC="${CC:-clang}" MIGCOM="$MIGCOM" \
        "$MIG" -arch x86_64 -isysroot "$FAKEROOT" \
        "${MIGFLAGS[@]}" "${INC[@]}" "$@"
}

echo "==> MIG: firehose.h"
run_mig -header "$OUT/firehose.h" -user /dev/null -server /dev/null \
    "$SRC/src/firehose/firehose.defs"
echo "==> MIG: firehose_replyServer.h"
run_mig -header /dev/null -user /dev/null -server /dev/null \
    -sheader "$OUT/firehose_replyServer.h" \
    "$SRC/src/firehose/firehose_reply.defs"

cat > "$OUT/firehose_compat.h" <<'EOF'
#ifndef __FIREHOSE_COMPAT_H
#define __FIREHOSE_COMPAT_H
#ifdef __cplusplus
extern "C" {
#endif
extern void panic(const char *, ...) __attribute__((noreturn, format(printf, 1, 2)));
#ifdef __cplusplus
}
#endif
#endif
EOF

CFLAGS=(-target "$XNU_TARGET_TRIPLE" -mmacosx-version-min="$XNU_SDK_VERSION"
    -include "$OUT/firehose_compat.h"
    -mkernel -nostdlibinc -Wno-packed
    -DKERNEL=1 -DKERNEL_PRIVATE -DXNU_KERNEL_PRIVATE -DPRIVATE -DIOKIT_KERNEL_PRIVATE
    -DDISPATCH_USE_DTRACE=0 -DOS_FIREHOSE_SPI=1
    -DOS_VOUCHER_ACTIVITY_SPI_TYPES=1 -UOS_VOUCHER_ACTIVITY_SPI
    "${INC[@]}"
    -c)

echo "==> clang: firehose_buffer.c"
"$CC" "${CFLAGS[@]}" "$SRC/src/firehose/firehose_buffer.c" -o "$OUT/firehose_buffer.o"

echo "==> libtool: libfirehose_kernel.a"
"$LIBTOOL" -static -o "$FAKEROOT/usr/local/lib/kernel/libfirehose_kernel.a" \
    "$OUT/firehose_buffer.o"

echo
echo "libfirehose_kernel: $FAKEROOT/usr/local/lib/kernel/libfirehose_kernel.a"
