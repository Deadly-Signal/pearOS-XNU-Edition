#!/usr/bin/env bash
#
# Install a real Darwin userland into the pearOS root image.
#
# The bootstrap userspace (pearinit + pearsh) exists because there was no
# libSystem or dyld. Both now exist as prebuilt x86_64 Mach-O binaries from
# PureDarwin's binary cache, so this script stages a *real* userland:
#
#   /usr/lib/dyld                 the dynamic linker XNU's load_dylinker() execs
#   /usr/lib/libSystem.B.dylib    libc, libm, pthread, libdl, libinfo, ...
#   /usr/lib/{libc,libm,libdl,libpthread,libinfo}.dylib -> libSystem.B.dylib
#   /usr/lib/libobjc.A.dylib      + libc++ / libc++abi
#   /bin/bash, /bin/zsh           dynamically linked shells
#   /sbin/launchd                 pearOS's launchd (Mach bootstrap server)
#
# The binaries are NOT built here and are NOT part of the repository: they are
# substituted from https://hydra.lab004.dev (PureDarwin's Nix binary cache, the
# same artifacts its release images use), so no 60 GB Nix build is needed and no
# Apple binary is redistributed. Fetch them first with
# scripts/fetch-puredarwin-userland.sh, which writes the store paths this reads.
#
# Usage:
#   scripts/stage-darwin-userland.sh [--image IMG]
#
# Environment:
#   PEAROS_PD_OUT     directory holding store-paths.env from the fetch script
#                     (default: build/darwin-pd)
#   ROOTFS_IMAGE      image to modify (default: build/kexts/ramdisk.ext4)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
IMAGE=${ROOTFS_IMAGE:-$ROOT/build/kexts/ramdisk.ext4}
PD_OUT=${PEAROS_PD_OUT:-$ROOT/build/darwin-pd}
ENVFILE=$PD_OUT/store-paths.env

while [ $# -gt 0 ]; do
    case "$1" in
        --image) IMAGE=$2; shift 2 ;;
        -h|--help) sed -n '2,29p' "$0"; exit 0 ;;
        *) echo "stage-darwin-userland.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ ! -f "$IMAGE" ]; then
    echo "stage-darwin-userland.sh: $IMAGE missing; run scripts/build-rootfs.sh" >&2
    exit 1
fi

if [ ! -f "$ENVFILE" ]; then
    echo "stage-darwin-userland.sh: $ENVFILE missing" >&2
    echo "  run scripts/fetch-puredarwin-userland.sh first" >&2
    exit 1
fi

# The fetch script records real store paths (content hashes), so nothing here
# depends on a particular PureDarwin revision.
# shellcheck disable=SC1090
. "$ENVFILE"

LIBSYSTEM=$PD_LIBSYSTEM
LIBOBJC=$PD_LIBOBJC
LIBCXX=$PD_LIBCXX
LIBCXXABI=$PD_LIBCXXABI
BASH=$PD_BASH
ZSH=$PD_ZSH

# launchd comes from pearOS's own d repository. It is built on the host (it is
# C, a few dozen syscalls, no SDK) unless a prebuilt one is supplied.
LAUNCHD=${PEAROS_LAUNCHD:-$ROOT/build/darwin/launchd}

for f in "$LIBSYSTEM/usr/lib/dyld" "$LIBSYSTEM/usr/lib/libSystem.B.dylib" \
         "$LIBOBJC/usr/lib/libobjc.A.dylib" \
         "$LIBCXX/usr/lib/libc++.1.dylib" \
         "$LIBCXXABI/usr/lib/libc++abi.dylib" \
         "$ZSH/bin/zsh" "$BASH/bin/bash" "$LAUNCHD"; do
    if [ ! -f "$f" ]; then
        echo "stage-darwin-userland.sh: missing $f" >&2
        exit 1
    fi
done

echo "==> installing the Darwin userland from $PD_OUT"

# debugfs commands: `write` replaces the inode, `sif` fixes the mode (debugfs
# keeps the host umask).
run_dbg() { debugfs -w -f - "$IMAGE" >/dev/null 2>&1 || true; }

# debugfs keeps its working directory when a `cd` fails, which would silently
# put a file in the wrong directory. Emit an explicit `cd` for every non-root
# parent, and let `mkdir -p` style creation happen beforehand.
target_dir() {
    local dir=${1%/*}
    if [ -z "$dir" ]; then dir=/; fi
    echo "cd /"
    [ "$dir" != "/" ] && echo "cd $dir"
}

# Create a directory (and its parents) inside the image. `mkdir` in debugfs
# fails if the parent is missing, so walk the path.
ensure_dir() {
    local dir=$1 path=
    local IFS=/
    for part in $dir; do
        [ -z "$part" ] && continue
        path="$path/$part"
        echo "cd /"
        echo "mkdir $path"
    done
}

install_file() {
    local src=$1 dest=$2 mode=$3 leaf=${2##*/}
    {
        ensure_dir "${dest%/*}"
        target_dir "$dest"
        echo "rm $leaf"
        echo "write $src $leaf"
        echo "sif $leaf mode $mode"
    } | run_dbg
}

install_link() {
    local target=$1 dest=$2 leaf=${2##*/}
    {
        target_dir "$dest"
        echo "rm $leaf"
        # debugfs spells it `symlink <link name> <target>`.
        echo "symlink $leaf $target"
    } | run_dbg
}

# dyld must be at the path mach_loader.c's DEFAULT_DYLD_PATH names, or exec of
# a dynamically linked binary fails with "no load command".
install_file "$LIBSYSTEM/usr/lib/dyld" /usr/lib/dyld 0100755
install_file "$LIBSYSTEM/usr/lib/libSystem.B.dylib" /usr/lib/libSystem.B.dylib 0100755
install_file "$LIBSYSTEM/usr/lib/system/libdyld.dylib" /usr/lib/system/libdyld.dylib 0100755

# dyld loads libobjc while it starts (it needs ___objc_personality_v0 for the
# exception personality routines it links). libSystem does not pull it in, so
# without this file dyld dies with "Symbol not found: ___objc_personality_v0".
install_file "$LIBOBJC/usr/lib/libobjc.A.dylib" /usr/lib/libobjc.A.dylib 0100755
install_link libobjc.A.dylib /usr/lib/libobjc.dylib

# libobjc in turn links the C++ runtime, which is where its exception
# personality routines come from.
install_file "$LIBCXX/usr/lib/libc++.1.dylib" /usr/lib/libc++.1.dylib 0100755
install_link libc++.1.dylib /usr/lib/libc++.dylib
install_file "$LIBCXXABI/usr/lib/libc++abi.dylib" /usr/lib/libc++abi.dylib 0100755

# The compatibility names: binaries link against these, libSystem provides them.
for compat in libc libm libpthread libdl libinfo libresolv.9 libresolv libbsm.0 libbsm; do
    install_link libSystem.B.dylib "/usr/lib/$compat.dylib"
done

install_file "$BASH/bin/bash" /bin/bash 0100755
install_file "$ZSH/bin/zsh" /bin/zsh 0100755

# pearOS's launchd replaces the bootstrap pearinit as PID 1.
install_file "$LAUNCHD" /sbin/launchd 0100755

echo
echo "installed:"
echo "  /usr/lib/dyld, /usr/lib/libSystem.B.dylib (+ compat names)"
echo "  /bin/bash, /bin/zsh"
echo "  /sbin/launchd (pearOS d)"
