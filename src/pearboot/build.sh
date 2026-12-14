#!/usr/bin/env bash
#
# Cargo driver used by meson to build pearBoot.
#
# Usage: build.sh OUTPUT KERNEL CARGO BUILD_DIR

set -euo pipefail

OUT=$1
KERNEL=$2
CARGO=$3
BUILD_DIR=$4
SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

export PEARBOOT_KERNEL=$KERNEL
export CARGO_TARGET_DIR=$BUILD_DIR/cargo

"$CARGO" +nightly build \
    --locked --manifest-path "$SRC/Cargo.toml" \
    --target x86_64-unknown-uefi \
    --features efi \
    --release

cp "$CARGO_TARGET_DIR/x86_64-unknown-uefi/release/pearboot.efi" "$OUT"
