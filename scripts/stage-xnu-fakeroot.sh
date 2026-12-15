#!/usr/bin/env bash
#
# Stage the fakeroot XNU's Linux build reads its headers from.
#
# Steps:
#   1. build AvailabilityVersions' self-preprocessed `availability` script
#      (the open-source replacement for Xcode's availability.pl);
#   2. install availability.pl into the fakeroot;
#   3. stage the TrustCache headers and KDK shims the KDK normally provides;
#   4. generate the missing pthread typedef headers;
#   5. run XNU's own `make installhdrs` with DSTROOT set to the fakeroot;
#   6. build libfirehose_kernel.a against those staged headers.
#
# Usage:
#   scripts/stage-xnu-fakeroot.sh [--jobs N]
#
# Environment:
#   FAKEROOT                   staging root (default: build/xnu/fakeroot)
#   OBJROOT / SYMROOT          build directories (default: build/xnu/...)
#   ARCH_CONFIGS               X86_64 (default)
#   KERNEL_CONFIGS             DEVELOPMENT (default)
#   RC_DARWIN_KERNEL_VERSION   xnu version stamped into the kernel
#   JOBS                       parallel make jobs

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
JOBS=${JOBS:-$(nproc)}
ARCH_CONFIGS=${ARCH_CONFIGS:-X86_64}
KERNEL_CONFIGS=${KERNEL_CONFIGS:-DEVELOPMENT}
ARCH_STRING=${ARCH_STRING:-$(printf '%s' "$ARCH_CONFIGS" | tr '[:upper:]' '[:lower:]')}
RC_DARWIN_KERNEL_VERSION=${RC_DARWIN_KERNEL_VERSION:-12377.121.6}

# Pinned Apple open-source release (AvailabilityVersions-157.2).
AVAILABILITY_COMMIT=149b1777f3e8c2133042d8e188f72e3adf6a7110
AVAILABILITY_DIR=$ROOT/.cache/AvailabilityVersions

# xnu-12377 includes <TrustCache/API.h> from the KDK's usr/local/include.
# Apple's tree carried those headers up to xnu-8796.101.5; they are unchanged
# for 12377 (verified against the 12377 sources that need them). The copies
# live in third_party/trustcache so the build needs no network.
TRUSTCACHE_DIR=$ROOT/third_party/trustcache
TRUSTCACHE_FILES="API.h RawTypes.h Return.h Types.h TypesConfig.h"
TRUSTCACHE_SHA256="
a8e2994a5b6ec61e3aaab6516d82041f629322a76bb4ee1339a172aaea14417a  API.h
03e945ba48a3b3400012d42fc1b97fb70bc59835985c2921e8173369e40301bf  RawTypes.h
d15cae97bb0c7cfa690b6ffa71805c7aa0c774e7c0bd23095d6684f564674b44  Return.h
68f179189fb0f5e37f6898c8a0daa80e44b4a05c5a7834e4ae68e05f1ef99c4a  Types.h
bb46daeff6efe7a7bc701741cbc73690b3ee5036aeac7096cbf269b751f0d1d3  TypesConfig.h
"

# KDK headers with no open-source release, provided as small MIT shims.
SDK_SHIMS_DIR=$ROOT/third_party/xnu-sdk-shims

# The kernel includes <os/firehose_buffer_private.h> from libdispatch. The
# toolchain builds libdispatch but does not install its os/ headers, so keep a
# copy here (Apache-2.0, see third_party/libdispatch/LICENSE).
LIBDISPATCH_DIR=$ROOT/third_party/libdispatch

while [ $# -gt 0 ]; do
    case "$1" in
        --jobs)
            JOBS=$2
            shift 2
            ;;
        -h|--help)
            sed -n '2,24p' "$0"
            exit 0
            ;;
        *)
            echo "stage-xnu-fakeroot.sh: unknown option: $1" >&2
            exit 2
            ;;
    esac
done

# shellcheck disable=SC1091
source "$ROOT/scripts/xnu-env.sh"

OBJROOT=${OBJROOT:-$ROOT/build/xnu/obj}
SYMROOT=${SYMROOT:-$ROOT/build/xnu/sym}
DSTROOT=${DSTROOT:-$XNU_FAKEROOT}
export OBJROOT SYMROOT DSTROOT

mkdir -p "$DSTROOT/usr/local/libexec" "$OBJROOT" "$SYMROOT"

echo "==> AvailabilityVersions $AVAILABILITY_COMMIT"
if [ ! -d "$AVAILABILITY_DIR/.git" ]; then
    git clone --filter=blob:none https://github.com/apple-oss-distributions/AvailabilityVersions.git \
        "$AVAILABILITY_DIR"
fi
git -C "$AVAILABILITY_DIR" fetch --depth 1 origin "$AVAILABILITY_COMMIT" >/dev/null 2>&1 || true
git -C "$AVAILABILITY_DIR" checkout --detach "$AVAILABILITY_COMMIT" >/dev/null

mkdir -p "$AVAILABILITY_DIR/obj"
"$AVAILABILITY_DIR/availability" \
    --av_version "$RC_DARWIN_KERNEL_VERSION" \
    --preprocess "$AVAILABILITY_DIR/availability" \
    "$AVAILABILITY_DIR/obj/availability"

install -m755 "$AVAILABILITY_DIR/availability.pl" "$DSTROOT/usr/local/libexec/availability.pl"
install -m755 "$AVAILABILITY_DIR/obj/availability" "$DSTROOT/usr/local/libexec/availability"

echo "==> TrustCache headers (third_party/trustcache)"
mkdir -p "$DSTROOT/usr/local/include/TrustCache"
for f in $TRUSTCACHE_FILES; do
    install -m644 "$TRUSTCACHE_DIR/$f" "$DSTROOT/usr/local/include/TrustCache/$f"
done
printf '%s\n' "$TRUSTCACHE_SHA256" | (cd "$DSTROOT/usr/local/include/TrustCache" && sha256sum -c -)

echo "==> KDK shims (third_party/xnu-sdk-shims)"
(cd "$SDK_SHIMS_DIR" && find . -name '*.h' -print) | while read -r f; do
    mkdir -p "$DSTROOT/usr/local/include/$(dirname "$f")"
    install -m644 "$SDK_SHIMS_DIR/$f" "$DSTROOT/usr/local/include/$f"
done

echo "==> libdispatch headers (third_party/libdispatch)"
# The macOS SDK ships os/firehose_buffer_private.h already resolved for the
# kernel (OS_FIREHOSE_SPI=1, KERNEL=1). libdispatch upstream guards the kernel
# declarations behind those macros, so preprocess the header while staging.
UNIFDEF=${UNIFDEF:-$(command -v unifdef)}
if [ -z "$UNIFDEF" ]; then
    echo "stage-xnu-fakeroot.sh: unifdef not found; source scripts/xnu-env.sh" >&2
    exit 1
fi
mkdir -p "$DSTROOT/usr/local/include/os"
# unifdef exits 1 when it changed the file, which is the expected case here.
set +e
"$UNIFDEF" -DKERNEL=1 -DOS_FIREHOSE_SPI=1 \
    "$LIBDISPATCH_DIR/os/firehose_buffer_private.h" \
    > "$DSTROOT/usr/local/include/os/firehose_buffer_private.h"
rc=$?
set -e
if [ "$rc" -gt 1 ]; then
    echo "stage-xnu-fakeroot.sh: unifdef failed ($rc)" >&2
    exit 1
fi

echo "==> pthread typedef headers"
# bsd/sys/types.h and bsd/sys/signal.h include <sys/_pthread/_pthread_*.h>.
# The macOS SDK generates them; XNU only ships _pthread_types.h.
PTHREAD_DIR=$DSTROOT/usr/include/sys/_pthread
mkdir -p "$PTHREAD_DIR"
install -m644 "$ROOT/xnu/EXTERNAL_HEADERS/sys/_pthread/_pthread_types.h" "$PTHREAD_DIR/"
for spec in attr_t:pthread_attr_t cond_t:pthread_cond_t \
            condattr_t:pthread_condattr_t mutex_t:pthread_mutex_t \
            mutexattr_t:pthread_mutexattr_t once_t:pthread_once_t \
            rwlock_t:pthread_rwlock_t rwlockattr_t:pthread_rwlockattr_t \
            t:pthread_t key_t:pthread_key_t; do
    name=${spec%%:*}
    type=${spec##*:}
    guard=$(printf '_SYS__PTHREAD_%s_T_H_' "$name" | tr '[:lower:]' '[:upper:]')
    cat > "$PTHREAD_DIR/_pthread_${name}.h" <<EOF
#ifndef ${guard}
#define ${guard}
#include <sys/_pthread/_pthread_types.h>
typedef __darwin_${type} ${type};
#endif
EOF
done

echo "==> XNU installhdrs ($ARCH_CONFIGS, $KERNEL_CONFIGS)"
make -C "$ROOT/xnu" installhdrs \
    OBJROOT="$OBJROOT" \
    SYMROOT="$SYMROOT" \
    DSTROOT="$DSTROOT" \
    ARCH_CONFIGS="$ARCH_CONFIGS" \
    KERNEL_CONFIGS="$KERNEL_CONFIGS" \
    MACHINE_CONFIGS=NONE \
    ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG="$ARCH_STRING" \
    BUILD_WERROR=0 \
    MAKEJOBS=-j"$JOBS" \
    RC_DARWIN_KERNEL_VERSION="$RC_DARWIN_KERNEL_VERSION" \
    -j"$JOBS"

# INCFLAGS_SDK points at $(SDKROOT)/usr/local/include/kernel, while this XNU's
# installhdrs writes to $(SDKROOT)/usr/local/include directly. The upstream
# Linux build adds an extra -I; a self-referential symlink has the same effect
# without carrying another source patch.
ln -sfn . "$DSTROOT/usr/local/include/kernel"

# firehose.defs imports Mach types generated by installhdrs. Build only
# after staging them, including when CI starts with an empty fakeroot.
echo "==> libfirehose_kernel.a"
FAKEROOT="$DSTROOT" "$ROOT/scripts/build-libfirehose.sh" --jobs "$JOBS"

echo
echo "Fakeroot ready: $DSTROOT"
echo "  headers: $DSTROOT/usr/local/include"
echo "  private: $DSTROOT/System/Library/Frameworks/Kernel.framework/Versions/A/PrivateHeaders"
