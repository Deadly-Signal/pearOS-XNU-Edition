#!/usr/bin/env bash
#
# Cross-build the pearOS BSD software compositor and SkyLight handlers as an
# x86_64 Darwin executable, with this project's PearFramebuffer/PearHID bridge.
#
# Requirements:
#   - initialized PureDarwin, WindowServer and SkyLight submodules
#   - the project XNU cross-toolchain and staged fakeroot
#
# Environment:
#   PEAROS_PD_ROOT     PureDarwin source root (default third_party/PureDarwin)
#   WINDOWSERVER_OUT   output directory (default build/darwin)
#   DARWIN_CC, LD64_LLD tool overrides

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/darwin}
PD=${PEAROS_PD_ROOT:-$ROOT/third_party/PureDarwin}

WS=$ROOT/third_party/pearOS-WindowServer
SKYLIGHT=$ROOT/third_party/pearOS-SkyLight
for required in "$WS/Makefile" "$SKYLIGHT/include/sls_wire.h"; do
	if [ ! -f "$required" ]; then
		echo "build-windowserver.sh: missing $required" >&2
		echo "  initialize submodules with git submodule update --init --recursive" >&2
		exit 1
	fi
done

# shellcheck disable=SC1091
. "$ROOT/scripts/xnu-env.sh" >/dev/null
. "$ROOT/scripts/lib/darwin-toolchain.sh"
FAKEROOT=$XNU_FAKEROOT
CC=$(find_darwin_cc) || {
	echo "build-windowserver.sh: clang is required" >&2
	exit 1
}
LD=$(find_darwin_ld64) || {
	echo "build-windowserver.sh: ld64.lld is required" >&2
	exit 1
}

mkdir -p "$OUT/.obj/windowserver"
OBJ=$OUT/.obj/windowserver
LOG=$OBJ/build.log
: > "$LOG"

# Keep all upstream sources pristine: apply our boot-console handoff patch to a
# generated copy of wsd.c and compile that copy into this project build.
cp "$WS/src/wsd.c" "$OBJ/wsd.c"
if ! patch --silent --forward -p0 -d "$OBJ" \
    <"$ROOT/patches/windowserver/0001-retain-console-until-first-scene.patch"; then
	echo "build-windowserver.sh: failed to apply the WindowServer console patch" >&2
	exit 1
fi

patch --silent --forward --fuzz=0 -p0 -d "$OBJ" \
    < "$ROOT/patches/windowserver/0004-backing-damage.patch"
cp "$WS/src/server.c" "$OBJ/server.c"
patch --silent --forward --fuzz=0 -p0 -d "$OBJ" \
    < "$ROOT/patches/windowserver/0005-stationary-cursor.patch"
# Re-evaluate the key owner after a late menu-bar registration.
mkdir -p "$OBJ/menubar-source"
cp "$OBJ/server.c" "$OBJ/menubar-source/server.c"
git -C "$OBJ/menubar-source" init -q
git -C "$OBJ/menubar-source" add server.c
GIT_CEILING_DIRECTORIES="$OBJ" git -C "$OBJ/menubar-source" apply --3way \
    "$ROOT/patches/windowserver/0013-refresh-key-window-menubar-owner.patch"
cp "$OBJ/menubar-source/server.c" "$OBJ/server.c"
# Keep hot backdrop effects across transient glass updates without changing
# the compositor's pixel-exact backdrop-hash invalidation.
mkdir -p "$OBJ/cache-source/src"
cp "$WS/src/blur.c" "$OBJ/cache-source/src/blur.c"
GIT_CEILING_DIRECTORIES="$OBJ" git -C "$OBJ/cache-source" apply \
    "$ROOT/patches/windowserver/0011-glass-cache-lru.patch"
GIT_CEILING_DIRECTORIES="$OBJ" git -C "$OBJ/cache-source" apply \
    "$ROOT/patches/windowserver/0012-optimize-glass-effect-path.patch"
# The scene painter blends premultiplied layer images with the premultiplied
# source-over path; straight colour there darkened the antialiased edges of
# every native-size icon and image a second time.
cp "$WS/src/ca_scene.c" "$OBJ/ca_scene.c"
patch --silent --forward --fuzz=0 -p0 -d "$OBJ" \
    < "$ROOT/patches/windowserver/0008-premultiplied-image-blend.patch"
# Event taps must tell a right-button release (type 4) from a left-button
# release (type 2); the post-release button mask alone cannot, so preserve
# the released-button mask in the mouse-up record's key field.
patch --silent --forward --fuzz=0 -p0 -d "$OBJ" \
    < "$ROOT/patches/windowserver/0009-preserve-released-mouse-button-for-event-taps.patch"

# Use the headers from the exact PureDarwin and XNU submodule revisions. This
# avoids requiring Apple's SDK or a host-installed SDK package for a cross-build.
PD_HEADERS=(
	"$PD/src/Libraries/AvailabilityVersions/include"
	"$PD/src/Libraries/CommonCrypto/include"
	"$PD/src/Libraries/libSystem/libc/include"
	"$PD/src/Libraries/libSystem/libc/darwin"
	"$PD/src/Libraries/libSystem/libc/libdarwin/sys-include"
	"$PD/src/Libraries/libSystem/libc/libdarwin/os-include"
	"$PD/src/Libraries/libSystem/libsystem_kernel/include"
	"$PD/src/Libraries/libSystem/libmalloc/include"
	"$PD/src/Libraries/libSystem/pthread/include"
	"$PD/src/Libraries/libSystem/libdispatch/compat-include"
	"$PD/src/Kernel/xnu/bsd"
)
for header_dir in "${PD_HEADERS[@]}"; do
	if [ ! -d "$header_dir" ]; then
		echo "build-windowserver.sh: missing PureDarwin headers: $header_dir" >&2
		exit 1
	fi
done
if [ ! -f "$ROOT/src/display/libSystem.tbd" ] ||
    [ ! -f "$FAKEROOT/usr/include/sys/event.h" ]; then
	echo "build-windowserver.sh: stage XNU headers and check libSystem.tbd" >&2
	exit 1
fi

# The framebuffer client build generates deviceUser.c from XNU's device.defs
# and archives the framebuffer, HID, and narrow IOKit MIG clients together.
# Rebuild the same archive we link, including for standalone custom outputs.
PEAR_FRAMEBUFFER_CLIENT_OUT="$OUT" "$ROOT/scripts/build-pearframebuffer-client.sh"

CFLAGS=(
	--target=x86_64-apple-macosx12.0
	-mmacosx-version-min=12.0
	-std=c99 -O2 -g -fno-stack-protector
	-D_DEFAULT_SOURCE -D_BSD_SOURCE -DWS_KMS
	-Wall -Wextra -Wno-nullability-completeness -Wno-availability
	-include "$ROOT/src/display/compat/puredarwin_availability.h"
	-I"$PD/src/Libraries/AvailabilityVersions/include"
	-I"$FAKEROOT/usr/include"
	-I"$ROOT/xnu/EXTERNAL_HEADERS"
	-I"$WS/include" -I"$WS/src"
	-I"$SKYLIGHT/include" -I"$SKYLIGHT/server"
	-I"$ROOT/src/include" -I"$ROOT/src/display"
)
for header_dir in "${PD_HEADERS[@]}"; do
	CFLAGS+=("-I$header_dir")
done

SOURCES=(
	"$WS/src/input.c"
	"$WS/src/keymap.c"
	"$WS/src/cursor.c"
	"$WS/src/fps.c"
	"$WS/src/compositor_sw.c"
	"$OBJ/cache-source/src/blur.c"
	"$OBJ/server.c"
	"$WS/src/shadow.c"
	"$WS/src/region.c"
	"$WS/src/ipc.c"
	"$WS/src/evrec.c"
	"$WS/src/buffer.c"
	"$WS/src/bplist.c"
	"$WS/src/sandbox.c"
	"$WS/src/vnc.c"
	"$OBJ/ca_scene.c"
	"$WS/src/indicator.c"
	"$OBJ/wsd.c"
	"$ROOT/src/display/ws_pear_platform_backend.c"
)
for source in "$SKYLIGHT"/server/*.c; do
	SOURCES+=("$source")
done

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

echo "==> link WindowServer"
if ! "$LD" -arch x86_64 -platform_version macos 12.0 12.0 -e _main \
    -undefined dynamic_lookup -o "$OUT/WindowServer" \
    "${OBJECTS[@]}" "$OUT/libpearframebuffer.a" \
    "$ROOT/src/display/libSystem.tbd" >>"$LOG" 2>&1; then
	tail -80 "$LOG" >&2
	exit 1
fi

file "$OUT/WindowServer"
"$ROOT/scripts/build-windowserver-smoke.sh"
