#!/usr/bin/env bash
#
# Build every x86_64 target in pearOS-bsd/d's Darwin daemon aggregate and the
# lookuptest diagnostic. Run the upstream recipe from a patched temporary copy
# so the pinned submodule stays pristine and host LLVM paths remain configurable.
#
# The list of daemons (and their job plists) is scripts/lib/pearos-daemons.list.
#
# Usage:
#   scripts/build-pearos-daemons.sh [--force]
#
# Environment:
#   PEAR_D_SRC       pearOS-bsd/d checkout (default: third_party/pearOS-d)
#   DAEMONS_OUT      output directory (default: build/darwin)
#   CC, LD64_LLD     compiler and linker overrides

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SRC=${PEAR_D_SRC:-$ROOT/third_party/pearOS-d}
OUT=${DAEMONS_OUT:-$ROOT/build/darwin}
LIST=$ROOT/scripts/lib/pearos-daemons.list
FORCE=0

while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1; shift ;;
        -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
        *) echo "build-pearos-daemons.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

. "$ROOT/scripts/lib/darwin-toolchain.sh"
CC=$(find_darwin_cc) || {
    echo "build-pearos-daemons.sh: no clang found; set DARWIN_CC" >&2
    exit 1
}
LD=$(find_darwin_ld64) || {
    echo "build-pearos-daemons.sh: no ld64.lld found; set LD64_LLD" >&2
    exit 1
}

# build_one NAME SOURCE TBD-DIR COMPILE-FLAGS LINK-FLAGS
# The .tbd stubs are the linker's only input beyond the object, so no SDK is
# needed. Link flags name a stub in the source directory (CoreFoundation) or
# pass through as ld64 flags (for example tccd's weak sqlite dependency).
build_one() {
    local name=$1 src=$2 tbddir=$3 cflags=$4 lflags=$5
    local obj=$OUT/.obj/$name
    mkdir -p "$obj"
    # The object and the finished program are rebuilt only when the source
    # changed, unless --force was given.
    if [ "$FORCE" != 1 ] && [ -f "$OUT/$name" ] && [ "$OUT/$name" -nt "$src" ]; then
        echo "==> $name is up to date"
        return 0
    fi
    cp "$tbddir/libSystem.tbd" "$obj/libSystem.tbd"
    [ -f "$tbddir/libsqlite3.tbd" ] && cp "$tbddir/libsqlite3.tbd" "$obj/libsqlite3.tbd"
    [ -f "$tbddir/CoreFoundation.tbd" ] && cp "$tbddir/CoreFoundation.tbd" "$obj/CoreFoundation.tbd"
    echo "==> $name (pearOS d, x86_64 Mach-O)"
    # shellcheck disable=SC2086  # the flag lists are deliberately word-split
    "$CC" --target=x86_64-apple-macosx12.0 -O1 -ffreestanding -fno-builtin \
        -fno-stack-protector -Wall -Wno-unused-function $cflags \
        -c "$src" -o "$obj/$name.o"
    # shellcheck disable=SC2086
    local -a link_args=()
    local flag
    for flag in $lflags; do
        case "$flag" in
            CoreFoundation) link_args+=("$obj/CoreFoundation.tbd") ;;
            *) link_args+=("$flag") ;;
        esac
    done
    "$LD" -arch x86_64 -platform_version macos 12.0 12.0 -e _main \
        -o "$OUT/$name" "$obj/$name.o" -L"$obj" -lSystem "${link_args[@]}"
    file "$OUT/$name"
}

mkdir -p "$OUT" "$OUT/.obj"

RUN_WORK=$(mktemp -d "${TMPDIR:-/tmp}/pearos-d-daemons.XXXXXX")
trap 'rm -rf "$RUN_WORK"' EXIT
UPSTREAM=$RUN_WORK/darwin
UPSTREAM_OUT=$RUN_WORK/out
mkdir -p "$UPSTREAM_OUT"

if [ ! -f "$SRC/darwin/build.sh" ]; then
    echo "build-pearos-daemons.sh: upstream aggregate is missing: $SRC/darwin/build.sh" >&2
    exit 1
fi
cp -a "$SRC/darwin" "$UPSTREAM"
git -C "$RUN_WORK" apply --unidiff-zero \
    "$ROOT/patches/pearOS-d/0001-linux-toolchain-overrides.patch"
git -C "$RUN_WORK" apply \
    "$ROOT/patches/pearOS-d/0002-carender-inline-image-receive.patch"

# The upstream aggregate keeps successful output brief. Retain its source
# recipes and output layout, but provide our selected host cross-toolchain.
echo "==> pearOS-bsd/d Darwin daemon aggregate (x86_64 Mach-O)"
CC="$CC" LD64="$LD" sh "$UPSTREAM/build.sh" "$UPSTREAM_OUT"

FILE=${FILE:-file}
command -v "$FILE" >/dev/null 2>&1 || {
    echo "build-pearos-daemons.sh: file utility not found (set FILE)" >&2
    exit 1
}

while IFS='|' read -r name src plist cflags lflags aggregate_output; do
    case "$name" in ""|\#*) continue ;; esac
    if [ ! -f "$SRC/darwin/$src" ]; then
        echo "build-pearos-daemons.sh: $src missing (PEAR_D_SRC=$SRC)" >&2
        exit 1
    fi
    if [ -z "$aggregate_output" ]; then
        echo "deferred $name to scripts/build-pearos-daemon-extras.sh"
        continue
    fi
    if [ ! -f "$UPSTREAM_OUT/$aggregate_output" ]; then
        echo "build-pearos-daemons.sh: upstream target $name did not produce $aggregate_output" >&2
        exit 1
    fi
    if ! "$FILE" -b "$UPSTREAM_OUT/$aggregate_output" |
        rg -q '^Mach-O 64-bit x86_64 executable'; then
        echo "build-pearos-daemons.sh: $name is not an x86_64 Mach-O executable" >&2
        "$FILE" -b "$UPSTREAM_OUT/$aggregate_output" >&2 || true
        exit 1
    fi
    install -m 0755 "$UPSTREAM_OUT/$aggregate_output" "$OUT/$name"
    echo "built $OUT/$name"
done < "$LIST"

# lookuptest: asks the bootstrap port for a service by name, the way a program
# does.  It is the image's diagnostic for "did launchd start this daemon and
# did it check in?" and the shell test drives it.
build_one lookuptest "$SRC/darwin/launchd/lookuptest.c" "$SRC/darwin/launchd" "" ""
