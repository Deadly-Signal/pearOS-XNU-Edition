#!/usr/bin/env bash
#
# Build the RAM-disk root image the loader publishes as a memory device.
#
# XNU's `/chosen/memory-map` `RAMDisk` property points at a physical range that
# `IOKitBSDInit` hands to `mdevadd()`, which makes it `/dev/md0`. With `rd=md0`
# on the command line, `IOFindBSDRoot()` picks that device as root instead of
# waiting for an `IOMedia`, so a filesystem driver loaded as a booter kext can
# mount it and the kernel leaves the root-device match.
#
# The image is ext2: the same on-disk layout as ext4 without any ext4-only
# features, which is the safest starting point for the first root mount. It
# carries the directories a Darwin userland expects (/System, /usr, /private,
# ...) so later milestones have somewhere to write.
#
# Usage:
#   scripts/build-rootfs.sh [--force] [--size MB] [--no-padding]
#
# Environment:
#   ROOTFS_IMAGE   output image (default: build/kexts/ramdisk.ext4)
#   ROOTFS_SIZE_MB image size in MiB or "auto" (default: 128; minimum: 32)
#   ROOTFS_STAGE_DIR staged tree used to size the image when ROOTFS_SIZE_MB=auto

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
IMAGE=${ROOTFS_IMAGE:-$ROOT/build/kexts/ramdisk.ext4}
SIZE_MB=${ROOTFS_SIZE_MB:-128}
STAGE_DIR=${ROOTFS_STAGE_DIR:-}
FORCE=0
PAD=1

while [ $# -gt 0 ]; do
    case "$1" in
        --force) FORCE=1; shift ;;
        --size) SIZE_MB=$2; shift 2 ;;
        --no-padding) PAD=0; shift ;;
        -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
        *) echo "build-rootfs.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ "$SIZE_MB" = auto ]; then
    if [ -z "$STAGE_DIR" ] || [ ! -d "$STAGE_DIR" ]; then
        echo "build-rootfs.sh: ROOTFS_SIZE_MB=auto requires ROOTFS_STAGE_DIR" >&2
        exit 2
    fi
    stage_bytes=$(du -sb "$STAGE_DIR" | awk '{print $1}')
    # Leave 25% headroom plus 64 MiB for the root image's bootstrap files,
    # runtime writes, and filesystem metadata. The value scales with the staged
    # userland instead of assuming a fixed application inventory.
    reserve_bytes=$((stage_bytes / 4))
    minimum_reserve=$((64 * 1024 * 1024))
    [ "$reserve_bytes" -ge "$minimum_reserve" ] || reserve_bytes=$minimum_reserve
    SIZE_MB=$(((stage_bytes + reserve_bytes + 1048575) / 1048576))
fi

if ! [[ "$SIZE_MB" =~ ^[0-9]+$ ]] || [ "$SIZE_MB" -lt 32 ]; then
    echo "build-rootfs.sh: --size must be at least 32 MiB" >&2
    exit 2
fi

if ! command -v mkfs.ext2 >/dev/null 2>&1; then
    echo "build-rootfs.sh: mkfs.ext2 not found (install e2fsprogs)" >&2
    exit 1
fi

if [ -f "$IMAGE" ] && [ "$FORCE" != 1 ]; then
    echo "==> root image already built ($IMAGE); pass --force to rebuild"
    exit 0
fi

mkdir -p "$(dirname "$IMAGE")"
rm -f "$IMAGE"

echo "==> root image $IMAGE (${SIZE_MB} MiB, ext2)"

# The RAM disk is a raw image with no partition table: `md0` is the whole
# device, and the filesystem superblock must sit at offset 1024 of it.
truncate -s "${SIZE_MB}M" "$IMAGE"

# -b: 1 KiB blocks, the block size the ext4 kext queries from the device
# sector size. -O: no journal (the root filesystem is read-only at first) and
# no resizable inodes, so the layout is the oldest and best-supported one.
mkfs.ext2 -q -F -b 1024 -I 128 -O ^resize_inode,^has_journal,^extent,^64bit \
    -U random -L pearOS-root "$IMAGE"

# Populate the directories a Darwin userland expects, so the first mount has
# something to look for. One path, without root: `debugfs -w -f -` from
# e2fsprogs, which is already required for mkfs.ext2. It reads a script from
# stdin; `cd`/`mkdir` create the tree.
#
# e2tools is deliberately not used: `e2mkdir -P` on this image exits 0 but
# creates nothing (it fails the same way when run by hand), so it would leave
# a silently empty root.
#
# The list is ordered parents-before-children; debugfs resolves `cd /<parent>`
# before each `mkdir <leaf>`.
ROOTFS_DIRS=(
    System
    System/Library
    System/Library/Extensions
    bin
    cores
    dev
    etc
    mnt
    private
    private/tmp
    private/var
    private/var/log
    sbin
    tmp
    usr
    usr/bin
    usr/lib
    usr/lib/system
    usr/sbin
    var
    var/log
    var/root
    var/root/Desktop
    var/root/Library
    var/root/Library/Caches
    var/root/Library/Preferences
    var/empty
)

populate_with_debugfs() {
    {
        # debugfs keeps the previous working directory when a `cd` fails, so
        # reset to `/` before every step. The list is ordered so each
        # `cd /<parent>` succeeds.
        local path
        for path in "${ROOTFS_DIRS[@]}"; do
            echo "cd /"
            if [ "${path%/*}" != "$path" ]; then
                echo "cd /${path%/*}"
            fi
            echo "mkdir ${path##*/}"
        done
        echo "cd /"
        # Darwin's /tmp is world-writable.
        # debugfs's `sif mode` replaces the full inode mode, including the
        # directory type bits. Keep S_IFDIR as well as sticky/world-writable.
        echo "sif /tmp mode 041777"
    } | debugfs -w -f - "$IMAGE" >/dev/null 2>&1 || true
}

# Install the pearOS userspace binaries. They come from scripts/build-userland.sh
# and are path -> local file pairs; `write` creates or replaces the inode, and
# the mode is fixed afterwards because debugfs preserves the host umask.
install_binaries() {
    local dest src
    local pairs=(
        "/sbin/launchd:$USERLAND_BIN/launchd"
        "/sbin/pearmount:$USERLAND_BIN/pearmount"
        "/sbin/pearnet:$USERLAND_BIN/pearnet"
        "/bin/sh:$USERLAND_BIN/sh"
    )
    {
        for pair in "${pairs[@]}"; do
            dest=${pair%%:*}
            src=${pair#*:}
            [ -f "$src" ] || continue
            echo "cd /"
            if [ "${dest%/*}" != "$dest" ]; then
                echo "cd /${dest%/*}"
            fi
            echo "rm ${dest##*/}"
            echo "write $src $dest"
            echo "cd /"
            if [ "${dest%/*}" != "$dest" ]; then
                echo "cd /${dest%/*}"
            fi
            echo "sif ${dest##*/} mode 0100755"
        done
    } | debugfs -w -f - "$IMAGE" >/dev/null 2>&1 || true
}

install_system_accounts() {
    local dest src leaf entry
    local entries=(
        "/etc/passwd:$ROOT/scripts/lib/pearos-passwd"
        "/etc/group:$ROOT/scripts/lib/pearos-group"
    )
    {
        for entry in "${entries[@]}"; do
            dest=${entry%%:*}
            src=${entry#*:}
            [ -f "$src" ] || continue
            leaf=${dest##*/}
            echo "cd /"
            echo "cd /etc"
            echo "rm $leaf"
            echo "write $src $leaf"
            echo "cd /etc"
            echo "sif $leaf mode 0100644"
        done
    } | debugfs -w -f - "$IMAGE" >/dev/null 2>&1 || true
}

USERLAND_BIN=${USERLAND_BIN:-$ROOT/build/userspace/bin}

if command -v debugfs >/dev/null 2>&1; then
    populate_with_debugfs
    if ! debugfs -R 'stat /tmp' "$IMAGE" 2>/dev/null |
        grep -q 'Type: directory'; then
        echo "build-rootfs.sh: /tmp was not created as a directory" >&2
        exit 1
    fi
    echo "   (populated directories with debugfs)"
    install_system_accounts
else
    echo "   (debugfs not found; the image has no directories)"
fi

# After the directory tree exists, install the pearOS userspace binaries.
if [ -d "$USERLAND_BIN" ] && command -v debugfs >/dev/null 2>&1; then
    install_binaries
    echo "   (installed userspace binaries from $USERLAND_BIN)"
elif [ ! -d "$USERLAND_BIN" ]; then
    echo "   (no userspace binaries at $USERLAND_BIN; run scripts/build-userland.sh)"
fi

if [ "$PAD" = 1 ]; then
    # The loader rounds the image up to pages anyway; doing it here keeps the
    # published size (and therefore the planned layout) identical to the bytes
    # that are actually copied.
    SIZE=$(stat -c %s "$IMAGE")
    PAGES=$(((SIZE + 4095) / 4096))
    truncate -s "$((PAGES * 4096))" "$IMAGE"
fi

echo
echo "root image: $IMAGE ($(stat -c %s "$IMAGE") bytes)"
file "$IMAGE"
