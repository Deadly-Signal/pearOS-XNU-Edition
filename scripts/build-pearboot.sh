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
#   PEARBOOT_KERNEL     kernel Mach-O to embed
#                       (default: build/xnu/obj/DEVELOPMENT_X86_64/kernel.development)
#   PEARBOOT_KEXT_DIR   directory holding the `.kext` bundles to embed
#                       (default: build/kexts)
#   PEARBOOT_FEATURES   Cargo features (default: efi; force-aml or intx-routes for tests)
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
            sed -n '2,16p' "$0"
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
# The loader embeds every booter kext, not just the stub: the build only needs
# one of them to be missing to know scripts/build-kexts.sh has not run (or has
# run against a stale tree).
if [ "${PEARBOOT_BUILD_KEXTS:-1}" = "1" ]; then
    for bundle_exe in PearBootStub/PearBootStub \
                      PearPCIScan/PearPCIScan \
                      PearVirtIO/PearVirtIO \
                      PearVirtIOGpu/PearVirtIOGpu \
                  PearVGA/PearVGA \
                  PearRamfb/PearRamfb \
                      PearVGA/PearVGA \
                  PearRamfb/PearRamfb \
                      PearRamfb/PearRamfb \
                      IOStorageFamily/IOStorageFamily \
                      ext4/ext4; do
        if [ ! -f "$KEXT_DIR/${bundle_exe%%/*}.kext/Contents/MacOS/${bundle_exe##*/}" ]; then
            "$ROOT/scripts/build-kexts.sh" >/dev/null
            break
        fi
    done
fi
for bundle_exe in PearBootStub/PearBootStub \
                  PearPCIScan/PearPCIScan \
                  PearVirtIO/PearVirtIO \
                  PearVirtIOGpu/PearVirtIOGpu \
                  PearVGA/PearVGA \
                  PearRamfb/PearRamfb \
                  IOStorageFamily/IOStorageFamily \
                  ext4/ext4; do
    bundle=${bundle_exe%%/*}
    exe=${bundle_exe##*/}
    if [ ! -f "$KEXT_DIR/$bundle.kext/Contents/Info.plist" ] || \
       [ ! -f "$KEXT_DIR/$bundle.kext/Contents/MacOS/$exe" ]; then
        echo "build-pearboot.sh: kext payload missing: $KEXT_DIR/$bundle.kext" >&2
        echo "build it first: scripts/build-kexts.sh" >&2
        exit 1
    fi
done

if ! command -v cargo >/dev/null 2>&1; then
    echo "build-pearboot.sh: cargo not found (install Rust)" >&2
    exit 1
fi

if ! rustup target list --toolchain nightly --installed 2>/dev/null | grep -qx x86_64-unknown-uefi; then
    echo "build-pearboot.sh: missing Rust target x86_64-unknown-uefi" >&2
    echo "install it: rustup target add --toolchain nightly x86_64-unknown-uefi" >&2
    exit 1
fi

export PEARBOOT_KERNEL=$KERNEL
export PEARBOOT_KEXT_DIR=$KEXT_DIR
export CARGO_TARGET_DIR=$TARGET_DIR

echo "==> pearBoot ($PROFILE, kernel $KERNEL)"
cargo +nightly build \
    --locked --manifest-path "$ROOT/src/pearboot/Cargo.toml" \
    --target x86_64-unknown-uefi \
    --features "${PEARBOOT_FEATURES:-efi}" \
    $PROFILE_FLAG

mkdir -p "$(dirname "$OUT")"
cp "$TARGET_DIR/x86_64-unknown-uefi/$PROFILE/pearboot.efi" "$OUT"

echo
echo "pearBoot: $OUT"
file "$OUT"
