#!/usr/bin/env bash
#
# Build the pearOS framebuffer client test as a Darwin Mach-O executable.
# IOKit.framework is not staged in the current userland, so the client uses a
# narrow MIG bridge generated from this tree's device.defs and links only to
# the Mach/Unix RPC and memory primitives exported by libSystem.
#
# Usage:
#   scripts/build-pearframebuffer-client.sh [--force]
#
# Environment:
#   PEAR_FRAMEBUFFER_CLIENT_OUT   output directory (default: build/darwin)
#
# Outputs:
#   build/darwin/libpearframebuffer.a  C client API + narrow XNU MIG bridge
#   build/darwin/pear-framebuffer-test QEMU integration test executable

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${PEAR_FRAMEBUFFER_CLIENT_OUT:-$ROOT/build/darwin}
FORCE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1; shift ;;
        -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
        *) echo "build-pearframebuffer-client.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

# shellcheck disable=SC1091
source "$ROOT/scripts/xnu-env.sh" >/dev/null
source "$ROOT/scripts/lib/darwin-toolchain.sh"
CC=$(find_darwin_cc) || {
    echo "build-pearframebuffer-client.sh: clang is required" >&2
    exit 1
}
LD=$(find_darwin_ld64) || {
    echo "build-pearframebuffer-client.sh: ld64.lld is required" >&2
    exit 1
}
MIG=${MIG:-$XNU_LINUX_PREFIX/bin/mig}
MIGCOM=${MIGCOM:-$XNU_LINUX_PREFIX/bin/migcom}
LIBTOOL=${LIBTOOL:-$XNU_LINUX_PREFIX/bin/libtool}
FAKEROOT=$XNU_FAKEROOT
OBJ=$OUT/.obj/pearframebuffer
APP=$OUT/pear-framebuffer-test
LIB=$OUT/libpearframebuffer.a

if [ "$FORCE" != 1 ] && [ -f "$APP" ] && [ -f "$LIB" ] &&
    [ -z "$(find "$ROOT/src/display" -type f -newer "$APP" -print -quit)" ] &&
    [ "$APP" -nt "$ROOT/xnu/osfmk/device/device.defs" ] &&
    [ "$APP" -nt "$ROOT/scripts/build-pearframebuffer-client.sh" ]; then
    echo "==> PearFramebuffer client already built ($APP); pass --force to rebuild"
    exit 0
fi

mkdir -p "$OBJ"
MIGCC=$CC MIGCOM=$MIGCOM "$MIG" \
    -arch x86_64 -isysroot "$FAKEROOT" -novouchers \
    -DIOKIT=1 -DKERNEL_USER=1 -D__MACH30__ \
    -I"$FAKEROOT/usr/include" -I"$ROOT/xnu/osfmk" -I"$ROOT/xnu" \
    -header "$OBJ/device.h" -user "$OBJ/deviceUser.c" -server /dev/null \
    "$ROOT/xnu/osfmk/device/device.defs"

CFLAGS=(
    --target=x86_64-apple-macosx12.0
    -mmacosx-version-min=12.0
    -O1 -ffreestanding -fno-builtin -fno-stack-protector
    -include stdint.h
    -I"$ROOT/src/include"
    -I"$ROOT/src/display"
    -I"$ROOT/xnu/EXTERNAL_HEADERS"
    -I"$ROOT/src/display/compat"
    -I"$OBJ"
    -I"$FAKEROOT/usr/include"
    -I"$ROOT/xnu/libsyscall/mach"
    -I"$ROOT/xnu/EXTERNAL_HEADERS"
    -I"$ROOT/xnu/osfmk"
    -Wno-everything
)

for source in \
    "$ROOT/src/display/pear_framebuffer_client.c" \
    "$ROOT/src/display/pear_hid_client.c" \
    "$ROOT/src/display/pear_framebuffer_iokit_mig.c" \
    "$ROOT/src/display/pear_framebuffer_test.c" \
    "$OBJ/deviceUser.c"; do
    object=$OBJ/$(basename "${source%.*}").o
    echo "==> $(basename "$source") (Darwin x86_64)"
    "$CC" "${CFLAGS[@]}" -c "$source" -o "$object"
done

echo "==> archive libpearframebuffer.a"
"$LIBTOOL" -static -o "$LIB" \
    "$OBJ/pear_framebuffer_client.o" \
    "$OBJ/pear_hid_client.o" \
    "$OBJ/pear_framebuffer_iokit_mig.o" "$OBJ/deviceUser.o"

echo "==> link pear-framebuffer-test"
"$LD" -arch x86_64 -platform_version macos 12.0 12.0 -e _main \
    -o "$APP" "$OBJ/pear_framebuffer_test.o" "$LIB" \
    "$ROOT/src/display/libSystem.tbd"
file "$APP"
