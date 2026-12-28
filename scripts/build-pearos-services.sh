#!/usr/bin/env bash
#
# Build the upstream LaunchServices and IconServices Mach-O services using
# their BSD recipes and the pinned PureDarwin open headers/runtime.
#
# Usage:
#   scripts/build-pearos-services.sh
#
# Environment:
#   WINDOWSERVER_OUT     shared Darwin build output (default: build/darwin)
#   PEAROS_PD_OUT        PureDarwin package manifest (default: build/darwin-pd)
#   PEAROS_DARWIN_SDK    PureDarwin open-source SDK
#   DARWIN_CC, LD64_LLD  host clang and Mach-O linker overrides

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/darwin}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
SDK=${PEAROS_DARWIN_SDK:?set PEAROS_DARWIN_SDK to the PureDarwin OSS SDK}
SERVICES_LIST=$ROOT/scripts/lib/pearos-services.list
WORK=$(mktemp -d "${TMPDIR:-/tmp}/pearos-system-services.XXXXXX")
cleanup_work() {
    # Nix store headers are read-only; the recipe workspace still needs to be
    # removable by the unprivileged build user.
    chmod -R u+w -- "$WORK" 2>/dev/null || true
    rm -rf -- "$WORK"
}
trap cleanup_work EXIT

if [ ! -f "$PD_OUT/store-paths.env" ]; then
    echo "build-pearos-services.sh: missing $PD_OUT/store-paths.env" >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$PD_OUT/store-paths.env"

for variable in PD_LIBSYSTEM PD_LIBOBJC PD_LIBCXX PD_LIBCXXABI \
    PD_FOUNDATION PD_COREGRAPHICS; do
    eval "package=\${$variable:-}"
    if [ -z "$package" ] || [ ! -d "$package" ]; then
        echo "build-pearos-services.sh: $variable is missing or stale" >&2
        exit 1
    fi
done

for repository in LaunchServices IconServices; do
    source=$ROOT/third_party/pearOS-$repository
    if [ ! -f "$source/build-bsd.sh" ]; then
        echo "build-pearos-services.sh: missing upstream recipe $source/build-bsd.sh" >&2
        exit 1
    fi
    cp -a "$source" "$WORK/$repository"
    # Copied submodule .git files point back into the checkout and are not
    # meaningful in this isolated build workspace.
    rm -f "$WORK/$repository/.git"
done

DARWINATOR=$ROOT/third_party/pearOS-darwinator
if [ ! -d "$DARWINATOR/tests/macho-toolchain" ]; then
    echo "build-pearos-services.sh: missing the upstream Darwin link stubs at $DARWINATOR" >&2
    exit 1
fi
ln -s "$DARWINATOR" "$WORK/darwinator"

. "$ROOT/scripts/lib/darwin-toolchain.sh"
CLANG=$(find_darwin_libcxx_cc)
LD=$(find_darwin_ld64 || true)
if [ -z "$CLANG" ] || [ -z "$LD" ] || [ ! -x "$LD" ]; then
    echo "build-pearos-services.sh: set DARWIN_CC and LD64_LLD to executable tools" >&2
    exit 1
fi
command -v file >/dev/null 2>&1 || {
    echo "build-pearos-services.sh: file utility not found" >&2
    exit 1
}

TOOLBIN=$WORK/toolbin
SDK_WORK=$WORK/sdk-work
mkdir -p "$TOOLBIN" "$SDK_WORK/sdk/ravyn" "$SDK_WORK/sdk/stubs" \
    "$SDK_WORK/llvm-libcxx/libcxx" "$SDK_WORK/llvm-libcxx/libcxxabi"
ln -s "$CLANG" "$TOOLBIN/clang"
ln -s "$SDK/usr" "$SDK_WORK/sdk/usr"
cp -a "$PD_FOUNDATION/usr/include/Foundation" "$SDK_WORK/sdk/ravyn/"
mkdir -p "$SDK_WORK/sdk/ravyn/CoreGraphics"
cp -a "$PD_COREGRAPHICS/System/Library/Frameworks/CoreGraphics.framework/Versions/A/Headers/." \
    "$SDK_WORK/sdk/ravyn/CoreGraphics/"
IOKIT_HEADERS=$ROOT/third_party/PureDarwin/src/Libraries/IOKit/include/IOKit
if [ ! -d "$IOKIT_HEADERS" ]; then
    echo "build-pearos-services.sh: missing pinned PureDarwin IOKit headers: $IOKIT_HEADERS" >&2
    exit 1
fi
cp -a "$IOKIT_HEADERS" "$SDK_WORK/sdk/ravyn/"
# PureDarwin's IOKit tree intentionally leaves a few public primitive types in
# the open Darwin SDK. Fill only missing headers so its own declarations remain
# authoritative, matching the upstream-app private SDK setup.
cp -a -n \
    "$SDK/System/Library/Frameworks/IOKit.framework/Headers/." \
    "$SDK_WORK/sdk/ravyn/IOKit/"
cp -a "$ROOT/third_party/PureDarwin/src/Libraries/IOKit/include/PDIOKitLib.h" \
    "$SDK_WORK/sdk/ravyn/"
patch --silent --forward -p1 -d "$SDK_WORK/sdk/ravyn" \
    < "$ROOT/patches/puredarwin/0004-userspace-iokit-constants.patch"
# PureDarwin exposes CoreFoundation/CoreFoundation.h through a self-referencing
# include symlink; copy the include directory's contents under that namespace.
mkdir -p "$SDK_WORK/sdk/ravyn/CoreFoundation"
cp -a "$PD_COREF/include/." "$SDK_WORK/sdk/ravyn/CoreFoundation/"
# Upstream recipes adjust CGFloat declarations in their private header copy.
chmod -R u+w "$SDK_WORK/sdk/ravyn"

# The Support dylib recipe needs libc++ headers. Reuse the headers generated
# with PureDarwin's matching runtime instead of cloning another LLVM tree.
ln -s "$PD_LIBCXX/usr/include/c++/v1" "$SDK_WORK/libcxx-cfg"
ln -s "$PD_LIBCXX/usr/include/c++/v1" \
    "$SDK_WORK/llvm-libcxx/libcxx/include"
ln -s "$PD_LIBCXXABI/usr/include" \
    "$SDK_WORK/llvm-libcxx/libcxxabi/include"

export PATH="$TOOLBIN:$PATH"
export SDK_WORK
export DARWIN_CC=$CLANG
export LD64_LLD=$LD
export PD_LIBSYSTEM
export PEAROS_CLANG_RESOURCE_INCLUDE=$("$CLANG" -print-resource-dir)/include

echo "==> pearOS LaunchServices (upstream BSD cross-build)"
patch --silent --forward -p1 -d "$WORK/LaunchServices" \
    < "$ROOT/patches/pearOS-LaunchServices/0001-linux-cross-toolchain.patch"
patch --silent --forward -p1 -d "$WORK/LaunchServices" \
    < "$ROOT/patches/pearOS-LaunchServices/0002-puredarwin-foundation-headers.patch"
patch --silent --forward -p1 -d "$WORK/LaunchServices" \
    < "$ROOT/patches/pearOS-LaunchServices/0003-puredarwin-support-headers.patch"
patch --silent --forward -p1 -d "$WORK/LaunchServices" \
    < "$ROOT/patches/pearOS-LaunchServices/0004-weak-unavailable-private-frameworks.patch"
patch --silent --forward -p1 -d "$WORK/LaunchServices" \
    < "$ROOT/patches/pearOS-LaunchServices/0006-puredarwin-nsurl-bookmarks.patch"
patch --silent --forward -p1 -d "$WORK/LaunchServices" \
    < "$ROOT/patches/pearOS-LaunchServices/0007-link-shared-xpc-provider.patch"
patch --silent --forward -p1 -d "$WORK/LaunchServices" \
    < "$ROOT/patches/pearOS-LaunchServices/0008-weak-open-application-import.patch"
patch --silent --forward -p1 -d "$WORK/LaunchServices" \
    < "$ROOT/patches/pearOS-LaunchServices/0009-serialize-peer-requests.patch"
sh "$WORK/LaunchServices/build-bsd.sh" "$WORK/out/LaunchServices"
DARWINATOR="$DARWINATOR" \
    sh "$WORK/LaunchServices/opentool/build-bsd.sh" "$WORK/out/opentool"

echo "==> pearOS IconServices (upstream BSD cross-build)"
patch --silent --forward -p1 -d "$WORK/IconServices" \
    < "$ROOT/patches/pearOS-IconServices/0001-linux-cross-toolchain.patch"
patch --silent --forward -p1 -d "$WORK/IconServices" \
    < "$ROOT/patches/pearOS-IconServices/0002-puredarwin-foundation-headers.patch"
sh "$WORK/IconServices/build-bsd.sh" "$WORK/out/IconServices"

echo "==> pearOS libLaunchServicesSupport (upstream BSD cross-build)"
sh "$WORK/LaunchServices/libLaunchServicesSupport/build-bsd.sh" \
    "$WORK/out/libLaunchServicesSupport"

for name in lsd launchservicesd settingspanes; do
    source=$WORK/out/LaunchServices/$name
    if ! file -b "$source" | rg -q '^Mach-O 64-bit x86_64 executable'; then
        echo "build-pearos-services.sh: $name is not an x86_64 Mach-O executable" >&2
        file "$source" >&2
        exit 1
    fi
done
if ! "${LLVM_NM:-llvm-nm}" -m -u "$WORK/out/LaunchServices/launchservicesd" |
    rg -q '_xpc_copy \(from libSystem\)$'; then
    echo "build-pearos-services.sh: launchservicesd must bind xpc_copy to libSystem" >&2
    exit 1
fi
for name in iconservicesagent iconservicesd; do
    source=$WORK/out/IconServices/$name
    if ! file -b "$source" | rg -q '^Mach-O 64-bit x86_64 executable'; then
        echo "build-pearos-services.sh: $name is not an x86_64 Mach-O executable" >&2
        file "$source" >&2
        exit 1
    fi
done
SUPPORT=$WORK/out/libLaunchServicesSupport/libLaunchServicesSupport.dylib
if ! file -b "$SUPPORT" | rg -q '^Mach-O 64-bit x86_64 dynamically linked shared library'; then
    echo "build-pearos-services.sh: libLaunchServicesSupport is not an x86_64 Mach-O dylib" >&2
    file "$SUPPORT" >&2
    exit 1
fi

mkdir -p "$OUT"
install -m 0755 "$WORK/out/LaunchServices/lsd" "$OUT/lsd"
install -m 0755 "$WORK/out/LaunchServices/launchservicesd" "$OUT/launchservicesd"
install -m 0755 "$WORK/out/LaunchServices/settingspanes" "$OUT/settingspanes"
install -D -m 0755 "$WORK/out/opentool/open" \
    "$OUT/launch-services-open/open"
install -m 0755 "$WORK/out/IconServices/iconservicesagent" "$OUT/iconservicesagent"
install -m 0755 "$WORK/out/IconServices/iconservicesd" "$OUT/iconservicesd"
install -m 0755 "$SUPPORT" "$OUT/libLaunchServicesSupport.dylib"

echo "Built LaunchServices, IconServices, and the weak-import-safe open client."
