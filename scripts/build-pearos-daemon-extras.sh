#!/usr/bin/env bash
#
# Build pearOS-bsd/d targets that sit outside its aggregate recipe, after the
# PureDarwin and source-built framework dependencies have been staged.
#
# Usage:
#   scripts/build-pearos-daemon-extras.sh
#
# Environment:
#   PEAR_D_SRC           pearOS-bsd/d checkout
#   PEAROS_PD_OUT        PureDarwin store-path manifest
#   PEAROS_DARWIN_SDK    PureDarwin open-source SDK
#   DAEMONS_OUT          output directory
#   DARWIN_CC, LD64_LLD  host clang and Mach-O linker overrides

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SRC=${PEAR_D_SRC:-$ROOT/third_party/pearOS-d}
OUT=${DAEMONS_OUT:-${WINDOWSERVER_OUT:-$ROOT/build/darwin}}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
SDK=${PEAROS_DARWIN_SDK:?set PEAROS_DARWIN_SDK to the PureDarwin OSS SDK}
LIST=$ROOT/scripts/lib/pearos-daemons.list
FRAMEWORKS=$OUT/System/Library/Frameworks
OBJ=$OUT/.obj/daemon-extras
VERSION=${PEAROS_DARWIN_MIN_VERSION:-26.5}

for tool in clang llvm-nm file rg; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "build-pearos-daemon-extras.sh: required tool not found: $tool" >&2
        exit 1
    }
done

if [ ! -f "$PD_OUT/store-paths.env" ]; then
    echo "build-pearos-daemon-extras.sh: missing $PD_OUT/store-paths.env" >&2
    exit 1
fi
# shellcheck disable=SC1090
. "$PD_OUT/store-paths.env"

for variable in PD_LIBSYSTEM PD_LIBOBJC PD_COREF PD_FOUNDATION PD_COREGRAPHICS \
    PD_CORETEXT PD_ONYX2D PD_DISK_ARBITRATION; do
    eval "path=\${$variable:-}"
    if [ -z "$path" ] || [ ! -d "$path" ]; then
        echo "build-pearos-daemon-extras.sh: $variable is missing or stale" >&2
        exit 1
    fi
done

FOUNDATION_BINARY=$PD_FOUNDATION/System/Library/Frameworks/Foundation.framework/Versions/A/Foundation
CORESERVICES_BINARY=$FRAMEWORKS/CoreServices.framework/Versions/A/CoreServices
for binary in "$FOUNDATION_BINARY" "$CORESERVICES_BINARY"; do
    if [ ! -f "$binary" ]; then
        echo "build-pearos-daemon-extras.sh: missing $binary; build desktop dependencies first" >&2
        exit 1
    fi
done

CLANG=${DARWIN_CC:-clang}
LD=${LD64_LLD:-$(command -v ld64.lld || true)}
CLANG=$(command -v "$CLANG" || true)
if [ -z "$CLANG" ] || [ -z "$LD" ] || [ ! -x "$LD" ]; then
    echo "build-pearos-daemon-extras.sh: set DARWIN_CC and LD64_LLD to executable tools" >&2
    exit 1
fi

mkdir -p "$OBJ"
RESOURCE_HEADERS=$("$CLANG" -print-resource-dir)/include
COMMON_FLAGS=(
    --target=x86_64-apple-macosx"$VERSION"
    "-mmacosx-version-min=$VERSION"
    -isysroot "$SDK"
    -O1 -fblocks -fno-stack-protector -Wno-everything
    -isystem "$RESOURCE_HEADERS"
    -I"$PD_LIBSYSTEM/usr/include"
    -I"$PD_COREF/usr/include"
    -I"$PD_FOUNDATION/usr/include"
    -I"$PD_COREGRAPHICS/usr/include"
    -I"$PD_CORETEXT/usr/include"
    -I"$PD_ONYX2D/usr/include"
    -I"$ROOT/third_party/PureDarwin/src/Libraries/CoreServices/include"
    -F"$FRAMEWORKS"
    -F"$PD_FOUNDATION/System/Library/Frameworks"
    -F"$PD_COREF/System/Library/Frameworks"
    -F"$PD_COREGRAPHICS/System/Library/Frameworks"
    -F"$PD_CORETEXT/System/Library/Frameworks"
    -F"$PD_ONYX2D/System/Library/Frameworks"
    -L"$PD_LIBSYSTEM/usr/lib"
    -L"$PD_LIBOBJC/usr/lib"
    -L"$PD_COREF/usr/lib"
    -L"$PD_FOUNDATION/usr/lib"
    -L"$PD_COREGRAPHICS/usr/lib"
    -L"$PD_CORETEXT/usr/lib"
    -L"$PD_ONYX2D/usr/lib"
)

build_objc_daemon() {
    local name=$1 source=$2 arc=$3
    local object=$OBJ/$name.o
    local output=$OUT/$name
    local -a compile_flags=("${COMMON_FLAGS[@]}")
    local -a frameworks=(-framework Foundation)

    if [ "$arc" = yes ]; then
        compile_flags+=(-fobjc-arc)
    else
        compile_flags+=(-fno-objc-arc)
    fi
    if [ "$name" = lsd-objc ]; then
        # LSRegisterURL is implemented by the source-built CoreServices
        # framework; retain it as an explicit dyld dependency.
        frameworks+=(-framework CoreServices)
        if ! rg -q '@protocol[[:space:]]+NSXPCListenerDelegate' \
            "$PD_FOUNDATION/usr/include"; then
            compile_flags+=(-include "$ROOT/scripts/lib/compat/nsxpc-listener-delegate.h")
        fi
    fi

    echo "==> $name (pearOS d, x86_64 Mach-O)"
    "$CLANG" "${compile_flags[@]}" -c "$source" -o "$object"
    "$LD" -arch x86_64 -platform_version macos "$VERSION" "$VERSION" \
        -syslibroot "$SDK" -e _main -undefined dynamic_lookup \
        -F"$FRAMEWORKS" \
        -F"$PD_FOUNDATION/System/Library/Frameworks" \
        -F"$PD_COREF/System/Library/Frameworks" \
        -L"$PD_LIBSYSTEM/usr/lib" \
        -L"$PD_LIBSYSTEM/usr/lib/system" \
        -L"$PD_LIBOBJC/usr/lib" \
        -L"$PD_COREF/usr/lib" \
        -L"$PD_FOUNDATION/usr/lib" \
        "$object" "${frameworks[@]}" -lobjc -lSystem -o "$output"
    file "$output"
}

while IFS='|' read -r name source _plist _cflags _lflags aggregate_output; do
    case "$name" in
        lsd-objc|wm-stub)
            if [ ! -f "$SRC/darwin/$source" ]; then
                echo "build-pearos-daemon-extras.sh: missing source $SRC/darwin/$source" >&2
                exit 1
            fi
            if [ "$name" = lsd-objc ]; then
                build_objc_daemon "$name" "$SRC/darwin/$source" yes
            else
                build_objc_daemon "$name" "$SRC/darwin/$source" no
            fi
            ;;
        diskarbitrationd)
            source_binary=$PD_DISK_ARBITRATION/usr/libexec/diskarbitrationd
            if [ ! -f "$source_binary" ]; then
                echo "build-pearos-daemon-extras.sh: PureDarwin did not build $source_binary" >&2
                exit 1
            fi
            install -m 0755 "$source_binary" "$OUT/diskarbitrationd"
            file "$OUT/diskarbitrationd"
            ;;
        *)
            [ -z "$aggregate_output" ] || continue
            ;;
    esac
done < "$LIST"

echo "Built the extra Foundation-based pearOS d targets."
