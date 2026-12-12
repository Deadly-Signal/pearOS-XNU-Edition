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
#   PEARBOOT_KERNEL   kernel Mach-O to embed
#                     (default: build/xnu/obj/DEVELOPMENT_X86_64/kernel.development)

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OUT=$ROOT/build/pearboot/pearboot.efi
TARGET_DIR=${CARGO_TARGET_DIR:-$ROOT/build/pearboot/cargo}
PROFILE=release
PROFILE_FLAG=--release
KERNEL=${PEARBOOT_KERNEL:-$ROOT/build/xnu/obj/DEVELOPMENT_X86_64/kernel.development}
KEXT_BUNDLE=${PEARBOOT_STUB_KEXT:-$ROOT/build/kexts/PearBootStub.kext}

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
if [ "${PEARBOOT_BUILD_KEXTS:-1}" = "1" ] && [ ! -f "$KEXT_BUNDLE/Contents/MacOS/PearBootStub" ]; then
    "$ROOT/scripts/build-kexts.sh" >/dev/null
fi
if [ ! -f "$KEXT_BUNDLE/Contents/Info.plist" ] || [ ! -f "$KEXT_BUNDLE/Contents/MacOS/PearBootStub" ]; then
    echo "build-pearboot.sh: stub kext not found: $KEXT_BUNDLE" >&2
    echo "build it first: scripts/build-kexts.sh" >&2
    exit 1
fi

if ! command -v cargo >/dev/null 2>&1; then
    echo "build-pearboot.sh: cargo not found (install Rust)" >&2
    exit 1
fi

if ! rustup target list --installed 2>/dev/null | grep -qx x86_64-unknown-uefi; then
    echo "build-pearboot.sh: missing Rust target x86_64-unknown-uefi" >&2
    echo "install it: rustup target add x86_64-unknown-uefi" >&2
    exit 1
fi

export PEARBOOT_KERNEL=$KERNEL
export PEARBOOT_STUB_KEXT=$KEXT_BUNDLE
export CARGO_TARGET_DIR=$TARGET_DIR

echo "==> pearBoot ($PROFILE, kernel $KERNEL)"
cargo build \
    --manifest-path "$ROOT/src/pearboot/Cargo.toml" \
    --target x86_64-unknown-uefi \
    --features efi \
    $PROFILE_FLAG

mkdir -p "$(dirname "$OUT")"
cp "$TARGET_DIR/x86_64-unknown-uefi/$PROFILE/pearboot.efi" "$OUT"

echo
echo "pearBoot: $OUT"
file "$OUT"
