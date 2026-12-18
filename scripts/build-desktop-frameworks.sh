#!/usr/bin/env bash
#
# Cross-build the pearOS CoreGraphics-facing desktop frameworks for x86_64.
# PureDarwin supplies the compatible CoreGraphics/CoreText/Onyx2D/Foundation
# binaries; the BSD QuartzCore and AppKit implementations are compiled here.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/darwin}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
APPKIT_SRC=$ROOT/third_party/pearOS-AppKit/decompiled/src
QUARTZCORE_SRC=$ROOT/third_party/pearOS-QuartzCore
COREUI_SRC=$ROOT/third_party/pearOS-CoreUI
WS_SRC=$ROOT/third_party/pearOS-WindowServer
APPKIT_HEADERS=$OUT/.obj/desktop-frameworks/include/AppKit
OBJ=$OUT/.obj/desktop-frameworks

if [ -z "${PEAROS_DARWIN_SDK:-}" ]; then
    echo "build-desktop-frameworks.sh: set PEAROS_DARWIN_SDK to the PureDarwin OSS SDK" >&2
    exit 1
fi
SDK=$(cd "$PEAROS_DARWIN_SDK" && pwd)

if [ -f "$PD_OUT/store-paths.env" ]; then
    # shellcheck disable=SC1090
    . "$PD_OUT/store-paths.env"
fi
if [ -n "${PEAROS_USERLAND_TARBALL:-}" ]; then
    UNPACK=${PEAROS_PD_UNPACK:-$PD_OUT/unpacked}
    [ -d "$UNPACK" ] || {
        mkdir -p "$UNPACK"
        tar -xzf "$PEAROS_USERLAND_TARBALL" -C "$UNPACK"
    }
    PD_FOUNDATION=${PD_FOUNDATION:-$UNPACK}
    PD_COREGRAPHICS=${PD_COREGRAPHICS:-$UNPACK}
    PD_CORETEXT=${PD_CORETEXT:-$UNPACK}
    PD_ONYX2D=${PD_ONYX2D:-$UNPACK}
    PD_COREF=${PD_COREF:-$UNPACK}
    PD_LIBSYSTEM=${PD_LIBSYSTEM:-$UNPACK}
    PD_LIBOBJC=${PD_LIBOBJC:-$UNPACK}
fi

for name in FOUNDATION COREGRAPHICS CORETEXT ONYX2D COREF LIBSYSTEM LIBOBJC; do
    eval "path=\${PD_$name:-}"
    if [ -z "$path" ] || [ ! -d "$path" ]; then
        echo "build-desktop-frameworks.sh: missing PD_$name (run fetch-puredarwin-userland.sh)" >&2
        exit 1
    fi
done
CORETEXT=$PD_CORETEXT

# shellcheck disable=SC1091
. "$ROOT/scripts/xnu-env.sh" >/dev/null
. "$ROOT/scripts/lib/darwin-toolchain.sh"
CC=$(find_darwin_cc)
LD=$(find_darwin_ld64)

if [ "${PEAROS_BUILD_ONYX2D_FROM_SOURCE:-0}" = 1 ] ||
    { [ "${PEAROS_BUILD_COREGRAPHICS_FROM_SOURCE:-0}" = 1 ] &&
      [ -z "${PEAROS_ONYX2D_ROOT:-}" ]; }; then
    # Build the patched renderer into a separate prefix. Keep the cached
    # PureDarwin output untouched so the default build remains reproducible.
    # A source-built CoreGraphics must use this matching Onyx2D backend.
    ONYX2D_SOURCE_ROOT=$OUT/onyx2d-source
    PEAROS_PD_OUT=$PD_OUT PEAROS_DARWIN_SDK=$SDK \
        "$ROOT/scripts/build-onyx2d.sh" "$ONYX2D_SOURCE_ROOT"
    PD_ONYX2D=$ONYX2D_SOURCE_ROOT
elif [ -n "${PEAROS_ONYX2D_ROOT:-}" ]; then
    PD_ONYX2D=$PEAROS_ONYX2D_ROOT
fi

if [ "${PEAROS_BUILD_COREGRAPHICS_FROM_SOURCE:-0}" = 1 ]; then
    COREGRAPHICS_SOURCE_ROOT=$OUT/coregraphics-source
    PEAROS_PD_OUT=$PD_OUT PEAROS_DARWIN_SDK=$SDK PD_ONYX2D=$PD_ONYX2D \
        "$ROOT/scripts/build-coregraphics.sh" "$COREGRAPHICS_SOURCE_ROOT"
    PD_COREGRAPHICS=$COREGRAPHICS_SOURCE_ROOT
elif [ -n "${PEAROS_COREGRAPHICS_ROOT:-}" ]; then
    PD_COREGRAPHICS=$PEAROS_COREGRAPHICS_ROOT
fi

for required in "$APPKIT_SRC/NSApplication.m" "$QUARTZCORE_SRC/src/CALayer.m" \
    "$COREUI_SRC/car.c" "$WS_SRC/src/client.c"; do
    [ -f "$required" ] || {
        echo "build-desktop-frameworks.sh: missing source $required" >&2
        exit 1
    }
done

FRAMEWORKS=$OUT/System/Library/Frameworks
QC_FRAMEWORK=$FRAMEWORKS/QuartzCore.framework
APPKIT_FRAMEWORK=$FRAMEWORKS/AppKit.framework
mkdir -p "$OBJ/quartzcore" "$OBJ/appkit" "$OBJ/coreui" "$APPKIT_HEADERS" \
    "$QC_FRAMEWORK/Versions/A/Headers" "$QC_FRAMEWORK/Versions/A/Resources" \
    "$APPKIT_FRAMEWORK/Versions/A/Headers" "$APPKIT_FRAMEWORK/Versions/A/Resources"
QC_PATCHED=$OBJ/quartzcore-source
APPKIT_PATCHED=$OBJ/appkit-source
mkdir -p "$QC_PATCHED/src" "$APPKIT_PATCHED/decompiled/src"
# Compile against a complete generated source mirror so quoted private-header
# includes resolve to the patched compatibility headers, not the pristine tree.
cp -R "$QUARTZCORE_SRC/src/." "$QC_PATCHED/src/"
cp -R "$APPKIT_SRC/." "$APPKIT_PATCHED/decompiled/src/"
patch --silent --forward -p1 -d "$QC_PATCHED" \
    < "$ROOT/patches/quartzcore/0001-puredarwin-framework-compat.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0002-puredarwin-coretext-objc.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0003-nsciimagerep-open-sdk.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0004-puredarwin-transform-path.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0005-open-backend-event-loop-and-bundle-info.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0006-mrc-compatible-nsapp-declaration.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0007-nsmenu-autoenable-items.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0008-nsmenuitem-presentation-properties.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0009-nsmenu-delegate-and-remove-all-items.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0010-nswindow-screen-initializer.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0011-nsview-autoresizing-mask.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0012-nsscrollview-draws-background.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0013-nsview-accessibility-label.patch"
patch --silent --forward -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0014-nsview-drag-type-registration.patch"
# Do not let git skip paths inside the parent repository's ignored build tree.
GIT_CEILING_DIRECTORIES="$OBJ" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0015-open-backend-window-presentation-diagnostics.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0016-nested-view-coordinates.patch"
GIT_CEILING_DIRECTORIES="$OBJ" git -C "$APPKIT_PATCHED" apply \
    "$ROOT/patches/appkit/0017-open-backend-render-timing.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0018-coalesce-display.patch"
patch --silent --forward --fuzz=0 -p1 -d "$APPKIT_PATCHED" \
    < "$ROOT/patches/appkit/0019-window-controls.patch"

# Framework headers use <AppKit/...> includes; stage the pinned BSD headers
# without modifying the upstream submodule checkout.
for header in "$APPKIT_SRC"/*.h; do
    [ -f "$header" ] || continue
    if [ "${header##*/}" = NSApplication.h ]; then
        header=$APPKIT_PATCHED/decompiled/src/NSApplication.h
        ln -sfn "$header" "$APPKIT_HEADERS/NSApplication.h"
    elif [ "${header##*/}" = NSMenu.h ]; then
        header=$APPKIT_PATCHED/decompiled/src/NSMenu.h
        ln -sfn "$header" "$APPKIT_HEADERS/NSMenu.h"
    elif [ "${header##*/}" = NSMenuItem.h ]; then
        header=$APPKIT_PATCHED/decompiled/src/NSMenuItem.h
        ln -sfn "$header" "$APPKIT_HEADERS/NSMenuItem.h"
    elif [ "${header##*/}" = NSWindow.h ]; then
        header=$APPKIT_PATCHED/decompiled/src/NSWindow.h
        ln -sfn "$header" "$APPKIT_HEADERS/NSWindow.h"
    elif [ "${header##*/}" = NSView.h ]; then
        header=$APPKIT_PATCHED/decompiled/src/NSView.h
        ln -sfn "$header" "$APPKIT_HEADERS/NSView.h"
    else
        ln -sfn "$header" "$APPKIT_HEADERS/${header##*/}"
    fi
    cp -f "$header" "$APPKIT_FRAMEWORK/Versions/A/Headers/"
done
cp "$ROOT/src/display/include/AppKit/AppKit.h" "$APPKIT_FRAMEWORK/Versions/A/Headers/"
cp "$ROOT/src/display/include/AppKit/NSCompatibility.h" \
    "$ROOT/src/display/include/AppKit/NSGeometry.h" \
    "$APPKIT_FRAMEWORK/Versions/A/Headers/"

BASE_FLAGS=(
    --target=x86_64-apple-macosx26.5 -mmacosx-version-min=26.5
    -isysroot "$SDK" -O2 -fobjc-arc -fblocks -fobjc-exceptions
    -Wno-availability -Wno-nullability-completeness
    -Wno-everything
    -DPEAROS_CORETEXT_OBJC_TYPES=1 -DPEAROS_COREGRAPHICS_OBJC_TYPES=1
    -include "$ROOT/src/display/compat/puredarwin_availability.h"
    -I"$APPKIT_PATCHED/decompiled/src" -I"$APPKIT_SRC"
    -I"$OUT/.obj/desktop-frameworks/include"
    -I"$ROOT/src/display/include" -I"$ROOT/src/display"
    -I"$ROOT/third_party/pearOS-QuartzCore/include"
    -I"$QUARTZCORE_SRC/src" -I"$WS_SRC/include" -I"$WS_SRC/src"
    -I"$ROOT/third_party/pearOS-SkyLight/include"
    -I"$COREUI_SRC" -I"$COREUI_SRC/lzfse"
    -I"$PD_FOUNDATION/usr/include" -I"$PD_COREGRAPHICS/usr/include"
    -I"$CORETEXT/usr/include" -I"$PD_ONYX2D/usr/include"
    -F"$PD_FOUNDATION/System/Library/Frameworks"
    -F"$PD_COREGRAPHICS/System/Library/Frameworks"
    -F"$CORETEXT/System/Library/Frameworks"
    -F"$PD_ONYX2D/System/Library/Frameworks"
)
LINK_FLAGS=(
    -arch x86_64 -dylib -platform_version macos 26.5 26.5
    -undefined dynamic_lookup -syslibroot "$SDK"
    -L"$PD_COREGRAPHICS/usr/lib" -L"$CORETEXT/usr/lib"
    -L"$PD_ONYX2D/usr/lib" -L"$PD_FOUNDATION/usr/lib"
    -L"$PD_COREF/usr/lib" -L"$PD_LIBSYSTEM/usr/lib/system"
    -L"$SDK/usr/lib"
    -lCoreGraphics -lCoreText -lOnyx2D -lFoundation -lCoreFoundation
    "$PD_LIBOBJC/usr/lib/libobjc.A.dylib"
    "$PD_LIBSYSTEM/usr/lib/libSystem.B.dylib"
)

LOG=$OBJ/build.log
: > "$LOG"

compile_quartzcore() {
    local source base object
    local -a objects=()
    for source in "$QUARTZCORE_SRC"/src/*.m "$QUARTZCORE_SRC"/src/*.c; do
        [ -f "$source" ] || continue
        base=${source##*/}
        source=$QC_PATCHED/src/$base
        object=$OBJ/quartzcore/${base%.*}.o
        echo "==> QuartzCore $base"
        "$CC" "${BASE_FLAGS[@]}" -I"$QUARTZCORE_SRC/include" \
            -c "$source" -o "$object" >>"$LOG" 2>&1
        objects+=("$object")
    done
    "$LD" "${LINK_FLAGS[@]}" \
        -install_name /System/Library/Frameworks/QuartzCore.framework/Versions/A/QuartzCore \
        "${objects[@]}" -o "$QC_FRAMEWORK/Versions/A/QuartzCore" >>"$LOG" 2>&1
    if llvm-nm -u "$QC_FRAMEWORK/Versions/A/QuartzCore" |
        grep -Eq '^_CG(Color|Image|Path)GetTypeID$'; then
        echo "build-desktop-frameworks.sh: QuartzCore retained CoreFoundation type-ID imports for Objective-C graphics objects" >&2
        exit 1
    fi
    cp -R "$QUARTZCORE_SRC/include/." "$QC_FRAMEWORK/Versions/A/Headers/"
    ln -sfn A "$QC_FRAMEWORK/Versions/Current"
    ln -sfn Versions/Current/QuartzCore "$QC_FRAMEWORK/QuartzCore"
    ln -sfn Versions/Current/Headers "$QC_FRAMEWORK/Headers"
    ln -sfn Versions/Current/Resources "$QC_FRAMEWORK/Resources"
}

compile_coreui() {
    local source base object
    local -a objects=()
    for source in "$COREUI_SRC"/car.c "$COREUI_SRC"/bvg.c \
        "$COREUI_SRC"/bitmap.c "$COREUI_SRC"/lzfse/*.c; do
        [ -f "$source" ] || continue
        base=${source##*/}
        object=$OBJ/coreui/${base%.*}.o
        "$CC" --target=x86_64-apple-macosx26.5 -mmacosx-version-min=26.5 \
            -isysroot "$SDK" -O2 -fno-stack-protector -I"$COREUI_SRC" \
            -I"$COREUI_SRC/lzfse" -c "$source" -o "$object" >>"$LOG" 2>&1
        objects+=("$object")
    done
    COREUI_OBJECTS=("${objects[@]}")
}

compile_appkit() {
    local name source object
    local -a objects=()
    local -a sources=("$APPKIT_PATCHED/decompiled/src"/*.m)
    for source in "${sources[@]}"; do
        [ -f "$source" ] || continue
        name=${source##*/}
        name=${name%.m}
        if [ "$name" = NSSliderAccessoryBehavior ]; then
            # NSSliderAccessory.m contains the current combined implementation
            # of NSSliderAccessory and NSSliderAccessoryBehavior; the older
            # standalone file defines the same Objective-C class a second time.
            echo "==> AppKit skipping duplicate NSSliderAccessoryBehavior.m"
            continue
        fi
        if [ "$name" = NSFont ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSFont.m
        elif [ "$name" = NSCIImageRep ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSCIImageRep.m
        elif [ "$name" = NSBezierPath ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSBezierPath.m
        elif [ "$name" = OpenBackend ]; then
            source=$APPKIT_PATCHED/decompiled/src/OpenBackend.m
        elif [ "$name" = NSMenu ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSMenu.m
        elif [ "$name" = NSMenuItem ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSMenuItem.m
        elif [ "$name" = NSWindow ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSWindow.m
        elif [ "$name" = NSView ]; then
            source=$APPKIT_PATCHED/decompiled/src/NSView.m
        elif [ "$name" = OpenDocument ]; then
            source=$OBJ/appkit/OpenDocument.m
            cp "$APPKIT_PATCHED/decompiled/src/OpenDocument.m" "$source"
            patch --silent --forward -p0 -d "$OBJ/appkit" \
                < "$ROOT/patches/appkit/0001-use-foundation-filewrapper-write-api.patch"
        fi
        object=$OBJ/appkit/$name.o
        echo "==> AppKit $name.m"
        "$CC" "${BASE_FLAGS[@]}" -I"$QUARTZCORE_SRC/include" \
            -include "$ROOT/src/display/compat/puredarwin_appkit_types.h" \
            -c "$source" -o "$object" >>"$LOG" 2>&1
        objects+=("$object")
    done
    # The BSD client is the transport adapter used by the AppKit open backend.
    local ws_source base
    for base in client ipc buffer evrec region compositor_sw; do
        ws_source=$WS_SRC/src/$base.c
        echo "==> AppKit WindowServer client $base.c"
        "$CC" --target=x86_64-apple-macosx26.5 -mmacosx-version-min=26.5 \
            -isysroot "$SDK" -O2 -fno-stack-protector \
            -D_DEFAULT_SOURCE -D_BSD_SOURCE \
            -I"$WS_SRC/include" -I"$WS_SRC/src" \
            -I"$ROOT/third_party/pearOS-SkyLight/include" \
            -c "$ws_source" -o "$OBJ/appkit/ws-$base.o" >>"$LOG" 2>&1
        objects+=("$OBJ/appkit/ws-$base.o")
    done
    "$CC" "${BASE_FLAGS[@]}" -c "$ROOT/src/display/appkit_compat.m" \
        -o "$OBJ/appkit/appkit-compat.o" >>"$LOG" 2>&1
    "$CC" "${BASE_FLAGS[@]}" -I"$APPKIT_PATCHED/decompiled/src" \
        -c "$ROOT/src/display/appkit_event_monitors.m" \
        -o "$OBJ/appkit/appkit-event-monitors.o" >>"$LOG" 2>&1
    "$CC" "${BASE_FLAGS[@]}" -I"$APPKIT_PATCHED/decompiled/src" \
        -I"$QUARTZCORE_SRC/include" \
        -include "$ROOT/src/display/compat/puredarwin_appkit_types.h" \
        -c "$ROOT/src/display/appkit_terminal_compat.m" \
        -o "$OBJ/appkit/appkit-terminal-compat.o" >>"$LOG" 2>&1
    objects+=("$OBJ/appkit/appkit-compat.o" \
        "$OBJ/appkit/appkit-event-monitors.o" \
        "$OBJ/appkit/appkit-terminal-compat.o" "${COREUI_OBJECTS[@]}")
    "$LD" "${LINK_FLAGS[@]}" \
        -install_name /System/Library/Frameworks/AppKit.framework/Versions/A/AppKit \
        "${objects[@]}" -o "$APPKIT_FRAMEWORK/Versions/A/AppKit" >>"$LOG" 2>&1
    if llvm-nm -u "$APPKIT_FRAMEWORK/Versions/A/AppKit" |
        grep -Eq '^__(NSAddKeyValueDependency|NSViewValidateRect)$'; then
        echo "build-desktop-frameworks.sh: AppKit has unresolved local compatibility helpers" >&2
        exit 1
    fi
    if llvm-nm -u "$APPKIT_FRAMEWORK/Versions/A/AppKit" |
        grep -Eq '^_OBJC_(CLASS|METACLASS)_\$_NSActionCell$'; then
        echo "build-desktop-frameworks.sh: NSActionCell superclass was not linked into AppKit" >&2
        exit 1
    fi
    if llvm-nm -u "$APPKIT_FRAMEWORK/Versions/A/AppKit" | grep -q '^_ws_'; then
        echo "build-desktop-frameworks.sh: WindowServer client transport has unresolved ws_* imports" >&2
        llvm-nm -u "$APPKIT_FRAMEWORK/Versions/A/AppKit" | grep '^_ws_' >&2
        exit 1
    fi
    for symbol in _NSFrameRectWithWidth _NSStrikethroughStyleAttributeName; do
        if ! llvm-nm -g --defined-only "$APPKIT_FRAMEWORK/Versions/A/AppKit" |
            awk -v symbol="$symbol" '$NF == symbol { found = 1 } END { exit !found }'; then
            echo "build-desktop-frameworks.sh: AppKit is missing $symbol" >&2
            exit 1
        fi
    done
    ln -sfn A "$APPKIT_FRAMEWORK/Versions/Current"
    ln -sfn Versions/Current/AppKit "$APPKIT_FRAMEWORK/AppKit"
    ln -sfn Versions/Current/Headers "$APPKIT_FRAMEWORK/Headers"
    ln -sfn Versions/Current/Resources "$APPKIT_FRAMEWORK/Resources"
}

compile_smoke() {
	local object=$OBJ/appkit/appkit-smoke.o
	local output=$OUT/appkit-smoke
    echo "==> AppKit GUI smoke application"
    "$CC" "${BASE_FLAGS[@]}" -I"$QUARTZCORE_SRC/include" \
        -c "$ROOT/src/display/appkit_smoke.m" -o "$object" >>"$LOG" 2>&1
    "$LD" -arch x86_64 -platform_version macos 26.5 26.5 \
        -syslibroot "$SDK" -F"$FRAMEWORKS" \
        -F"$PD_FOUNDATION/System/Library/Frameworks" \
        -F"$PD_COREGRAPHICS/System/Library/Frameworks" \
        -F"$CORETEXT/System/Library/Frameworks" \
        -L"$PD_FOUNDATION/usr/lib" -L"$PD_COREGRAPHICS/usr/lib" \
        -L"$CORETEXT/usr/lib" -L"$PD_ONYX2D/usr/lib" -L"$PD_COREF/usr/lib" \
        -L"$PD_LIBOBJC/usr/lib" -L"$PD_LIBSYSTEM/usr/lib" \
        -L"$PD_LIBSYSTEM/usr/lib/system" -L"$SDK/usr/lib" \
        "$object" -framework AppKit \
        -framework QuartzCore -framework CoreGraphics -framework Foundation \
        -lCoreFoundation "$PD_LIBOBJC/usr/lib/libobjc.A.dylib" \
        "$PD_LIBSYSTEM/usr/lib/libSystem.B.dylib" \
        -o "$output" >>"$LOG" 2>&1
	file "$output"
}

compile_quartzcore
compile_coreui
compile_appkit
compile_smoke
file "$QC_FRAMEWORK/Versions/A/QuartzCore" "$APPKIT_FRAMEWORK/Versions/A/AppKit"
