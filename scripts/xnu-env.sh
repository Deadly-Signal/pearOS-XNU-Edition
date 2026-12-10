#!/usr/bin/env bash
#
# Put the project-local XNU Linux toolchain on PATH and export the variables
# XNU's makefiles and the toolchain shims expect.
#
# Source, do not execute:
#   source scripts/xnu-env.sh
#
# Environment:
#   XNU_LINUX_PREFIX    toolchain prefix (default: <repo>/.toolchain/xnu-linux)
#   FAKEROOT            staged Darwin headers (optional, used by the kernel build)
#   TARGET_ARCH         target architecture (default: arm64)

# shellcheck shell=bash

_XNU_ENV_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
XNU_LINUX_PREFIX=${XNU_LINUX_PREFIX:-$_XNU_ENV_ROOT/.toolchain/xnu-linux}

if [ ! -x "$XNU_LINUX_PREFIX/bin/migcom" ]; then
    echo "xnu-env.sh: $XNU_LINUX_PREFIX is not bootstrapped" >&2
    echo "xnu-env.sh: run scripts/bootstrap-xnu-toolchain.sh first" >&2
    return 1 2>/dev/null || exit 1
fi

# shellcheck disable=SC1091
source "$XNU_LINUX_PREFIX/env.sh"

export TARGET_ARCH=${TARGET_ARCH:-arm64}
export XNU_TARGET_TRIPLE=${XNU_TARGET_TRIPLE:-arm64-apple-ios17.0}

# The XNU makefiles resolve the SDK through xcrun unless these are pre-set.
# The kernel build stages its own fakeroot; point at it when it exists.
if [ -n "${FAKEROOT:-}" ]; then
    export SDKROOT_RESOLVED="$FAKEROOT"
    export HOST_SDKROOT_RESOLVED="$FAKEROOT"
fi

echo "xnu-env: toolchain  $XNU_LINUX_PREFIX"
echo "xnu-env: target     $XNU_TARGET_TRIPLE"
echo "xnu-env: cctools ld $XNU_LINUX_PREFIX/cctools/bin/ld"

unset _XNU_ENV_ROOT
