#!/usr/bin/env bash
#
# Build the pinned Onyx2D software renderer from source for pearOS. This keeps
# the downstream backend selection patch out of the upstream checkout and lets
# the normal desktop framework build opt into the source-built dylib.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SRC=$ROOT/third_party/pearOS-CoreGraphics/upstream/ravynos-Onyx2D
PD_ONYX2D_SRC=$ROOT/third_party/PureDarwin/src/Frameworks/Onyx2D
OUT=${1:-$ROOT/build/darwin/onyx2d-source}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}

if [ -f "$PD_OUT/store-paths.env" ]; then
    # shellcheck disable=SC1090
    . "$PD_OUT/store-paths.env"
fi

for name in LIBSYSTEM LIBSYSTEM_LINK LIBOBJC COREF FOUNDATION FREETYPE FONTCONFIG LIBPNG LIBJPEG ZLIB; do
    eval "path=\${PD_$name:-}"
    if [ -z "$path" ] || [ ! -d "$path" ]; then
        echo "build-onyx2d.sh: missing PD_$name (fetch the complete PureDarwin graphics dependency set)" >&2
        exit 1
    fi
done

[ -f "$SRC/O2Context.m" ] && [ -f "$SRC/Info.plist" ] || {
    echo "build-onyx2d.sh: pinned Onyx2D sources are missing; initialize pearOS-CoreGraphics" >&2
    exit 1
}

# shellcheck disable=SC1091
. "$ROOT/scripts/xnu-env.sh" >/dev/null
. "$ROOT/scripts/lib/darwin-toolchain.sh"
CC=$(find_darwin_cc)
LD=$(find_darwin_ld64)
SDK=${PEAROS_DARWIN_SDK:?set PEAROS_DARWIN_SDK to the PureDarwin OSS SDK}

LOG=$OUT/build.log
mkdir -p "$OUT/System/Library/Frameworks" \
    "$OUT/usr/include" "$OUT/usr/lib"
WORK=$(mktemp -d "$OUT/.build.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/source" "$WORK/staged"
: > "$LOG"

# Never patch the submodule in place. A fresh mirror also makes patch
# application deterministic on repeated builds.
cp -R "$SRC/." "$WORK/source/"
# Apply the PureDarwin CGFloat adaptation before the pearOS software-renderer
# selector, whose context hunk shifts the later color routines in O2Context.m.
patch --silent --forward -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0018-onyx2d-color-and-clip.patch"
patch --silent --forward -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0002-pearos-static-bitmap-renderer.patch"
patch --silent --forward -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0007-onyx2d-pdfblock-description-pointer-format.patch"
patch --silent --forward -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0023-onyx2d-freetype-glyphs.patch"
# CoreGraphics now uses PureDarwin's current CGFont implementation. Its font
# bridge requires the matching current O2Font API, including the FreeType-backed
# table, variation, and glyph-bounds methods. Keep these upstream files in the
# generated build mirror instead of mixing the newer wrapper with the older
# ravynos O2Font surface.
for source in O2Font.h O2Font.m O2Font_freetype.h O2Font_freetype.m \
    O2Font_ttf.h O2Font_ttf.m; do
    if [ ! -f "$PD_ONYX2D_SRC/$source" ]; then
        echo "build-onyx2d.sh: missing PureDarwin font source $PD_ONYX2D_SRC/$source" >&2
        exit 1
    fi
    cp "$PD_ONYX2D_SRC/$source" "$WORK/source/$source"
done
patch --silent --forward --fuzz=0 -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0025-puredarwin-onyx2d-font-runtime-include.patch"
# This Onyx2D build uses the software backend, so remove the matching FreeType
# atlas cleanup calls along with the GLES-only include. FreeType face lifetime
# remains owned here; there is no GLES atlas to invalidate.
patch --silent --forward --fuzz=0 -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0026-puredarwin-font-software-atlas-cleanup.patch"
# PNG decoding returns straight alpha; the image is tagged premultiplied, so
# multiply the colour by alpha instead of only clamping it.
patch --silent --forward --fuzz=0 -p1 -d "$WORK/source" \
    < "$ROOT/patches/coregraphics/0028-onyx2d-png-premultiply.patch"

mkdir -p "$WORK/staged/Onyx2D" "$WORK/cf-headers"
cp "$WORK/source"/*.h "$WORK/staged/Onyx2D/"
printf '#define LIBTIFF_PRESENT 0\n' > "$WORK/staged/Onyx2D/O2Defines_libtiff.h"
printf '#define LIBTIFF_PRESENT 0\n' > "$WORK/source/O2Defines_libtiff.h"

ln -sfn "$PD_COREF/include" "$WORK/cf-headers/CoreFoundation"
SDK=$(cd "$SDK" && pwd)
TARGET=${PEAROS_DARWIN_TARGET:-x86_64-apple-macosx26.5}
VERSION=${PEAROS_DARWIN_MIN_VERSION:-26.5}
FLAGS=(
    --target="$TARGET" "-mmacosx-version-min=$VERSION" -isysroot "$SDK"
    -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=0 -O2 -fno-stack-protector
    -fobjc-arc-exceptions -fblocks
    -Wno-deprecated-objc-isa-usage -Wno-objc-root-class
    -include objc/runtime.h
    -I"$WORK/staged" -I"$PD_LIBSYSTEM/usr/include" -I"$PD_LIBOBJC/usr/include"
    -I"$WORK/cf-headers" -I"$PD_COREF/include"
    -I"$PD_FOUNDATION/usr/include" -I"$PD_FREETYPE/include/freetype2"
    -I"$PD_FONTCONFIG/include" -I"$PD_LIBPNG/include"
    -I"$PD_LIBJPEG/include" -I"$PD_ZLIB/include"
)

objects=()
for source in "$WORK/source"/*.m; do
    name=${source##*/}
    object=$WORK/${name%.m}.o
    echo "==> Onyx2D $name"
    "$CC" "${FLAGS[@]}" -c "$source" -o "$object" >>"$LOG" 2>&1 || {
        echo "build-onyx2d.sh: failed compiling $name; see $LOG" >&2
        exit 1
    }
    objects+=("$object")
done

FRAMEWORK=$OUT/System/Library/Frameworks/Onyx2D.framework
mkdir -p "$FRAMEWORK/Versions/A/Headers" "$FRAMEWORK/Versions/A/Resources"
"$CC" --target="$TARGET" "-mmacosx-version-min=$VERSION" -dynamiclib \
    -fuse-ld="$LD" -nostdlib -isysroot "$SDK" \
    -L"$PD_LIBSYSTEM_LINK/usr/lib" -L"$PD_LIBSYSTEM/usr/lib" \
    -L"$PD_LIBOBJC/usr/lib" \
    -L"$PD_COREF/usr/lib" -L"$PD_FOUNDATION/usr/lib" \
    -L"$PD_FREETYPE/lib" -L"$PD_FONTCONFIG/lib" \
    -L"$PD_LIBPNG/lib" -L"$PD_LIBJPEG/lib" -L"$PD_ZLIB/lib" \
    -Wl,-platform_version,macos,"$VERSION","$VERSION" \
    -Wl,-install_name,/System/Library/Frameworks/Onyx2D.framework/Versions/A/Onyx2D \
    "${objects[@]}" -lFoundation -lCoreFoundation -lobjc \
    -lfreetype -lfontconfig -lpng -ljpeg -lz -lSystem \
    -o "$FRAMEWORK/Versions/A/Onyx2D" >>"$LOG" 2>&1 || {
        echo "build-onyx2d.sh: failed linking Onyx2D; see $LOG" >&2
        exit 1
    }
cp "$WORK/source"/*.h "$FRAMEWORK/Versions/A/Headers/"
cp "$WORK/source/Info.plist" "$FRAMEWORK/Versions/A/Resources/"
ln -sfn A "$FRAMEWORK/Versions/Current"
ln -sfn Versions/Current/Onyx2D "$FRAMEWORK/Onyx2D"
ln -sfn Versions/Current/Headers "$FRAMEWORK/Headers"
ln -sfn Versions/Current/Resources "$FRAMEWORK/Resources"
ln -sfn ../../System/Library/Frameworks/Onyx2D.framework/Versions/A/Onyx2D \
    "$OUT/usr/lib/libOnyx2D.dylib"
ln -sfn ../../System/Library/Frameworks/Onyx2D.framework/Versions/A/Headers \
    "$OUT/usr/include/Onyx2D"

file "$FRAMEWORK/Versions/A/Onyx2D"
echo "Onyx2D source build complete: $OUT"
