#!/usr/bin/env bash
#
# Build the stub kext for pearBoot's booter-kext payload.
#
# Produces a bundle under build/kexts/<Name>.kext whose Contents/MacOS/<Name>
# is an MH_KEXT_BUNDLE Mach-O whose undefined symbols KXLD has to resolve
# against the running kernel at load time. That is the whole point: nothing
# here is resolved against Apple's SDK, and no symbol the kernel does not
# export is required.
#
# The kernel build must have run first: this uses the same staged headers
# (build/xnu/obj/EXPORT_HDRS) the kernel itself was built with.
#
# Usage:
#   scripts/build-kexts.sh [--force]
#
# Environment:
#   OUT   output root (default: <repo>/build/kexts)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

KEXT_NAME=PearBootStub
KEXT_SRC=$ROOT/src/kexts/pearboot_stub
KEXT_OUT=${OUT:-$ROOT/build/kexts}

source "$ROOT/scripts/xnu-env.sh" >/dev/null

EXTERNAL=$ROOT/xnu/EXTERNAL_HEADERS
# Header staging output of the kernel build, not DSTROOT: it is where the
# per-component installhdrs trees live (EXPORT_HDRS/<component>).
EXPORT_HDRS=${OBJROOT:-$ROOT/build/xnu/obj}/EXPORT_HDRS
SDK_INCLUDE=${XNU_FAKEROOT}/usr/local/include/kernel

mkdir -p "$KEXT_OUT/$KEXT_NAME.kext/Contents/MacOS"

if [ -f "$KEXT_OUT/$KEXT_NAME.kext" ] && [ "${1:-}" != "--force" ]; then
    echo "==> kext already built ($KEXT_NAME.kext); pass --force to rebuild"
    exit 0
fi

echo "==> kext $KEXT_NAME"

OBJ=$KEXT_OUT/$KEXT_NAME.o
# No -g: DWARF debug symbols become N_STAB entries in the Mach-O symbol
# table, and KXLD rejects a kext whose symbol table holds any of them.
#
# -DXNU_TARGET_OS_OSX is not cosmetic: it selects APPLE_KEXT_VTABLE_PADDING=1
# in OSMetaClass.h, the same value the kernel itself is built with (see
# DEPLOYMENT_TARGET_FLAGS in xnu/makedefs/MakeInc.def). Without it every class
# loses its reserved vtable slots (OSMetaClassBase 4, OSObject 16,
# IORegistryEntry 32, IOService 46 = 98 slots), the kext's IOService vtable
# ends up 168 entries instead of the kernel's 266, and KXLD rejects the
# subclass as binary-incompatible. The same macro also selects the
# APPLE_KEXT_ALIGN_CONTAINERS value, so object layouts must match for the
# kernel too. Keep this in sync with the kernel build configuration.
"$CC" --cxx -xc++ "$KEXT_SRC/stub.cpp" -o "$OBJ" -c -g0 \
    -nostdlibinc -ferror-limit=10000 -fno-builtin -fno-common \
    -fsigned-bitfields -fno-c++-static-destructors \
    -std=gnu++2b -fsized-deallocation -fapple-kext -static \
    -arch x86_64 \
    -Dx86_64 -DX86_64 -D__X86_64__ -DLP64 \
    -DKERNEL -DKERNEL_PRIVATE -DXNU_KERNEL_PRIVATE -DPRIVATE \
    -DXNU_TARGET_OS_OSX=1 \
    -DAPPLE -D__MACHO__=1 -Dvolatile=__volatile \
    -I"$EXTERNAL" \
    -I"$EXPORT_HDRS/osfmk" \
    -I"$EXPORT_HDRS/bsd" \
    -I"$EXPORT_HDRS/libkern" \
    -I"$EXPORT_HDRS/iokit" \
    -I"$EXPORT_HDRS/pexpert" \
    -I"$SDK_INCLUDE"

BUNDLE=$KEXT_OUT/$KEXT_NAME.kext
LINKED=$BUNDLE/Contents/MacOS/$KEXT_NAME

# -kext makes an MH_KEXT_BUNDLE. Undefined symbols stay undefined on purpose:
# KXLD resolves them from the kernel's exports when it links the kext.
# -keep_relocs is essential: KXLD uses the external relocation table to resolve
# vtable entries and patch references after loading. A normal final kext image
# omits that table, causing KXLD to reject every IOKit class vtable as malformed.
$XNU_LINUX_PREFIX/bin/ld -kext -keep_relocs -arch x86_64 -static -o "$LINKED" "$OBJ"
cp "$KEXT_SRC/Info.plist" "$BUNDLE/Contents/Info.plist"
rm -f "$OBJ"

echo
echo "kext bundle: $BUNDLE"
file "$LINKED"
echo "undefined (KXLD resolves these from the kernel): $(nm -u "$LINKED" | wc -l)"
echo "kmod symbol present: $(nm "$LINKED" | grep -c ' D _kmod_info')"
