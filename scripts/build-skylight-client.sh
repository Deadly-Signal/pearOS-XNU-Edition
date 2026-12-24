#!/usr/bin/env bash
#
# Build pearOS's SkyLight client shim as a Darwin private framework.
#
# The shim and the WindowServer stream-socket client are linked together so
# AppKit clients need only load SkyLight.framework, not know the wire protocol.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/darwin}
PD=${PEAROS_PD_ROOT:-$ROOT/third_party/PureDarwin}
WS=$ROOT/third_party/pearOS-WindowServer
SKYLIGHT=$ROOT/third_party/pearOS-SkyLight
FRAMEWORK=$OUT/System/Library/PrivateFrameworks/SkyLight.framework
INSTALL_NAME=/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight
OBJ=$OUT/.obj/skylight-client

# shellcheck disable=SC1091
. "$ROOT/scripts/xnu-env.sh" >/dev/null
. "$ROOT/scripts/lib/darwin-toolchain.sh"
FAKEROOT=$XNU_FAKEROOT
CC=$(find_darwin_cc) || {
	echo "build-skylight-client.sh: clang is required" >&2
	exit 1
}
LD=$(find_darwin_ld64) || {
	echo "build-skylight-client.sh: ld64.lld is required" >&2
	exit 1
}

for required in "$WS/src/client.c" "$SKYLIGHT/client/skylight.c" \
    "$SKYLIGHT/include/SkyLight.h" "$ROOT/src/display/libSystem.tbd"; do
	if [ ! -f "$required" ]; then
		echo "build-skylight-client.sh: missing $required" >&2
		exit 1
	fi
done

OUTPUT=$FRAMEWORK/Versions/A/SkyLight
overlay=$ROOT/patches/windowserver/0002-skylight-client.patch
appearance_overlay=$ROOT/patches/windowserver/0006-skylight-appearance-theme.patch
test -f "$overlay" || { echo "Missing SkyLight overlay: $overlay" >&2; exit 1; }
test -f "$appearance_overlay" || { echo "Missing SkyLight apparatus overlay: $appearance_overlay" >&2; exit 1; }
if [ -f "$OUTPUT" ] &&
    [ -f "$FRAMEWORK/Headers/SkyLight.h" ] &&
    [ "$OUTPUT" -nt "$ROOT/src/display/libSystem.tbd" ] &&
    [ "$OUTPUT" -nt "$ROOT/src/display/compat/puredarwin_availability.h" ] &&
    [ "$OUTPUT" -nt "$overlay" ] &&
    [ "$OUTPUT" -nt "$appearance_overlay" ] &&
    [ "$OUTPUT" -nt "$ROOT/patches/windowserver/0007-client-serialize-transport.patch" ] &&
    [ -z "$(find "$WS/src" "$WS/include" "$SKYLIGHT/client" \
        "$SKYLIGHT/include" -type f -newer "$OUTPUT" -print -quit)" ] &&
    [ "$OUTPUT" -nt "$ROOT/scripts/build-skylight-client.sh" ]; then
	echo "==> SkyLight client already built ($OUTPUT)"
	exit 0
fi

mkdir -p "$OBJ" "$FRAMEWORK/Versions/A/Headers"
# Keep the pinned checkout available for other SDK clients.
# Drop stale headers when switching revisions in an existing output tree.
rm -rf "$OBJ/source"
mkdir -p "$OBJ/source"
cp -R "$SKYLIGHT/client" "$SKYLIGHT/include" "$OBJ/source/"
SKYLIGHT=$OBJ/source
if ! patch --dry-run --silent --fuzz=0 -R -f -p1 -d "$SKYLIGHT" < "$overlay" >/dev/null; then
    patch --silent --forward --fuzz=0 -p1 -d "$SKYLIGHT" < "$overlay"
fi
# The appearance theme client symbols (SLSGetAppearanceThemeLegacy /
# SLSSetAppearanceThemeLegacy) let AppKit, ControlCenter and the Finder share
# the WindowServer's light/dark theme instead of guessing per process.
patch --silent --forward --fuzz=0 -p1 -d "$SKYLIGHT" \
    < "$appearance_overlay"
# Keep the WindowServer client transport thread-safe (serialised request/reply
# exchanges and safe oversized-reply draining) for multi-threaded clients.
WS_PATCHED=$OBJ/source/ws-src
mkdir -p "$WS_PATCHED/src"
cp "$WS/src/client.c" "$WS/src/ipc.c" "$WS_PATCHED/src/"
patch --silent --forward --fuzz=0 -p1 -d "$WS_PATCHED" \
    < "$ROOT/patches/windowserver/0007-client-serialize-transport.patch"
LOG=$OBJ/build.log
: > "$LOG"

CFLAGS=(
	--target=x86_64-apple-macosx12.0
	-mmacosx-version-min=12.0
	-std=c99 -O2 -g -fno-stack-protector
	-D_DEFAULT_SOURCE -D_BSD_SOURCE
	-Wall -Wextra -Wno-nullability-completeness -Wno-availability
	-include "$ROOT/src/display/compat/puredarwin_availability.h"
	-I"$PD/src/Libraries/AvailabilityVersions/include"
	-I"$FAKEROOT/usr/include"
	-I"$ROOT/xnu/EXTERNAL_HEADERS"
	-I"$WS/include" -I"$WS/src" -I"$SKYLIGHT/include"
)
for header_dir in \
    "$PD/src/Libraries/CommonCrypto/include" \
    "$PD/src/Libraries/libSystem/libc/include" \
    "$PD/src/Libraries/libSystem/libc/darwin" \
    "$PD/src/Libraries/libSystem/libc/libdarwin/sys-include" \
    "$PD/src/Libraries/libSystem/libc/libdarwin/os-include" \
    "$PD/src/Libraries/libSystem/libsystem_kernel/include" \
    "$PD/src/Libraries/libSystem/libmalloc/include" \
    "$PD/src/Libraries/libSystem/pthread/include" \
    "$PD/src/Libraries/libSystem/libdispatch/compat-include" \
    "$PD/src/Kernel/xnu/bsd"; do
	if [ -d "$header_dir" ]; then
		CFLAGS+=("-I$header_dir")
	fi
done

SOURCES=(
	"$WS_PATCHED/src/client.c"
	"$WS/src/compositor_sw.c"
	"$WS/src/region.c"
	"$WS_PATCHED/src/ipc.c"
	"$WS/src/evrec.c"
	"$WS/src/buffer.c"
	"$SKYLIGHT/client/skylight.c"
)
OBJECTS=()
index=0
for source in "${SOURCES[@]}"; do
	object=$OBJ/$index-$(basename "${source%.c}").o
	echo "==> $(basename "$source") (Darwin x86_64)"
	if ! "$CC" "${CFLAGS[@]}" -c "$source" -o "$object" \
	    >>"$LOG" 2>&1; then
		tail -80 "$LOG" >&2
		exit 1
	fi
	OBJECTS+=("$object")
	index=$((index + 1))
done

mkdir -p "$FRAMEWORK/Versions/A/Resources"
echo "==> link SkyLight client framework"
# Keep debug info in the objects; omit host paths and timestamps from the dylib.
if ! "$LD" -arch x86_64 -dylib -S -platform_version macos 12.0 12.0 \
    -install_name "$INSTALL_NAME" -undefined dynamic_lookup \
    -o "$OUTPUT" "${OBJECTS[@]}" "$ROOT/src/display/libSystem.tbd" \
    >>"$LOG" 2>&1; then
	tail -80 "$LOG" >&2
	exit 1
fi

cp "$SKYLIGHT/include/SkyLight.h" "$FRAMEWORK/Versions/A/Headers/"
ln -sfn A "$FRAMEWORK/Versions/Current"
ln -sfn Versions/Current/SkyLight "$FRAMEWORK/SkyLight"
ln -sfn Versions/Current/Headers "$FRAMEWORK/Headers"
ln -sfn Versions/Current/Resources "$FRAMEWORK/Resources"
file "$OUTPUT"
