#!/usr/bin/env bash
#
# Build the upstream WindowServer protocol/composition smoke client as Mach-O.
#
# Usage:
#   scripts/build-windowserver-smoke.sh [--force]
#
# Output:
#   build/darwin/windowserver-smoke

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=${WINDOWSERVER_OUT:-$ROOT/build/darwin}
PD=${PEAROS_PD_ROOT:-$ROOT/third_party/PureDarwin}
WS=$ROOT/third_party/pearOS-WindowServer
SKYLIGHT=$ROOT/third_party/pearOS-SkyLight
FORCE=0

while [ "$#" -gt 0 ]; do
	case "$1" in
		--force) FORCE=1; shift ;;
		-h|--help) sed -n '2,10p' "$0"; exit 0 ;;
		*) echo "build-windowserver-smoke.sh: unknown argument: $1" >&2; exit 2 ;;
	esac
done

# shellcheck disable=SC1091
. "$ROOT/scripts/xnu-env.sh" >/dev/null
. "$ROOT/scripts/lib/darwin-toolchain.sh"
FAKEROOT=$XNU_FAKEROOT
CC=$(find_darwin_cc)
LD=$(find_darwin_ld64)
APP=$OUT/windowserver-smoke
OBJ=$OUT/.obj/windowserver-smoke

# The smoke client exercises the public SkyLight shim as well as the direct
# WindowServer transport used to paint and receive input.
"$ROOT/scripts/build-skylight-client.sh"

if [ "$FORCE" != 1 ] && [ -f "$APP" ] &&
    [ "$APP" -nt "$ROOT/src/display/windowserver_smoke.c" ] &&
    [ "$APP" -nt "$WS/src/client.c" ] &&
    [ "$APP" -nt "$SKYLIGHT/client/skylight.c" ] &&
    [ "$APP" -nt "$SKYLIGHT/include/SkyLight.h" ] &&
    [ "$APP" -nt "$SKYLIGHT/include/sls_wire.h" ] &&
    [ "$APP" -nt "$ROOT/scripts/build-windowserver-smoke.sh" ]; then
	echo "==> WindowServer smoke client already built ($APP); pass --force to rebuild"
	exit 0
fi

mkdir -p "$OBJ"
LOG=$OBJ/build.log
: > "$LOG"
CFLAGS=(
	--target=x86_64-apple-macosx12.0
	-mmacosx-version-min=12.0
	-std=c99 -O2 -g
	-D_DEFAULT_SOURCE -D_BSD_SOURCE
	-Wall -Wextra -Wno-nullability-completeness -Wno-availability
	-include "$ROOT/src/display/compat/puredarwin_availability.h"
	-I"$PD/src/Libraries/AvailabilityVersions/include"
	-I"$FAKEROOT/usr/include"
	-I"$ROOT/xnu/EXTERNAL_HEADERS"
	-I"$WS/include" -I"$WS/src"
	-I"$SKYLIGHT/include"
)
while IFS= read -r header_dir; do
	[ -d "$header_dir" ] || continue
	CFLAGS+=("-I$header_dir")
done <<EOF
$PD/src/Libraries/CommonCrypto/include
$PD/src/Libraries/libSystem/libc/include
$PD/src/Libraries/libSystem/libc/darwin
$PD/src/Libraries/libSystem/libc/libdarwin/sys-include
$PD/src/Libraries/libSystem/libc/libdarwin/os-include
$PD/src/Libraries/libSystem/libsystem_kernel/include
$PD/src/Libraries/libSystem/libmalloc/include
$PD/src/Libraries/libSystem/pthread/include
$PD/src/Libraries/libSystem/libdispatch/compat-include
$PD/src/Kernel/xnu/bsd
EOF

SOURCES=(
	"$WS/src/client.c"
	"$WS/src/compositor_sw.c"
	"$WS/src/region.c"
	"$WS/src/ipc.c"
	"$WS/src/evrec.c"
	"$WS/src/buffer.c"
	"$ROOT/src/display/windowserver_smoke.c"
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

echo "==> link WindowServer smoke client"
if ! "$LD" -arch x86_64 -platform_version macos 12.0 12.0 -e _main \
    -undefined dynamic_lookup -o "$APP" "${OBJECTS[@]}" \
    "$OUT/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight" \
    "$ROOT/src/display/libSystem.tbd" >>"$LOG" 2>&1; then
	tail -80 "$LOG" >&2
	exit 1
fi
file "$APP"
