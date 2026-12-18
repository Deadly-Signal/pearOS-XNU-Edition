#!/usr/bin/env bash
#
# Build the kext bundles pearBoot embeds as booter kexts.
#
# Produces, under build/kexts:
#
#   PearBootStub.kext        the minimal KXLD smoke test (src/kexts)
#   PearPCIScan.kext         PCI root enumerator/provider (src/kexts)
#   PearVirtIO.kext          modern VirtIO PCI transport (src/kexts)
#   IOStorageFamily.kext     vendored Apple storage family (third_party)
#   ext4.kext                vendored PureDarwin ext4 filesystem (third_party)
#
# Each bundle's Contents/MacOS/<Name> is an MH_KEXT_BUNDLE Mach-O whose
# undefined symbols KXLD resolves against the running kernel at load time.
# Nothing here is resolved against an Apple SDK, and no symbol the kernel does
# not export is required.
#
# The kernel build must have run first: this uses the same staged headers
# (build/xnu/obj/EXPORT_HDRS) the kernel itself was built with.
#
# Usage:
#   scripts/build-kexts.sh [--force] [--only NAME]
#
# Environment:
#   OUT            output root (default: <repo>/build/kexts)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

OUT=${OUT:-$ROOT/build/kexts}
FORCE=0
ONLY=
while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1; shift ;;
        --only) ONLY=$2; shift 2 ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "build-kexts.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

source "$ROOT/scripts/xnu-env.sh" >/dev/null

# Concurrent --only builds must never remove another compiler's input files.
STAGE=$(mktemp -d "${TMPDIR:-/tmp}/pear-kexts.XXXXXXXX")
trap 'rm -rf "$STAGE"' EXIT

EXTERNAL=$ROOT/xnu/EXTERNAL_HEADERS
# Header staging output of the kernel build, not DSTROOT: it is where the
# per-component installhdrs trees live (EXPORT_HDRS/<component>).
EXPORT_HDRS=${OBJROOT:-$ROOT/build/xnu/obj}/EXPORT_HDRS
SDK_INCLUDE=${XNU_FAKEROOT}/usr/local/include/kernel
# <TargetConditionals.h> is not in XNU's open-source tree; the project's SDK
# shim supplies a macOS-flavoured one (see third_party/xnu-sdk-shims).
SDK_SHIMS=$ROOT/third_party/xnu-sdk-shims

# Kept out of every kext: DWARF debug symbols become N_STAB entries in the
# Mach-O symbol table and KXLD rejects a kext whose symbol table holds any.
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
#
# -DXNU_PLATFORM_MacOSX selects the Bullseye KPI declarations in sys/cdefs.h;
# without it the exported MALLOC/FREE wrappers are compiled out.
#
# XNU_KERNEL_PRIVATE is deliberately *not* defined: that is the in-kernel-only
# tier. It hides the exported MALLOC/FREE wrappers (sys/malloc.h) and switches
# IOLib.h to IOMalloc_internal()/kheap-internal symbols the kernel does not
# export, so KXLD would fail to link. Kexts, including Apple's own families,
# are built with KERNEL_PRIVATE only. On the KERNEL_PRIVATE path
# APPLE_KEXT_VTABLE_PADDING comes from <TargetConditionals.h>, which the
# clang driver resolves to its own macOS builtin (TARGET_OS_IPHONE 0, so the
# padding is 1, matching the kernel). Do not put the toolchain's compat
# directory on the include path here: its TargetConditionals.h describes the
# arm64 iOS build and would set the padding to 0, and KXLD then rejects every
# vtable as malformed.
COMMON_FLAGS=(
    -g0 -nostdlibinc -ferror-limit=10000 -fno-builtin -fno-common
    -fsigned-bitfields -fno-c++-static-destructors
    -static -arch x86_64
    # Kernel and kext code runs on the same per-thread kernel stack that
    # handles interrupts. x86-64 leaf functions otherwise keep locals in the
    # red zone below %rsp, which an interrupt handler on the same CPU
    # overwrites (this corrupted ext4_vget's vtype and returned EIO for
    # launchd during early boot). Match the kernel's -mkernel behaviour.
    -mno-red-zone
    -Dx86_64 -DX86_64 -D__X86_64__ -DLP64
    -DKERNEL -DKERNEL_PRIVATE -DPRIVATE
    -DXNU_TARGET_OS_OSX=1 -DXNU_PLATFORM_MacOSX=1
    -DAPPLE -D__MACHO__=1 -Dvolatile=__volatile
    -I"$EXTERNAL"
    -I"$EXPORT_HDRS/osfmk"
    -I"$EXPORT_HDRS/bsd"
    -I"$EXPORT_HDRS/libkern"
    -I"$EXPORT_HDRS/iokit"
    -I"$EXPORT_HDRS/pexpert"
    -I"$SDK_INCLUDE"
    -I"$SDK_SHIMS"
    # Private IOKit headers that installhdrs does not export (IOKit/pwr_mgt/
    # IOPMPrivate.h) and the DriverKit .iig headers live only in the source
    # tree, so put them last: exported headers still win for every public one.
    -I"$ROOT/xnu/iokit"
    -I"$ROOT/xnu/iokit/DriverKit"
)

# One flag list per language: clang only accepts a few of these (notably
# -fapple-kext and -fsized-deallocation) for C++, and warns for C.
CXX_FLAGS=(-std=gnu++2b -xc++ -fapple-kext -fsized-deallocation)
C_FLAGS=(-std=gnu11 -xc)

# The stub has always been built with the in-kernel private tier; keep its
# flags exactly as they were so the proven KXLD path is unchanged.
STUB_EXTRA_FLAGS=(-DXNU_KERNEL_PRIVATE)

# build_one NAME BUNDLE_DIR INFO_PLIST [EXTRA_FLAGS...]
#
# Compiles $BUNDLE_DIR/srcs/*.c, *.cpp into the bundle, plus the pearOS glue
# sources in $BUNDLE_DIR/extras. -kext makes an MH_KEXT_BUNDLE; undefined
# symbols stay undefined on purpose so KXLD resolves them from the kernel
# exports, and -keep_relocs keeps the external relocation table KXLD patches
# vtables with. A normally linked final kext image omits that table, which
# makes KXLD reject every IOKit class vtable as malformed.
build_one() {
    local name=$1 src=$2 info=$3
    shift 3
    local extra=("$@")

    local bundle=$OUT/$name.kext
    local objdir=$STAGE/obj/$name
    rm -rf "$objdir" "$bundle"
    mkdir -p "$objdir" "$bundle/Contents/MacOS"

    echo "==> kext $name"

    local objs=()
    local f
    for f in "$src"/srcs/*.c; do
        [ -e "$f" ] || continue
        local o=$objdir/$(basename "${f%.c}").o
        "$CC" "${C_FLAGS[@]}" "${COMMON_FLAGS[@]}" "${extra[@]}" \
            -I"$src/extras" -I"$src/srcs" "$f" -o "$o" -c
        objs+=("$o")
    done
    for f in "$src"/srcs/*.cpp; do
        [ -e "$f" ] || continue
        local o=$objdir/$(basename "${f%.cpp}").o
        "$CC" --cxx "${CXX_FLAGS[@]}" "${COMMON_FLAGS[@]}" "${extra[@]}" \
            -I"$src/extras" -I"$src/srcs" -I"$src/include" "$f" -o "$o" -c
        objs+=("$o")
    done
    for f in "$src"/extras/*.cpp; do
        [ -e "$f" ] || continue
        local o=$objdir/$(basename "${f%.cpp}").o
        "$CC" --cxx "${CXX_FLAGS[@]}" "${COMMON_FLAGS[@]}" "${extra[@]}" \
            -I"$src/extras" -I"$src/srcs" -I"$src/include" "$f" -o "$o" -c
        objs+=("$o")
    done
    local linked=$bundle/Contents/MacOS/$name
    "$XNU_LINUX_PREFIX/bin/ld" -kext -keep_relocs -arch x86_64 -static \
        -o "$linked" "${objs[@]}"
    cp "$info" "$bundle/Contents/Info.plist"
    rm -rf "$objdir"

    echo "kext bundle: $bundle"
    file "$linked"
    echo "undefined (KXLD resolves these from the kernel): $(nm -u "$linked" | wc -l)"
    if ! nm "$linked" | grep -E ' D _kmod_info$' >/dev/null; then
        echo "build-kexts.sh: $name lacks _kmod_info; KXLD cannot load it" >&2
        rm -f "$linked"
        return 1
    fi
    echo "kmod symbol present: 1"
}

want() {
    [ -z "$ONLY" ] || [ "$ONLY" = "$1" ]
}

# The stub carries its own kmod_info and driver class.
if want PearBootStub; then
    STUB_SRC=$STAGE/PearBootStub
    rm -rf "$STUB_SRC"
    mkdir -p "$STUB_SRC/srcs"
    cp "$ROOT/src/kexts/pearboot_stub/stub.cpp" "$STUB_SRC/srcs/"
    if [ "$FORCE" = 1 ] || [ ! -f "$OUT/PearBootStub.kext/Contents/MacOS/PearBootStub" ]; then
        build_one PearBootStub "$STUB_SRC" "$ROOT/src/kexts/pearboot_stub/Info.plist" \
            "${STUB_EXTRA_FLAGS[@]}"
    else
        echo "==> kext already built (PearBootStub.kext); pass --force to rebuild"
    fi
fi

# q35 PCI root enumerator, resource owner and device-nub publisher.
if want PearPCIScan; then
    PCI_SRC=$STAGE/PearPCIScan
    rm -rf "$PCI_SRC"
    mkdir -p "$PCI_SRC/srcs"
    cp "$ROOT/src/kexts/pear_pci_scan/"{pci_scan.cpp,*.h} "$PCI_SRC/srcs/"
    if [ "$FORCE" = 1 ] || [ ! -f "$OUT/PearPCIScan.kext/Contents/MacOS/PearPCIScan" ]; then
        build_one PearPCIScan "$PCI_SRC" "$ROOT/src/kexts/pear_pci_scan/Info.plist"
    else
        echo "==> kext already built (PearPCIScan.kext); pass --force to rebuild"
    fi
fi

# This regression kext is not part of a normal image or default build.
if [ "$ONLY" = PearPCIIRQTest ]; then
    IRQ_TEST_SRC=$STAGE/PearPCIIRQTest
    mkdir -p "$IRQ_TEST_SRC/srcs"
    cp "$ROOT/tests/kexts/pear_pci_irq/edu.cpp" "$IRQ_TEST_SRC/srcs/"
    build_one PearPCIIRQTest "$IRQ_TEST_SRC" "$ROOT/tests/kexts/pear_pci_irq/Info.plist"
fi

# Modern VirtIO PCI transport and device personalities. The network and block
# drivers share one transport implementation, so the capability walker, split
# queue setup and DMA handling exist in exactly one place.
if want PearVirtIO; then
    VIRTIO_SRC=$STAGE/PearVirtIO
    rm -rf "$VIRTIO_SRC"
    mkdir -p "$VIRTIO_SRC/srcs"
    cp "$ROOT/src/kexts/pear_virtio/virtio_common.h" "$VIRTIO_SRC/srcs/"
    cp "$ROOT/src/kexts/pear_virtio/virtio_common.cpp" "$VIRTIO_SRC/srcs/"
    cp "$ROOT/src/kexts/pear_virtio/virtio_pci.cpp" "$VIRTIO_SRC/srcs/"
    cp "$ROOT/src/kexts/pear_virtio/virtio_blk.cpp" "$VIRTIO_SRC/srcs/"
    cp "$ROOT/src/kexts/pear_virtio/virtio_input.cpp" "$VIRTIO_SRC/srcs/"
    # The block device subclasses IOBlockStorageDevice, whose headers ship with
    # IOStorageFamily rather than the kernel SDK; put them where the angle-bracket
    # include finds them, matching IOStorageFamily's own installed layout.
    mkdir -p "$VIRTIO_SRC/include/IOKit/storage"
    cp "$ROOT"/third_party/IOStorageFamily/*.h "$VIRTIO_SRC/include/IOKit/storage/"
    if [ "$FORCE" = 1 ] || [ ! -f "$OUT/PearVirtIO.kext/Contents/MacOS/PearVirtIO" ]; then
        build_one PearVirtIO "$VIRTIO_SRC" "$ROOT/src/kexts/pear_virtio/Info.plist"
    else
        echo "==> kext already built (PearVirtIO.kext); pass --force to rebuild"
    fi
fi

# VirtIO GPU 2D, on the same shared transport as the network/block drivers.
if want PearVirtIOGpu; then
    VIRTIO_GPU_SRC=$STAGE/PearVirtIOGpu
    rm -rf "$VIRTIO_GPU_SRC"
    mkdir -p "$VIRTIO_GPU_SRC/srcs"
    cp "$ROOT/src/kexts/pear_virtio/virtio_common.h" "$VIRTIO_GPU_SRC/srcs/"
    cp "$ROOT/src/kexts/pear_virtio/virtio_common.cpp" "$VIRTIO_GPU_SRC/srcs/"
    cp "$ROOT/src/kexts/pear_virtio_gpu/virtio_gpu.cpp" "$VIRTIO_GPU_SRC/srcs/"
    mkdir -p "$VIRTIO_GPU_SRC/include/pearos"
    cp "$ROOT/src/include/pearos/pear_framebuffer.h" \
        "$VIRTIO_GPU_SRC/include/pearos/"
    cp "$ROOT/src/kexts/pear_virtio_gpu/gpu_console.h" "$VIRTIO_GPU_SRC/srcs/"
    cp "$ROOT/src/kexts/pear_virtio_gpu/gpu_console.cpp" "$VIRTIO_GPU_SRC/srcs/"
    if [ "$FORCE" = 1 ] || [ ! -f "$OUT/PearVirtIOGpu.kext/Contents/MacOS/PearVirtIOGpu" ]; then
        build_one PearVirtIOGpu "$VIRTIO_GPU_SRC" "$ROOT/src/kexts/pear_virtio_gpu/Info.plist"
    else
        echo "==> kext already built (PearVirtIOGpu.kext); pass --force to rebuild"
    fi
fi

# QEMU standard VGA linear-framebuffer driver.
if want PearVGA; then
    VGA_SRC=$STAGE/PearVGA
    rm -rf "$VGA_SRC"
    mkdir -p "$VGA_SRC/srcs"
    cp "$ROOT/src/kexts/pear_vga/vga.cpp" "$VGA_SRC/srcs/"
    cp "$ROOT/src/kexts/pear_vga/svga2_geometry.h" "$VGA_SRC/srcs/"
    mkdir -p "$VGA_SRC/include/pearos"
    cp "$ROOT/src/include/pearos/pear_framebuffer.h" \
        "$VGA_SRC/include/pearos/"
    if [ "$FORCE" = 1 ] || [ ! -f "$OUT/PearVGA.kext/Contents/MacOS/PearVGA" ]; then
        build_one PearVGA "$VGA_SRC" "$ROOT/src/kexts/pear_vga/Info.plist"
    else
        echo "==> kext already built (PearVGA.kext); pass --force to rebuild"
    fi
fi

# QEMU RAMFB over fw_cfg.
if want PearRamfb; then
    RAMFB_SRC=$STAGE/PearRamfb
    rm -rf "$RAMFB_SRC"
    mkdir -p "$RAMFB_SRC/srcs"
    cp "$ROOT/src/kexts/pear_ramfb/ramfb.cpp" "$RAMFB_SRC/srcs/"
    if [ "$FORCE" = 1 ] || [ ! -f "$OUT/PearRamfb.kext/Contents/MacOS/PearRamfb" ]; then
        build_one PearRamfb "$RAMFB_SRC" "$ROOT/src/kexts/pear_ramfb/Info.plist"
    else
        echo "==> kext already built (PearRamfb.kext); pass --force to rebuild"
    fi
fi

# Apple's IOStorageFamily. The Info.plist has one `#if TARGET_OS_OSX` block
# (upstream expects the build system to run it through the preprocessor), so
# unifdef it here instead of editing the vendored file.
if want IOStorageFamily; then
    ISF_SRC=$STAGE/IOStorageFamily
    rm -rf "$ISF_SRC"
    mkdir -p "$ISF_SRC/srcs" "$ISF_SRC/extras" "$ISF_SRC/include/IOKit/storage"
    cp "$ROOT"/third_party/IOStorageFamily/*.cpp "$ISF_SRC/srcs/"
    # Upstream keeps the headers flat and the build system installs them into
    # <Kernel.framework>/Headers/IOKit/storage/. Reproduce that layout for the
    # angle-bracket includes, and keep a copy next to the .cpp files for the
    # quoted ones ("IORequest.h").
    cp "$ROOT"/third_party/IOStorageFamily/*.h "$ISF_SRC/srcs/"
    cp "$ROOT"/third_party/IOStorageFamily/*.h "$ISF_SRC/include/IOKit/storage/"
    # Upstream 337's IOBlockStorageDriver casts its provider to
    # IOUserBlockStorageDevice, a dext class that only exists as an .iig
    # definition. Generate the kernel-side header plus the RPC forwarders with
    # the same iig shim the kernel build uses; nothing instantiates the class
    # in a booter kext, it only has to link.
    "$XNU_LINUX_PREFIX/bin/iig" \
        --def "$ROOT/third_party/IOStorageFamily/BlockStorageDeviceDriverKit/IOUserBlockStorageDevice.iig" \
        --header "$ISF_SRC/extras/IOUserBlockStorageDevice.h" \
        --impl "$ISF_SRC/extras/IOUserBlockStorageDevice.iig.cpp"
    cp "$ROOT/src/kexts/iostoragefamily/glue.cpp" "$ISF_SRC/srcs/"
    # unifdef exits 1 when it had to strip lines, which is exactly the case
    # here; only a missing output file is a real failure.
    "$XNU_LINUX_PREFIX/bin/unifdef" -DTARGET_OS_OSX \
        -o "$ISF_SRC/Info.plist.base" \
        "$ROOT/third_party/IOStorageFamily/Info.plist" || true
    # Add the pearOS load anchor (see src/kexts/iostoragefamily/glue.cpp and
    # add-load-anchor.py): every upstream personality matches IOMedia, a class
    # this kext defines, so nothing would otherwise request the kext.
    python3 "$ROOT/src/kexts/iostoragefamily/add-load-anchor.py" \
        "$ISF_SRC/Info.plist.base" "$ISF_SRC/Info.plist"
    rm -f "$ISF_SRC/Info.plist.base"
    if [ "$FORCE" = 1 ] || [ ! -f "$OUT/IOStorageFamily.kext/Contents/MacOS/IOStorageFamily" ]; then
        build_one IOStorageFamily "$ISF_SRC" "$ISF_SRC/Info.plist"
    else
        echo "==> kext already built (IOStorageFamily.kext); pass --force to rebuild"
    fi
fi

# PureDarwin's ext4 filesystem. Pure-C sources; the IOService personality in
# ext4_iokit.cpp does the vfs_fsadd registration, so the bundle only needs a
# kmod_info stub for KXLD to find.
if want ext4; then
    EXT4_SRC=$STAGE/ext4
    rm -rf "$EXT4_SRC"
    mkdir -p "$EXT4_SRC/srcs"
    cp "$ROOT"/third_party/puredarwin-ext4/*.c "$ROOT"/third_party/puredarwin-ext4/*.h "$EXT4_SRC/srcs/" 2>/dev/null || true
    cp "$ROOT"/third_party/puredarwin-ext4/*.cpp "$EXT4_SRC/srcs/"
    cp "$ROOT/src/kexts/ext4/glue.cpp" "$EXT4_SRC/srcs/"
    if [ "$FORCE" = 1 ] || [ ! -f "$OUT/ext4.kext/Contents/MacOS/ext4" ]; then
        build_one ext4 "$EXT4_SRC" "$ROOT/third_party/puredarwin-ext4/Info.plist"
    else
        echo "==> kext already built (ext4.kext); pass --force to rebuild"
    fi
fi
