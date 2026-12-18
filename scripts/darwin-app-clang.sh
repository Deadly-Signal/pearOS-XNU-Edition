#!/usr/bin/env bash
# Host clang driver for upstream pearOS app build.sh recipes on Linux.
# The recipes keep their normal source lists and bundle assembly; this wrapper
# supplies PureDarwin's open SDK, headers, frameworks, and Mach-O linker.

set -euo pipefail

ROOT=${PEAROS_ROOT:?PEAROS_ROOT must point at the repository}
SDK=${PEAROS_DARWIN_SDK:?PEAROS_DARWIN_SDK must point at the open Darwin SDK}
HOST_CLANG=${PEAROS_HOST_CLANG:?PEAROS_HOST_CLANG must name the host clang}
LD64_LLD=${LD64_LLD:?LD64_LLD must name ld64.lld}
OUT=${WINDOWSERVER_OUT:?WINDOWSERVER_OUT must name the framework build root}
PD_OUT=${PEAROS_PD_OUT:?PEAROS_PD_OUT must name the PureDarwin paths file directory}

# shellcheck disable=SC1090
. "$PD_OUT/store-paths.env"

SDK=$(cd "$SDK" && pwd)
HOST_CLANG=$(command -v "$HOST_CLANG")

args=()
compile_only=0
deployment_target=${PEAROS_MACOS_MIN_VERSION:-13.0}
while [ "$#" -gt 0 ]; do
    case "$1" in
        -c|-E|-S|-fsyntax-only) compile_only=1 ;;
        -mmacosx-version-min=*) deployment_target=${1#*=} ;;
        -mmacosx-version-min)
            [ "$#" -ge 2 ] || { echo "darwin-app-clang.sh: -mmacosx-version-min requires a version" >&2; exit 2; }
            deployment_target=$2
            ;;
        -framework)
            [ "$#" -ge 2 ] || { echo "darwin-app-clang.sh: -framework requires a name" >&2; exit 2; }
            if [ "$2" = Cocoa ]; then
                # Cocoa is an umbrella; our open implementation is AppKit plus
                # Foundation, and both are explicit runtime dependencies.
                args+=(-framework AppKit -framework Foundation)
                shift 2
                continue
            fi
            args+=("$1" "$2")
            shift 2
            continue
            ;;
        *) ;;
    esac
    args+=("$1")
    shift
done

resource_includes=$("$HOST_CLANG" -print-resource-dir)/include
common=(
    --target=x86_64-apple-macosx"$deployment_target"
    -arch x86_64
    -isysroot "$SDK"
    "-fuse-ld=$LD64_LLD"
    -Wl,-platform_version,macos,"$deployment_target",26.5
    # These diagnostics originate in the pinned open SDK headers, not app
    # sources. Preserve each app's own -Werror policy for its implementation.
    -Wno-error=nullability-completeness
    -Wno-error=nullability-completeness-on-arrays
    -Wno-error=nullability-inferred-on-nested-type
    -Wno-error=nullability
    -Wno-error=swift-name-attribute
    -Wno-error=literal-range
    -Wno-error=missing-selector-name
    -Wno-missing-selector-name
    -Wno-error=nonnull
    -isystem "$resource_includes"
    # Prefer PureDarwin's full public AppKit API over the pearOS desktop
    # runtime's intentionally smaller header subset.
    -I"${PD_APPKIT}/usr/include"
    -I"${PD_MESA}/usr/include"
    -I"$OUT/.obj/apps/include"
    # The SDK stub omits PureDarwin's intentionally bounded Security umbrella
    # header. Use the matching pinned open-source declarations; framework
    # headers themselves remain resolved from the SDK and runtime package.
    -I"$ROOT/third_party/PureDarwin/src/Libraries/Security/include"
    -I"$ROOT/third_party/PureDarwin/src/Frameworks"
    -I"$ROOT/third_party/PureDarwin/src/Frameworks/OpenGL/include"
    -I"$OUT/.obj/desktop-frameworks/include"
    -I"$ROOT/src/display/include"
    -I"$ROOT/src/display/compat"
    -I"$ROOT/third_party/pearOS-AppKit/decompiled/src"
    -I"$ROOT/third_party/pearOS-QuartzCore/include"
    -I"$ROOT/third_party/PureDarwin/src/Libraries/CoreServices/include"
    -I"${PD_LIBSYSTEM}/usr/include"
    -I"${PD_COREF}/usr/include"
    -I"${PD_FOUNDATION}/usr/include"
    -I"${PD_COREGRAPHICS}/usr/include"
    -I"${PD_CORETEXT}/usr/include"
    -I"${PD_ONYX2D}/usr/include"
    -I"${PD_APP_FRAMEWORKS}/include"
    -I"${PD_SQLITE3}/include"
    -F"$OUT/System/Library/Frameworks"
    -F"${PD_APP_FRAMEWORKS}/System/Library/Frameworks"
    -F"${PD_FOUNDATION}/System/Library/Frameworks"
    -F"${PD_COREF}/System/Library/Frameworks"
    -F"${PD_COREGRAPHICS}/System/Library/Frameworks"
    -F"${PD_CORETEXT}/System/Library/Frameworks"
    -F"${PD_ONYX2D}/System/Library/Frameworks"
    -L"${PD_LIBSYSTEM}/usr/lib"
    -L"${PD_LIBSYSTEM}/usr/lib/system"
    -L"${PD_LIBOBJC}/usr/lib"
    -L"${PD_COREF}/usr/lib"
    -L"${PD_FOUNDATION}/usr/lib"
    -L"${PD_COREGRAPHICS}/usr/lib"
    -L"${PD_CORETEXT}/usr/lib"
    -L"${PD_ONYX2D}/usr/lib"
    -L"${PD_APP_FRAMEWORKS}/usr/lib"
    -L"${PD_LIBSQLITE3}/usr/lib"
    -L"${PD_SQLITE3}/lib"
)
if [ -f "$OUT/.obj/apps/include/pearos-c-string-compat.h" ]; then
    common+=(-include "$OUT/.obj/apps/include/pearos-c-string-compat.h")
fi

if [ "$compile_only" -eq 0 ]; then
    common+=(-Wl,-undefined,dynamic_lookup)
fi

exec "$HOST_CLANG" "${common[@]}" "${args[@]}"
