#!/usr/bin/env bash
#
# Build pearOS's launchd (from the pearOS-bsd/d repository) as a Mach-O x86_64
# program, the way pearOS's own darwin/build.sh does, but with this project's
# host toolchain (clang + ld64.lld) and no /usr/local/llvm21 dependency.
#
# launchd is plain C: it makes a port, sets it as its own TASK_BOOTSTRAP_PORT
# and answers the XPC requests libxpc sends there. It links against libSystem at
# run time, which the image provides (see scripts/stage-darwin-userland.sh).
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

# ld64.lld ships with LLVM; prefer an explicit override, then whatever is on
# the host, then the versioned Debian path.
find_ld64() {
    if [ -n "${LD64_LLD:-}" ]; then echo "$LD64_LLD"; return 0; fi
    if command -v ld64.lld >/dev/null 2>&1; then command -v ld64.lld; return 0; fi
    local p
    p=$(find /usr/lib/llvm-*/bin/ld64.lld /usr/local/llvm*/bin/ld64.lld 2>/dev/null | sort -V | tail -1)
    [ -n "$p" ] && { echo "$p"; return 0; }
    return 1
}
LD=$(find_ld64) || {
    echo "build-launchd.sh: no ld64.lld found; set LD64_LLD" >&2
    exit 1
}

mkdir -p "$OUT"
mkdir -p "$OUT/.obj"

out=$OUT/launchd
if [ "$FORCE" != 1 ] && [ -f "$out" ] && [ "$out" -nt "$D/launchd.c" ]; then
    echo "==> launchd already built ($out); pass --force to rebuild"
    exit 0
fi

echo "==> launchd (pearOS d, x86_64 Mach-O)"
# The tbd stub is the linker's only input beyond the object: it declares the
# libSystem symbols launchd imports, so no SDK is needed to link.
cp "$D/libSystem.tbd" "$OUT/.obj/libSystem.tbd"
clang --target=x86_64-apple-macosx12.0 -O1 -ffreestanding -fno-builtin \
    -fno-stack-protector -c "$D/launchd.c" -o "$OUT/.obj/launchd.o"
"$LD" -arch x86_64 -platform_version macos 12.0 12.0 -e _main \
    -o "$out" "$OUT/.obj/launchd.o" -L"$OUT/.obj" -lSystem

file "$out"
