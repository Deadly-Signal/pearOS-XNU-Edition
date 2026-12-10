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
#   FAKEROOT            staged Darwin headers (default: <repo>/build/xnu/fakeroot)
#   TARGET_ARCH         target architecture (default: x86_64)
#   XNU_TARGET_TRIPLE   clang target triple (default: x86_64-apple-macos26.0)
#   XNU_SDK_VERSION     version reported as SDK/deployment target (default: 26.0)

# shellcheck shell=bash

_XNU_ENV_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
XNU_LINUX_PREFIX=${XNU_LINUX_PREFIX:-$_XNU_ENV_ROOT/.toolchain/xnu-linux}
XNU_HOST_TOOLS_PREFIX=${XNU_HOST_TOOLS_PREFIX:-$_XNU_ENV_ROOT/.toolchain/host-tools}

# autoconf/automake built by scripts/bootstrap-host-tools.sh.
if [ -d "$XNU_HOST_TOOLS_PREFIX/bin" ]; then
    case ":$PATH:" in
        *":$XNU_HOST_TOOLS_PREFIX/bin:"*) ;;
        *) PATH="$XNU_HOST_TOOLS_PREFIX/bin:$PATH" ;;
    esac
    export PATH
fi

if [ ! -x "$XNU_LINUX_PREFIX/bin/migcom" ]; then
    echo "xnu-env.sh: $XNU_LINUX_PREFIX is not bootstrapped" >&2
    echo "xnu-env.sh: run scripts/bootstrap-xnu-toolchain.sh first" >&2
    return 1 2>/dev/null || exit 1
fi

# shellcheck disable=SC1091
source "$XNU_LINUX_PREFIX/env.sh"

export TARGET_ARCH=${TARGET_ARCH:-x86_64}
export XNU_TARGET_TRIPLE=${XNU_TARGET_TRIPLE:-x86_64-apple-macos26.0}
export XNU_SDK_VERSION=${XNU_SDK_VERSION:-26.0}
export XNU_FAKEROOT=${FAKEROOT:-${XNU_FAKEROOT:-$_XNU_ENV_ROOT/build/xnu/fakeroot}}

# The target compiler must emit Mach-O; host tools stay ELF. Both wrappers are
# tracked in scripts/ so the build does not depend on the toolchain's iOS
# assumptions or on an absolute prefix path.
export CC=${CC:-$_XNU_ENV_ROOT/scripts/xnu-cc}
export CXX=${CXX:-$_XNU_ENV_ROOT/scripts/xnu-cxx}
export HOST_CC=${HOST_CC:-$_XNU_ENV_ROOT/scripts/xnu-host-cc}
export HOST_CXX=${HOST_CXX:-$XNU_LINUX_PREFIX/bin/host-clang++}
# The toolchain's xcrun shim uses the macOS paths for these (/usr/sbin/...);
# Debian installs them in /usr/bin.
export HOST_FLEX=${HOST_FLEX:-$(command -v flex)}
export HOST_BISON=${HOST_BISON:-$(command -v bison)}
export HOST_GM4=${HOST_GM4:-$(command -v m4)}
# Same for dsymutil: the shim reports /usr/sbin/dsymutil, Debian ships
# /usr/bin/dsymutil (llvm-dsymutil).
if command -v dsymutil >/dev/null 2>&1; then
    export DSYMUTIL=${DSYMUTIL:-$(command -v dsymutil)}
fi

# The XNU makefiles resolve the SDK through xcrun unless these are pre-set.
# The kernel build stages XNU's own installhdrs output into the fakeroot, and
# both the target and the host tools read their headers from there.
export SDKROOT=${SDKROOT:-macosx}
export SDKVERSION=${SDKVERSION:-$XNU_SDK_VERSION}
export PLATFORM=${PLATFORM:-MacOSX}
export PLATFORM_FOR_CONFIG=${PLATFORM_FOR_CONFIG:-MacOSX}
export HOST_OS_VERSION=${HOST_OS_VERSION:-$XNU_SDK_VERSION}
export SDKROOT_RESOLVED=${SDKROOT_RESOLVED:-$XNU_FAKEROOT}
export HOST_SDKROOT_RESOLVED=${HOST_SDKROOT_RESOLVED:-$XNU_FAKEROOT}
export UNIXNU_SDKROOT=${UNIXNU_SDKROOT:-$XNU_FAKEROOT}
export UNIXNU_SDK_VERSION=${UNIXNU_SDK_VERSION:-$XNU_SDK_VERSION}

echo "xnu-env: toolchain  $XNU_LINUX_PREFIX"
echo "xnu-env: target     $XNU_TARGET_TRIPLE"
echo "xnu-env: fakeroot   $XNU_FAKEROOT"
echo "xnu-env: cctools ld $XNU_LINUX_PREFIX/cctools/bin/ld"

unset _XNU_ENV_ROOT
