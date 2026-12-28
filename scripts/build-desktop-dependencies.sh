#!/usr/bin/env bash
#
# Build the open PureDarwin frameworks needed by the pearOS desktop clients.
# These are small source packages; the proprietary Apple SDK is not used.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/darwin}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
PD_SRC=$ROOT/third_party/PureDarwin/src
SDK=${PEAROS_DARWIN_SDK:?set PEAROS_DARWIN_SDK to the PureDarwin OSS SDK}
SDK=$(cd "$SDK" && pwd)

if [ -f "$PD_OUT/store-paths.env" ]; then
    # shellcheck disable=SC1090
    . "$PD_OUT/store-paths.env"
fi

for name in LIBSYSTEM LIBOBJC COREF FOUNDATION COREGRAPHICS; do
    eval "path=\${PD_$name:-}"
    if [ -z "$path" ] || [ ! -d "$path" ]; then
        echo "build-desktop-dependencies.sh: missing PD_$name (fetch the PureDarwin userland first)" >&2
        exit 1
    fi
done

if [ -n "${PEAROS_COREGRAPHICS_ROOT:-}" ]; then
    PD_COREGRAPHICS=$PEAROS_COREGRAPHICS_ROOT
elif [ -f "$OUT/coregraphics-source/usr/lib/libCoreGraphicsObjC.dylib" ]; then
    PD_COREGRAPHICS=$OUT/coregraphics-source
fi

. "$ROOT/scripts/xnu-env.sh" >/dev/null
. "$ROOT/scripts/lib/darwin-toolchain.sh"
CC=$(find_darwin_cc)
LD=$(find_darwin_ld64)
RES=$("$CC" -print-resource-dir)/include
FRAMEWORKS=$OUT/System/Library/Frameworks
OBJ=$OUT/.obj/desktop-dependencies
LOG=$OBJ/build.log

mkdir -p "$FRAMEWORKS" "$OBJ/coreservices" "$OBJ/imageio" "$OBJ/uniformtypeidentifiers"
: > "$LOG"

BASE_FLAGS=(
    --target=x86_64-apple-macosx26.5 -mmacosx-version-min=26.5
    -isysroot "$SDK" -O2 -Wno-everything -isystem "$RES"
    -isystem "$PD_LIBSYSTEM/usr/include"
    -isystem "$PD_COREF/usr/include"
    -isystem "$PD_FOUNDATION/usr/include"
    -isystem "$PD_COREGRAPHICS/usr/include"
    -I"$PD_SRC/Frameworks" -I"$PD_SRC/Frameworks/CoreFoundation"
    -I"$PD_SRC/Frameworks/Foundation" -I"$PD_SRC/Frameworks/CoreGraphics"
    -I"$PD_SRC/Frameworks/CFNetwork"
)

LIBRARY_PATHS=(
    -L"$PD_LIBSYSTEM/usr/lib"
    -L"$PD_LIBSYSTEM/usr/lib/system"
    -L"$PD_LIBOBJC/usr/lib"
    -L"$PD_COREF/usr/lib"
    -L"$PD_FOUNDATION/usr/lib"
    -L"$PD_COREGRAPHICS/usr/lib"
    -L"$SDK/usr/lib"
)

install_framework() {
    local name=$1 binary=$2 version=$3 framework=$FRAMEWORKS/$1.framework
    local headers=${4:-}
    mkdir -p "$framework/Versions/A/Resources" "$framework/Versions/A/Headers"
    cp "$binary" "$framework/Versions/A/$name"
    if [ -n "$headers" ]; then
        cp "$headers"/*.h "$framework/Versions/A/Headers/"
    fi
    ln -sfn A "$framework/Versions/Current"
    ln -sfn Versions/Current/"$name" "$framework/$name"
    ln -sfn Versions/Current/Headers "$framework/Headers"
    ln -sfn Versions/Current/Resources "$framework/Resources"
}

build_coreservices() {
    local source=$PD_SRC/Libraries/CoreServices
    local overlay=$OBJ/coreservices
    local -a objects=()
    local name
    local -a sources=(
        MultiprocessingCompat LaunchServices FSEvents FileManager UTType
        SharedFileList UnicodeUtilities AEDescriptors CarbonCoreExtras
        TextEncodings LaunchServicesPrivate
    )

    # Build the registry from a private copy so the PureDarwin checkout stays clean.
    cp "$source/LaunchServices.c" "$overlay/LaunchServices.c"
    git -C "$overlay" init -q
    git -C "$overlay" add LaunchServices.c
    git -C "$overlay" apply --3way "$ROOT/patches/puredarwin/0007-register-nested-applications.patch"
    git -C "$overlay" apply --3way "$ROOT/patches/puredarwin/0008-launchservices-compat-version.patch"
    git -C "$overlay" apply --3way "$ROOT/patches/puredarwin/0009-enumerate-document-handlers.patch"
    git -C "$overlay" apply --3way "$ROOT/patches/puredarwin/0010-rank-document-handlers.patch"
    git -C "$overlay" apply --3way "$ROOT/patches/puredarwin/0011-launchservices-open-diagnostics.patch"
    for name in "${sources[@]}"; do
        local input=$source/$name.c
        if [ "$name" = LaunchServices ]; then
            input=$overlay/LaunchServices.c
        fi
        echo "==> CoreServices $name.c"
        "$CC" "${BASE_FLAGS[@]}" -D_DARWIN_C_SOURCE \
            -I"$source/include" -I"$source/include/CoreServices" \
            -c "$input" -o "$OBJ/coreservices/$name.o" >>"$LOG" 2>&1 || {
                echo "build-desktop-dependencies.sh: CoreServices failed compiling $name.c; see $LOG" >&2
                return 1
            }
        objects+=("$OBJ/coreservices/$name.o")
    done

    # pearOS LaunchServices session client: talks XPC to launchservicesd so
    # Dock's dlsym(_LSCopyRunningApplicationArray) and AppKit check-in work.
    for extra in "$ROOT/src/display/pear_launchservices_client.c" \
        "$ROOT/src/display/pear_launchservices_client.m"; do
        [ -f "$extra" ] || continue
        echo "==> CoreServices $(basename "$extra")"
        if [ "${extra##*.}" = m ]; then
            "$CC" "${BASE_FLAGS[@]}" -fblocks -fobjc-arc -D_DARWIN_C_SOURCE \
                -isystem "$PD_LIBSYSTEM/usr/include" -I"$source/include" \
                -c "$extra" -o "$OBJ/coreservices/pear_launchservices_client.o" >>"$LOG" 2>&1 || {
                    echo "build-desktop-dependencies.sh: CoreServices failed compiling $extra; see $LOG" >&2
                    return 1
                }
        else
            "$CC" "${BASE_FLAGS[@]}" -D_DARWIN_C_SOURCE \
                -isystem "$PD_LIBSYSTEM/usr/include" -I"$source/include" \
                -c "$extra" -o "$OBJ/coreservices/pear_launchservices_client.o" >>"$LOG" 2>&1 || {
                    echo "build-desktop-dependencies.sh: CoreServices failed compiling $extra; see $LOG" >&2
                    return 1
                }
        fi
        objects+=("$OBJ/coreservices/pear_launchservices_client.o")
    done

    for name in CFProxySupport CFHTTPMessage CFHost; do
        echo "==> CoreServices CFNetwork $name.c"
        "$CC" "${BASE_FLAGS[@]}" -D_DARWIN_C_SOURCE \
            -I"$PD_SRC/Frameworks/CFNetwork" \
            -c "$PD_SRC/Frameworks/CFNetwork/$name.c" \
            -o "$OBJ/coreservices/$name.o" >>"$LOG" 2>&1 || {
                echo "build-desktop-dependencies.sh: CoreServices failed compiling CFNetwork/$name.c; see $LOG" >&2
                return 1
            }
        objects+=("$OBJ/coreservices/$name.o")
    done

    echo "==> linking CoreServices.framework"
    "$LD" -arch x86_64 -dylib -platform_version macos 26.5 26.5 \
        -syslibroot "$SDK" \
        -install_name /System/Library/Frameworks/CoreServices.framework/Versions/A/CoreServices \
        -undefined dynamic_lookup \
        -reexported_symbols_list "$source/CoreServices.reexports" \
        "${LIBRARY_PATHS[@]}" "${objects[@]}" \
        -lFoundation -lCoreFoundation -lSystem \
        -o "$OBJ/coreservices/CoreServices" >>"$LOG" 2>&1 || {
            echo "build-desktop-dependencies.sh: CoreServices link failed; see $LOG" >&2
            return 1
        }
    install_framework CoreServices "$OBJ/coreservices/CoreServices" 26.5 \
        "$source/include/CoreServices"
}

build_imageio() {
    local source=$PD_SRC/Frameworks/ImageIO
    local name work
    local -a objects=()

    # The thumbnail path is an area (box) filter so 1024 px artwork downscales
    # to a 47 px Dock tile without the aliasing of Onyx2D's bilinear sampler.
    work=$(mktemp -d "${TMPDIR:-/tmp}/pearos-imageio.XXXXXX")
    cp -R "$source/." "$work/"
    patch --silent --forward --fuzz=0 -p3 -d "$work" \
        < "$ROOT/patches/puredarwin/0006-imageio-area-thumbnail-downscale.patch" || {
            echo "build-desktop-dependencies.sh: ImageIO thumbnail patch failed to apply" >&2
            rm -rf "$work"
            return 1
        }

    for name in ImageIOKeys ImageIOMetadata ImageIOSource; do
        echo "==> ImageIO $name.c"
        "$CC" "${BASE_FLAGS[@]}" -I"$work" \
            -c "$work/$name.c" -o "$OBJ/imageio/$name.o" >>"$LOG" 2>&1 || {
                echo "build-desktop-dependencies.sh: ImageIO failed compiling $name.c; see $LOG" >&2
                rm -rf "$work"
                return 1
            }
        objects+=("$OBJ/imageio/$name.o")
    done

    echo "==> linking ImageIO.framework"
    "$LD" -arch x86_64 -dylib -platform_version macos 26.5 26.5 \
        -syslibroot "$SDK" \
        -install_name /System/Library/Frameworks/ImageIO.framework/Versions/A/ImageIO \
        -undefined dynamic_lookup \
        "${LIBRARY_PATHS[@]}" "${objects[@]}" \
        -lCoreGraphics -lCoreFoundation -lSystem \
        -o "$OBJ/imageio/ImageIO" >>"$LOG" 2>&1 || {
            echo "build-desktop-dependencies.sh: ImageIO link failed; see $LOG" >&2
            rm -rf "$work"
            return 1
        }
    # Link CoreGraphics as one ordinary dependency. ld64.lld emitted both a
    # load and re-export command when ImageIO used -reexport_library, and dyld
    # rejects a dylib whose load list repeats the same install name.
    if [ "$(llvm-objdump --macho --dylibs-used "$OBJ/imageio/ImageIO" |
            grep -Fc '/usr/lib/libCoreGraphicsObjC.dylib')" -ne 1 ]; then
        echo "build-desktop-dependencies.sh: ImageIO must load CoreGraphics exactly once" >&2
        rm -rf "$work"
        return 1
    fi
    install_framework ImageIO "$OBJ/imageio/ImageIO" 26.5 "$source"
    rm -rf "$work"
}

build_uniform_type_identifiers() {
    local source=$PD_SRC/Frameworks/UniformTypeIdentifiers

    echo "==> UniformTypeIdentifiers UTType.m"
    "$CC" "${BASE_FLAGS[@]}" -fblocks -fobjc-runtime=macosx-14.0 \
        -fno-objc-arc -x objective-c -c "$source/UTType.m" \
        -o "$OBJ/uniformtypeidentifiers/UTType.o" >>"$LOG" 2>&1 || {
            echo "build-desktop-dependencies.sh: UniformTypeIdentifiers compile failed; see $LOG" >&2
            return 1
        }

    echo "==> linking UniformTypeIdentifiers.framework"
    "$LD" -arch x86_64 -dylib -platform_version macos 26.5 26.5 \
        -syslibroot "$SDK" \
        -install_name /System/Library/Frameworks/UniformTypeIdentifiers.framework/Versions/A/UniformTypeIdentifiers \
        -undefined dynamic_lookup "${LIBRARY_PATHS[@]}" \
        "$OBJ/uniformtypeidentifiers/UTType.o" \
        -lFoundation -lCoreFoundation -lobjc -lSystem \
        -o "$OBJ/uniformtypeidentifiers/UniformTypeIdentifiers" >>"$LOG" 2>&1 || {
            echo "build-desktop-dependencies.sh: UniformTypeIdentifiers link failed; see $LOG" >&2
            return 1
        }
    install_framework UniformTypeIdentifiers \
        "$OBJ/uniformtypeidentifiers/UniformTypeIdentifiers" 26.5 "$source"
}

build_coreservices
build_imageio
build_uniform_type_identifiers
file "$FRAMEWORKS/CoreServices.framework/Versions/A/CoreServices" \
    "$FRAMEWORKS/ImageIO.framework/Versions/A/ImageIO" \
    "$FRAMEWORKS/UniformTypeIdentifiers.framework/Versions/A/UniformTypeIdentifiers"
