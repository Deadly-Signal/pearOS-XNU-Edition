#!/usr/bin/env bash
#
# Build the x86_64 XNU kernel as a Mach-O on Linux.
#
# Prerequisites:
#   scripts/bootstrap-xnu-toolchain.sh
#   the patches in patches/xnu/ applied to xnu/
#   scripts/stage-xnu-fakeroot.sh
#
# Usage:
#   scripts/build-xnu.sh [--jobs N] [--release] [--lto]
#
# Environment:
#   KERNEL_CONFIGS   DEVELOPMENT (default) or RELEASE
#   BUILD_LTO        0 (default); 1 needs a working LTO link
#   OBJROOT/SYMROOT/DSTROOT  build directories

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
JOBS=${JOBS:-$(nproc)}
KERNEL_CONFIGS=${KERNEL_CONFIGS:-DEVELOPMENT}
BUILD_LTO=${BUILD_LTO:-0}
BUILD_WERROR=${BUILD_WERROR:-0}
RC_DARWIN_KERNEL_VERSION=${RC_DARWIN_KERNEL_VERSION:-12377.121.6}

while [ $# -gt 0 ]; do
    case "$1" in
        --jobs)
            JOBS=$2
            shift 2
            ;;
        --release)
            KERNEL_CONFIGS=RELEASE
            shift
            ;;
        --lto)
            BUILD_LTO=1
            shift
            ;;
        -h|--help)
            sed -n '2,18p' "$0"
            exit 0
            ;;
        *)
            echo "build-xnu.sh: unknown option: $1" >&2
            exit 2
            ;;
    esac
done

# shellcheck disable=SC1091
source "$ROOT/scripts/xnu-env.sh"

# The submodule stays at Apple's tag; the project patches are applied to its
# working tree. XNU_SKIP_PATCHES=1 skips this when the tree is already set up.
if [ "${XNU_SKIP_PATCHES:-0}" != 1 ]; then
    "$ROOT/scripts/apply-xnu-patches.sh"
fi

OBJROOT=${OBJROOT:-$ROOT/build/xnu/obj}
SYMROOT=${SYMROOT:-$ROOT/build/xnu/sym}
DSTROOT=${DSTROOT:-$XNU_FAKEROOT}
export OBJROOT SYMROOT DSTROOT

if [ ! -f "$XNU_FAKEROOT/Kernel.framework/Versions/A/PrivateHeaders/kern/kalloc.h" ] && \
   [ ! -f "$XNU_FAKEROOT/System/Library/Frameworks/Kernel.framework/Versions/A/PrivateHeaders/kern/kalloc.h" ]; then
    echo "build-xnu.sh: fakeroot not staged; run scripts/stage-xnu-fakeroot.sh" >&2
    exit 1
fi
if [ ! -f "$XNU_FAKEROOT/usr/local/lib/kernel/libfirehose_kernel.a" ]; then
    echo "build-xnu.sh: libfirehose_kernel.a missing; run scripts/stage-xnu-fakeroot.sh" >&2
    exit 1
fi

# Build core/alloc for the kernel ABI (no red zone or SIMD). Reusing the
# userspace Darwin stdlib here would corrupt interrupted thread state.
AML_DIR=$ROOT/src/kernel/aml
AML_TARGET=$ROOT/build/kernel-aml
cargo +nightly build --locked --release -Zbuild-std=core,alloc -Zjson-target-spec \
    --manifest-path "$AML_DIR/Cargo.toml" --target "$AML_DIR/x86_64-pear-kernel.json" \
    --target-dir "$AML_TARGET" --jobs "$JOBS"
echo "==> xnu $KERNEL_CONFIGS X86_64 (LTO=$BUILD_LTO, jobs=$JOBS)"
make -C "$ROOT/xnu" build \
    PEAR_AML_ARCHIVE="$AML_TARGET/x86_64-pear-kernel/release/libpear_aml.a" \
    OBJROOT="$OBJROOT" \
    SYMROOT="$SYMROOT" \
    DSTROOT="$DSTROOT" \
    ARCH_CONFIGS=X86_64 \
    KERNEL_CONFIGS="$KERNEL_CONFIGS" \
    MACHINE_CONFIGS=NONE \
    ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG=x86_64 \
    BUILD_WERROR="$BUILD_WERROR" \
    BUILD_LTO="$BUILD_LTO" \
    RC_DARWIN_KERNEL_VERSION="$RC_DARWIN_KERNEL_VERSION" \
    MAKEJOBS=-j"$JOBS" \
    -j"$JOBS"

ARTIFACT=$OBJROOT/${KERNEL_CONFIGS}_X86_64/kernel.$(printf '%s' "$KERNEL_CONFIGS" | tr '[:upper:]' '[:lower:]')

echo
echo "Kernel: $ARTIFACT"
file "$ARTIFACT"
