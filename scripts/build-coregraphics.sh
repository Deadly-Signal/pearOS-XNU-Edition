#!/usr/bin/env bash
#
# Cross-build the ravynos CoreGraphics source set used as pearOS's starting
# point, with downstream ABI and software-WindowServer adaptations.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SRC=$ROOT/third_party/pearOS-CoreGraphics/upstream/ravynos-CoreGraphics
PD_SRC=$ROOT/third_party/PureDarwin/src/Frameworks/CoreGraphics
PD_CF_PRIVATE=$ROOT/third_party/PureDarwin/src/Frameworks/CoreFoundation/Base.subproj
WS_SRC=$ROOT/third_party/pearOS-WindowServer
OUT=${1:-$ROOT/build/darwin/coregraphics-source}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
FRAMEBUFFER_CLIENT_LIB=${PEAROS_FRAMEBUFFER_CLIENT_LIB:-$ROOT/build/darwin/libpearframebuffer.a}
onyx_overlay=${PEAROS_ONYX2D_ROOT:-${PD_ONYX2D:-}}

if [ -f "$PD_OUT/store-paths.env" ]; then
    # shellcheck disable=SC1090
    . "$PD_OUT/store-paths.env"
fi
PD_ONYX2D=${onyx_overlay:-${PD_ONYX2D:-}}

if [ ! -f "$FRAMEBUFFER_CLIENT_LIB" ]; then
    echo "build-coregraphics.sh: missing $FRAMEBUFFER_CLIENT_LIB; run scripts/build-pearframebuffer-client.sh first" >&2
    exit 1
fi

for name in LIBSYSTEM LIBSYSTEM_LINK LIBOBJC COREF FOUNDATION ONYX2D CORETEXT FREETYPE LIBPNG LIBJPEG ZLIB; do
    eval "path=\${PD_$name:-}"
    if [ -z "$path" ] || [ ! -d "$path" ]; then
        echo "build-coregraphics.sh: missing PD_$name (fetch the complete PureDarwin graphics dependency set)" >&2
        exit 1
    fi
done

for source in CGAffineTransform.m CGBitmapContext.m CGContext.m CGWindow.m Info.plist; do
    if [ ! -f "$SRC/$source" ]; then
        echo "build-coregraphics.sh: missing pinned source $SRC/$source" >&2
        exit 1
    fi
done
for source in "$PD_SRC/CGEvent.m" "$PD_SRC/CGWindowList.m" \
    "$PD_SRC/CGWindowList.h" "$PD_CF_PRIVATE/CFObjCMessage.h" \
    "$PD_SRC/CGExtras.m" "$PD_SRC/CGColorSpace.m" "$PD_SRC/CGFont.m" \
    "$PD_SRC/CGFont.h" "$PD_SRC/CGAffineTransform.m" \
    "$PD_SRC/CGPDFContext.m" \
    "$WS_SRC/src/evrec.c" \
    "$ROOT/src/display/pearos-cgdisplay.c" \
    "$ROOT/src/display/pearos-cgpath-compat.c" \
    "$ROOT/src/display/pearos-cgdata-provider.c"; do
    if [ ! -f "$source" ]; then
        echo "build-coregraphics.sh: missing event-tap source $source" >&2
        exit 1
    fi
done

# shellcheck disable=SC1091
. "$ROOT/scripts/xnu-env.sh" >/dev/null
. "$ROOT/scripts/lib/darwin-toolchain.sh"
CC=$(find_darwin_cc)
LD=$(find_darwin_ld64)
SDK=${PEAROS_DARWIN_SDK:?set PEAROS_DARWIN_SDK to the PureDarwin OSS SDK}
SDK=$(cd "$SDK" && pwd)
VERSION=${PEAROS_DARWIN_MIN_VERSION:-26.5}

mkdir -p "$OUT/System/Library/Frameworks" "$OUT/usr/lib" "$OUT/usr/include"
WORK=$(mktemp -d "$OUT/.build.XXXXXX")
LOG=$OUT/build.log
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/source" "$WORK/staged/CoreGraphics" "$WORK/cf-headers" \
    "$WORK/private-headers/CoreFoundation"
: > "$LOG"

# Build from a fresh mirror so repeated runs never stack patches onto an old
# generated tree or modify the pinned upstream submodule.
cp -R "$SRC/." "$WORK/source/"
# pearOS BSD's CoreGraphics repository is still a planned source cache for
# CGEvent. Use PureDarwin's implemented event value model until that port is
# available, then layer the pearOS socket-backed event taps onto that file.
cp "$PD_SRC/CGEvent.m" "$WORK/source/CGEvent.m"
# The event overlay is generated against PureDarwin's file, independently of
# the ravynOS source mirror; give Git its exact base for a three-way apply.
git -C "$WORK/source" init -q
git -C "$WORK/source" add CGEvent.m
git -C "$WORK/source" apply --3way "$ROOT/patches/coregraphics/0028-pearos-event-cursor-location.patch"
cp "$PD_SRC/CGWindowList.m" "$WORK/source/CGWindowList.m"
cp "$PD_SRC/CGWindowList.h" "$WORK/source/CGWindowList.h"
cp "$ROOT/src/display/pearos-cgeventtap.inc" "$WORK/source/"
cp "$PD_CF_PRIVATE/CFObjCMessage.h" \
    "$WORK/private-headers/CoreFoundation/CFObjCMessage.h"
patch --silent --forward -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0020-puredarwin-window-list-cfstring-include.patch"
patch --silent --forward -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0021-puredarwin-cgimage-type-id.patch"
patch --silent --forward -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0022-puredarwin-cgpath-add-rounded-rect.patch"
patch --silent --forward -p1 -d "$WORK/source" \
    < "$ROOT/patches/puredarwin/0001-pearos-coregraphics-event-taps.patch"
for patch_file in \
    0001-puredarwin-cgfloat-abi.patch \
    0003-puredarwin-corefoundation-geometry.patch \
    0004-puredarwin-coregraphics-abi-declarations.patch \
    0005-puredarwin-coregraphics-window-header-deps.patch \
    0006-puredarwin-window-software-cgl-type.patch \
    0008-pearos-named-color-spaces.patch \
    0009-puredarwin-cgwindow-c-header.patch \
    0010-puredarwin-cg-rect-affine-transform.patch \
    0011-puredarwin-cgpath-control-bounds.patch \
    0012-puredarwin-coregraphics-umbrella-gradient.patch \
    0013-pearos-cgcolor-create-srgb.patch \
    0014-puredarwin-cgpath-rounded-rect.patch \
    0015-puredarwin-cgcolorspace-copy-name.patch \
    0016-puredarwin-coregraphics-gradients.patch \
    0017-puredarwin-cggradient-cfarray-header.patch \
    0027-puredarwin-cg-affine-transform-conversion.patch; do
    patch --silent --forward -p1 -d "$WORK/source" \
        < "$ROOT/patches/coregraphics/$patch_file"
done
patch --silent --forward -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0019-pearos-socket-event-tap-source.patch"
# Use PureDarwin's matching implementations after applying the downstream
# header/backend overlays. These sources extend the same ravynos CoreGraphics
# base with public color-space, font, geometry, PDF, and desktop helper APIs.
# The generated mirror is disposable; neither upstream checkout is modified.
for source in CGColorSpace.m CGFont.m CGAffineTransform.m CGPDFContext.m \
    CGExtras.m; do
    cp "$PD_SRC/$source" "$WORK/source/$source"
done
cp "$PD_SRC/CGFont.h" "$WORK/source/CGFont.h"
patch --silent --forward --fuzz=0 -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0023-puredarwin-cg-extras-declarations.patch"
patch --silent --forward --fuzz=0 -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0024-pearos-cgdata-provider-url-declaration.patch"

cp "$WORK/source"/*.h "$WORK/staged/CoreGraphics/"
ln -sfn "$PD_COREF/include" "$WORK/cf-headers/CoreFoundation"

FLAGS=(
    --target=x86_64-apple-macosx26.5 "-mmacosx-version-min=$VERSION"
    -isysroot "$SDK" -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0
    -O2 -fno-stack-protector -fobjc-arc-exceptions -fblocks
    -Wno-deprecated-objc-isa-usage -Wno-objc-root-class
    -I"$WORK/staged" -I"$WORK/private-headers" -I"$WORK/cf-headers" -I"$PD_COREF/include"
    -I"$PD_LIBSYSTEM/usr/include" -I"$PD_LIBOBJC/usr/include"
    -I"$PD_FOUNDATION/usr/include" -I"$PD_ONYX2D/usr/include"
    -I"$PD_CORETEXT/usr/include" -I"$PD_FREETYPE/include/freetype2"
    -I"$ROOT/src/display" -I"$ROOT/src/include"
    -I"$WS_SRC/include"
    -I"$WORK/source"
)

objects=()
for source in "$WORK/source"/*.m; do
    name=${source##*/}
    case "$name" in
        CGLPixelSurface.m|CGDirectDisplay.m|KTFont+PDF.m)
            # These require the ravynos OpenGL/Quartz display stack or PDF
            # font bridge, neither of which is part of the pearOS software GUI.
            continue
            ;;
    esac
    object=$WORK/${name%.m}.o
    echo "==> CoreGraphics $name"
    "$CC" "${FLAGS[@]}" -c "$source" -o "$object" >>"$LOG" 2>&1 || {
        echo "build-coregraphics.sh: failed compiling $name; see $LOG" >&2
        exit 1
    }
    objects+=("$object")
done

echo "==> WindowServer event record decoder"
"$CC" --target=x86_64-apple-macosx"$VERSION" "-mmacosx-version-min=$VERSION" \
    -isysroot "$SDK" -O2 -fno-stack-protector -I"$WS_SRC/include" \
    -c "$WS_SRC/src/evrec.c" -o "$WORK/ws-evrec.o" >>"$LOG" 2>&1 || {
        echo "build-coregraphics.sh: failed compiling the WindowServer event decoder; see $LOG" >&2
        exit 1
    }
objects+=("$WORK/ws-evrec.o")

for source in "$ROOT/src/display/pearos-cgdisplay.c" \
    "$ROOT/src/display/pearos-cgpath-compat.c" \
    "$ROOT/src/display/pearos-cgdata-provider.c"; do
    name=${source##*/}
    object=$WORK/${name%.c}.o
    echo "==> pearOS CoreGraphics compatibility $name"
    "$CC" "${FLAGS[@]}" -fblocks -c "$source" -o "$object" \
        >>"$LOG" 2>&1 || {
            echo "build-coregraphics.sh: failed compiling $name; see $LOG" >&2
            exit 1
        }
    objects+=("$object")
done

FRAMEWORK=$OUT/System/Library/Frameworks/CoreGraphics.framework
DYLIB=$OUT/usr/lib/libCoreGraphicsObjC.dylib
mkdir -p "$FRAMEWORK/Versions/A/Headers" "$FRAMEWORK/Versions/A/Resources"
"$CC" --target=x86_64-apple-macosx26.5 "-mmacosx-version-min=$VERSION" \
    -dynamiclib -fuse-ld="$LD" -nostdlib -isysroot "$SDK" \
    -L"$PD_LIBSYSTEM_LINK/usr/lib" -L"$PD_LIBSYSTEM/usr/lib" \
    -L"$PD_LIBOBJC/usr/lib" \
    -L"$PD_COREF/usr/lib" -L"$PD_FOUNDATION/usr/lib" \
    -L"$PD_ONYX2D/usr/lib" -L"$PD_FREETYPE/lib" \
    -L"$PD_LIBPNG/lib" -L"$PD_LIBJPEG/lib" -L"$PD_ZLIB/lib" \
    -Wl,-undefined,dynamic_lookup \
    -Wl,-platform_version,macos,"$VERSION","$VERSION" \
    -Wl,-install_name,/usr/lib/libCoreGraphicsObjC.dylib \
    "${objects[@]}" "$FRAMEBUFFER_CLIENT_LIB" \
    -lOnyx2D -lFoundation -lCoreFoundation -lobjc \
    -lfreetype -lpng -ljpeg -lz -lSystem \
    -o "$DYLIB" >>"$LOG" 2>&1 || {
        echo "build-coregraphics.sh: failed linking CoreGraphics; see $LOG" >&2
        exit 1
    }

for symbol in _CGDataProviderCreateWithURL _CGGetActiveDisplayList \
    _CGGetOnlineDisplayList _CGGetDisplaysWithPoint _CGGetDisplaysWithRect \
    _CGDisplayCopyDisplayMode _CGDisplayCopyAllDisplayModes \
    _CGDisplaySetDisplayMode _CGDisplayModeGetTypeID \
    _CGDisplayModeGetWidth _CGDisplayModeGetHeight \
    _CGDisplayModeGetRefreshRate _CGDisplayModeGetIOFlags \
    _CGDisplayModeGetIODisplayModeID _CGDisplayModeIsUsableForDesktopGUI \
    _CGBeginDisplayConfiguration _CGCancelDisplayConfiguration \
    _CGConfigureDisplayWithDisplayMode _CGCompleteDisplayConfiguration \
    _CGRestorePermanentDisplayConfiguration; do
    if ! llvm-nm -g --defined-only "$DYLIB" |
        awk -v symbol="$symbol" '$NF == symbol { found = 1 } END { exit !found }'; then
        echo "build-coregraphics.sh: CoreGraphics is missing $symbol" >&2
        exit 1
    fi
done

cp "$WORK/source"/*.h "$FRAMEWORK/Versions/A/Headers/"
cp "$WORK/source/Info.plist" "$FRAMEWORK/Versions/A/Resources/"
ln -sfn ../../../../../../usr/lib/libCoreGraphicsObjC.dylib \
    "$FRAMEWORK/Versions/A/CoreGraphics"
ln -sfn A "$FRAMEWORK/Versions/Current"
ln -sfn Versions/Current/CoreGraphics "$FRAMEWORK/CoreGraphics"
ln -sfn Versions/Current/Headers "$FRAMEWORK/Headers"
ln -sfn Versions/Current/Resources "$FRAMEWORK/Resources"
ln -sfn libCoreGraphicsObjC.dylib "$OUT/usr/lib/libCoreGraphics.dylib"
ln -sfn ../../System/Library/Frameworks/CoreGraphics.framework/Versions/A/Headers \
    "$OUT/usr/include/CoreGraphics"

file "$DYLIB"
echo "CoreGraphics source build complete: $OUT"
