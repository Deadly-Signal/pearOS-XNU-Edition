#!/usr/bin/env bash
#
# Install the Debian/Ubuntu packages needed by pearOS XNU Edition.
#
# This is optional and needs root or sudo. Nothing here is vendored into the
# repository; the XNU kernel toolchain is bootstrapped separately by
# scripts/bootstrap-xnu-toolchain.sh.
#
# Usage:
#   scripts/install-deps-debian.sh

set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
    SUDO=()
elif command -v sudo >/dev/null 2>&1; then
    SUDO=(sudo)
else
    echo "install-deps-debian.sh: need root or sudo" >&2
    exit 1
fi

if ! command -v apt-get >/dev/null 2>&1; then
    echo "install-deps-debian.sh: apt-get not found; this script is Debian/Ubuntu only" >&2
    exit 1
fi

PACKAGES=(
    build-essential
    clang
    clang-19
    ccache
    lld
    llvm
    cmake
    ninja-build
    meson
    git
    ripgrep
    python3
    python3-cairo
    python3-numpy
    python3-pil
    fonts-dejavu-core
    fonts-inter
    curl
    iproute2
    flex
    bison
    autoconf
    automake
    pkg-config
    libssl-dev
    libxml2-dev
    zlib1g-dev
    libbz2-dev
    libzstd-dev
    libedit-dev
    libncurses-dev
    uuid-dev
    unifdef
    tcsh
    device-tree-compiler
    mtools
    cpio
    qemu-system-arm
    qemu-utils
)

echo "==> apt-get update"
"${SUDO[@]}" apt-get update

echo "==> installing: ${PACKAGES[*]}"
"${SUDO[@]}" apt-get install -y "${PACKAGES[@]}"

echo
echo "Done. Next:"
echo "  ./scripts/check-host.sh --kernel"
echo "  ./scripts/bootstrap-xnu-toolchain.sh"
