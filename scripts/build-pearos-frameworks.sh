#!/usr/bin/env bash
#
# Build open, deliberately scoped Automator and MapKit compatibility frameworks.
# These are separate from AppKit so applications remain independently packaged.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/pearos-userland}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}

if [ -f "$PD_OUT/store-paths.env" ]; then
    # shellcheck disable=SC1090
    . "$PD_OUT/store-paths.env"
fi

for required in PEAROS_DARWIN_SDK PD_FOUNDATION PD_COREGRAPHICS PD_COREF \
    PD_LIBOBJC PD_LIBSYSTEM; do
    eval "value=\${$required:-}"
    if [ -z "$value" ] || [ ! -d "$value" ]; then
        echo "build-pearos-frameworks.sh: missing $required; fetch the PureDarwin userland first" >&2
        exit 1
    fi
done

FRAMEWORKS=$OUT/System/Library/Frameworks
SDK_HEADERS=$ROOT/third_party/pearOS-SDK/include-macho
LOG_DIR=${PEAROS_BUILD_LOG_DIR:-${TMPDIR:-/tmp}/pearos-userland}
mkdir -p "$LOG_DIR" "$OUT/tests" "$OUT/.obj/apps/include/CoreLocation"
install -m 0644 "$SDK_HEADERS/CoreLocation/CoreLocation.h" \
    "$OUT/.obj/apps/include/CoreLocation/CoreLocation.h"
# This framework step precedes the upstream app build, so it cannot depend on
# that later step having populated the shared include overlay. Automator's
# public header imports Cocoa, whose compatibility umbrella supplies the
# missing open ApplicationServices IconRef handle before AppKit reaches it.
install -D -m 0644 "$ROOT/scripts/lib/compat/Cocoa/Cocoa.h" \
    "$OUT/.obj/apps/include/Cocoa/Cocoa.h"
install -D -m 0644 "$ROOT/scripts/lib/compat/ApplicationServices/ApplicationServices.h" \
    "$OUT/.obj/apps/include/ApplicationServices/ApplicationServices.h"
install -D -m 0644 "$ROOT/scripts/lib/compat/Foundation/NSCache.h" \
    "$OUT/.obj/apps/include/Foundation/NSCache.h"
install -D -m 0644 "$SDK_HEADERS/Foundation/NSByteOrder.h" \
    "$OUT/.obj/apps/include/Foundation/NSByteOrder.h"
install -D -m 0644 "$SDK_HEADERS/pearos/SystemServicesAdds.h" \
    "$OUT/.obj/apps/include/pearos/SystemServicesAdds.h"

build_framework() {
    local name=$1 source=$2
    shift 2
    local bundle=$FRAMEWORKS/$name.framework
    local version=$bundle/Versions/A
    local log=$LOG_DIR/framework-$name.log

    mkdir -p "$version/Headers" "$version/Resources"
    install -m 0644 "$SDK_HEADERS/$name/$name.h" "$version/Headers/$name.h"
    ln -sfn A "$bundle/Versions/Current"
    ln -sfn Versions/Current/Headers "$bundle/Headers"
    ln -sfn Versions/Current/Resources "$bundle/Resources"

    if env PEAROS_ROOT="$ROOT" PEAROS_HOST_CLANG="${PEAROS_HOST_CLANG:-}" \
        PEAROS_DARWIN_SDK="$PEAROS_DARWIN_SDK" PEAROS_PD_OUT="$PD_OUT" \
        WINDOWSERVER_OUT="$OUT" "$ROOT/scripts/darwin-app-clang.sh" \
        -dynamiclib -fobjc-arc -fblocks \
        -install_name "/System/Library/Frameworks/$name.framework/Versions/A/$name" \
        "$source" "$@" -framework Cocoa -o "$version/$name" >"$log" 2>&1; then
        ln -sfn "Versions/Current/$name" "$bundle/$name"
    else
        echo "build-pearos-frameworks.sh: failed to build $name; full log: $log" >&2
        tail -100 "$log" >&2
        return 1
    fi
}

build_framework Automator "$ROOT/src/frameworks/Automator/Automator.m"
build_framework MapKit "$ROOT/src/frameworks/MapKit/MapKit.m" \
    "$ROOT/src/frameworks/MapKit/geometry.c"

build_test() {
    local name=$1 source=$2 framework=$3
    local output=$OUT/tests/$name
    local log=$LOG_DIR/test-$name-build.log
    if env PEAROS_ROOT="$ROOT" PEAROS_HOST_CLANG="${PEAROS_HOST_CLANG:-}" \
        PEAROS_DARWIN_SDK="$PEAROS_DARWIN_SDK" PEAROS_PD_OUT="$PD_OUT" \
        WINDOWSERVER_OUT="$OUT" "$ROOT/scripts/darwin-app-clang.sh" \
        -fobjc-arc -fblocks -Wno-everything "$source" \
        -framework "$framework" \
        -framework Cocoa -o "$output" >"$log" 2>&1; then
        chmod 0755 "$output"
    else
        echo "build-pearos-frameworks.sh: failed to build $name; full log: $log" >&2
        tail -100 "$log" >&2
        return 1
    fi
}

build_test automator-framework-test "$ROOT/tests/automator/automator.m" Automator
build_test mapkit-framework-test "$ROOT/tests/mapkit/mapkit.m" MapKit

echo "Built open Automator and MapKit framework subsets and their runtime tests."
