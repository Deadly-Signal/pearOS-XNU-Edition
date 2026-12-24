#!/usr/bin/env bash
#
# Build the pearBoot UEFI application (Rust, x86_64-unknown-uefi).
#
# The loader embeds the XNU Mach-O at compile time, so a built kernel must
# exist first (scripts/build-xnu.sh).
#
# Usage:
#   scripts/build-pearboot.sh [--output FILE] [--target-dir DIR] [--debug]
#
# Environment:
#   PEARBOOT_KERNEL          kernel Mach-O to embed
#                            (default: build/xnu/obj/DEVELOPMENT_X86_64/kernel.development)
#   PEARBOOT_KEXT_DIR        directory holding the core `.kext` bundles to embed
#                            (default: build/kexts)
#   PEARBOOT_EXTRA_KEXTS     path-list (':') of extra `.kext` bundles or
#                            directories to embed after the core kexts
#   PEARBOOT_EXTRA_KEXT_DIR  one extra directory to scan for `.kext` bundles
#   PEARBOOT_ROOTFS          RAM-disk image to embed (default: <kext dir>/ramdisk.ext4)
#   PEARBOOT_BUILD_KEXTS     build the core kexts automatically when the kext
#                            directory does not exist yet (default: 1)
#   PEARBOOT_FEATURES        Cargo features (default: efi; force-aml or intx-routes for tests)
# Requires nightly Rust for the pinned ACPI interpreter.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=$ROOT/build/pearboot/pearboot.efi
TARGET_DIR=${CARGO_TARGET_DIR:-$ROOT/build/pearboot/cargo}
PROFILE=release
PROFILE_FLAG=--release
KERNEL=${PEARBOOT_KERNEL:-$ROOT/build/xnu/obj/DEVELOPMENT_X86_64/kernel.development}
# The loader embeds every kext bundle from this directory; the kext build is
# only re-run when one of them is missing.
KEXT_DIR=${PEARBOOT_KEXT_DIR:-$ROOT/build/kexts}

while [ $# -gt 0 ]; do
    case "$1" in
        --output)
            OUT=$2
            shift 2
            ;;
        --target-dir)
            TARGET_DIR=$2
            shift 2
            ;;
        --debug)
            PROFILE=debug
            PROFILE_FLAG=
            shift
            ;;
        -h|--help)
            sed -n '2,22p' "$0"
            exit 0
            ;;
        *)
            echo "build-pearboot.sh: unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [ ! -f "$KERNEL" ]; then
    echo "build-pearboot.sh: kernel not found: $KERNEL" >&2
    echo "build it first: scripts/build-xnu.sh" >&2
    exit 1
fi
# Kext metadata, x86_64 slice selection and dependency ordering are validated
# by build.rs from each bundle's real Info.plist, so the script keeps no
# duplicate hardcoded kext list. Still bootstrap the core kext tree when it has
# never been built; missing/broken individual bundles are reported by build.rs.
if [ "${PEARBOOT_BUILD_KEXTS:-1}" = "1" ] && [ ! -d "$KEXT_DIR" ]; then
    "$ROOT/scripts/build-kexts.sh" >/dev/null
fi

if ! command -v cargo >/dev/null 2>&1; then
    echo "build-pearboot.sh: cargo not found (install Rust)" >&2
    exit 1
fi

if ! rustup target list --toolchain nightly --installed 2>/dev/null | grep -qx x86_64-unknown-uefi; then
    echo "build-pearboot.sh: missing Rust target x86_64-unknown-uefi" >&2
    echo "install it: rustup target add --toolchain nightly x86_64-unknown-uefi" >&2
    exit 1
fi

export PEARBOOT_KERNEL=${PEARBOOT_KERNEL:-$KERNEL}
export PEARBOOT_KEXT_DIR=${PEARBOOT_KEXT_DIR:-$KEXT_DIR}
export PEARBOOT_ROOTFS=${PEARBOOT_ROOTFS:-$KEXT_DIR/ramdisk.ext4}
export CARGO_TARGET_DIR=$TARGET_DIR

echo "==> pearBoot ($PROFILE, kernel $KERNEL)"
cargo +nightly build \
    --locked --manifest-path "$ROOT/src/pearboot/Cargo.toml" \
    --target x86_64-unknown-uefi \
    --features "${PEARBOOT_FEATURES:-efi}" \
    $PROFILE_FLAG

mkdir -p "$(dirname "$OUT")"
cp "$TARGET_DIR/x86_64-unknown-uefi/$PROFILE/pearboot.efi" "$OUT"

# The loader embeds the root filesystem at build time. Report what was
# embedded so a stale rootfs is visible in build logs; build-pearos-iso.py
# also rebuilds pearBoot automatically when the RAM disk is newer.
if [ -f "$PEARBOOT_ROOTFS" ]; then
    echo "pearboot rootfs: $PEARBOOT_ROOTFS ($(stat -c '%y' "$PEARBOOT_ROOTFS")) -> $OUT"
fi

echo
echo "pearBoot: $OUT"
file "$OUT"
