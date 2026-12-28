#!/usr/bin/env bash
#
# Build pearOS's launchd and notifyd (from pearOS-bsd/d), plus the console
# session launcher, as
# Mach-O x86_64 programs, the way pearOS's own darwin/build.sh does, but with
# this project's host toolchain (clang + ld64.lld) and no /usr/local/llvm21
# dependency.
#
# launchd is plain C: it makes a port, sets it as its own TASK_BOOTSTRAP_PORT
# and answers the XPC requests libxpc sends there; notifyd is the notification
# service it starts. Both link against libSystem at run time, which the image
# provides (see scripts/stage-darwin-userland.sh).
#
# Usage:
#   scripts/build-launchd.sh [--force]
#
# Environment:
#   PEAR_D_SRC       pearOS-bsd/d checkout (default: third_party/pearOS-d)
#   LAUNCHD_OUT      output directory (default: build/darwin)
#   LD64_LLD         ld64.lld to link with

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SRC=${PEAR_D_SRC:-$ROOT/third_party/pearOS-d}
OUT=${LAUNCHD_OUT:-$ROOT/build/darwin}
FORCE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1; shift ;;
        -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
        *) echo "build-launchd.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

D=$SRC/darwin/launchd
if [ ! -f "$D/launchd.c" ]; then
    echo "build-launchd.sh: $D/launchd.c missing" >&2
    echo "  clone it: git clone https://github.com/pearOS-bsd/d $SRC" >&2
    exit 1
fi

# ld64.lld and clang come from the shared toolchain helper (see
# scripts/lib/darwin-toolchain.sh).
. "$ROOT/scripts/lib/darwin-toolchain.sh"
LD=$(find_darwin_ld64) || {
    echo "build-launchd.sh: no ld64.lld found; set LD64_LLD" >&2
    exit 1
}
CC=$(find_darwin_cc) || {
    echo "build-launchd.sh: no clang found; set DARWIN_CC" >&2
    exit 1
}

mkdir -p "$OUT"
mkdir -p "$OUT/.obj"

out=$OUT/launchd
notifyd_out=$OUT/notifyd
NOTIFYD=$SRC/darwin/notifyd
CONSOLE=$ROOT/src/userspace/console
console_out=$OUT/pear-console-session
if [ "$FORCE" != 1 ] && [ -f "$out" ] && [ "$out" -nt "$D/launchd.c" ] &&
    [ "$out" -nt "$D/libSystem.tbd" ] &&
    [ "$out" -nt "$ROOT/patches/pearOS-d/0003-initialize-hostname.patch" ] &&
   [ -f "$notifyd_out" ] && [ "$notifyd_out" -nt "$NOTIFYD/notifyd.c" ] &&
   [ "$notifyd_out" -nt "$NOTIFYD/libSystem.tbd" ] &&
   [ -f "$console_out" ] && [ "$console_out" -nt "$CONSOLE/console_session.c" ] &&
   [ "$console_out" -nt "$CONSOLE/libSystem.tbd" ]; then
    echo "==> launchd, notifyd and console session already built ($OUT); pass --force to rebuild"
    exit 0
fi

# Both programs are plain C against libSystem. The tbd stub is the linker's
# only input beyond the object: it declares the libSystem symbols they import,
# so no SDK is needed to link.
build_daemon() {
    local name=$1 src=$2 tbd=$3 obj=$OUT/.obj/$1.o
    echo "==> $name (Darwin x86_64 Mach-O)"
    cp "$tbd" "$OUT/.obj/libSystem.tbd"
    "$CC" --target=x86_64-apple-macosx12.0 -O1 -ffreestanding -fno-builtin \
        -fno-stack-protector -c "$src" -o "$obj"
    "$LD" -arch x86_64 -platform_version macos 12.0 12.0 -e _main \
        -o "$OUT/$name" "$obj" -L"$OUT/.obj" -lSystem
    file "$OUT/$name"
}

# Apply the project boot configuration patch to an isolated upstream mirror.
mirror=$OUT/.obj/launchd-source
mkdir -p "$mirror/darwin/launchd"
cp "$D/launchd.c" "$D/libSystem.tbd" "$mirror/darwin/launchd/"
git -C "$mirror" init -q
git -C "$mirror" add darwin/launchd/launchd.c darwin/launchd/libSystem.tbd
git -C "$mirror" apply --3way "$ROOT/patches/pearOS-d/0003-initialize-hostname.patch"
build_daemon launchd "$mirror/darwin/launchd/launchd.c" "$mirror/darwin/launchd/libSystem.tbd"
build_daemon pear-console-session "$CONSOLE/console_session.c" "$CONSOLE/libSystem.tbd"

# notifyd is the system notification service; launchd starts it by default, so
# it has to be a real, reproducible build and not a locally kept binary.
if [ -f "$NOTIFYD/notifyd.c" ]; then
    build_daemon notifyd "$NOTIFYD/notifyd.c" "$NOTIFYD/libSystem.tbd"
else
    echo "==> notifyd sources missing ($NOTIFYD); skipping it" >&2
fi
